import Foundation
import SwiftSoup
import ZIPFoundation

struct EPUBChapter: Identifiable {
    let id: Int
    let title: String
    let text: String
}

struct EPUBBook {
    let title: String
    let author: String
    let chapters: [EPUBChapter]
}

enum EPUBParseError: LocalizedError {
    case unzip(String)
    case noContainer
    case noOPF
    case empty

    var errorDescription: String? {
        switch self {
        case .unzip(let text): return "解压失败：\(text)"
        case .noContainer: return "不是有效的 EPUB（缺少 container.xml）"
        case .noOPF: return "EPUB 缺少 opf"
        case .empty: return "EPUB 里没有可读章节"
        }
    }
}

/// EPUB 解析：解压 → container.xml 找 opf → 读 nav.xhtml / toc.ncx 拿真实目录 →
/// 按目录条目在正文里切章。没有目录的书才退回"一个 spine 文件一章"。
enum EPUBParser {
    private struct ManifestItem {
        let href: String
        let properties: String
        let mediaType: String
    }

    private struct TOCItem {
        let title: String
        let path: String
        let anchor: String
    }

    private struct Piece {
        let title: String
        let text: String
    }

    static func parse(fileURL: URL) throws -> EPUBBook {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("epub-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try fm.unzipItem(at: fileURL, to: folder)
        } catch {
            throw EPUBParseError.unzip(error.localizedDescription)
        }
        defer { try? fm.removeItem(at: folder) }

        guard let containerXML = readString(folder.appendingPathComponent("META-INF/container.xml")) else {
            throw EPUBParseError.noContainer
        }
        let opfPath = xmlAttribute(containerXML, tag: "rootfile", attribute: "full-path")
        guard !opfPath.isEmpty else { throw EPUBParseError.noContainer }

        let opfURL = folder.appendingPathComponent(opfPath)
        guard let opfXML = readString(opfURL) else { throw EPUBParseError.noOPF }
        let opfDir = opfURL.deletingLastPathComponent()
        let opfBase = (opfPath as NSString).deletingLastPathComponent

        guard let opfDoc = try? SwiftSoup.parse(opfXML, "", Parser.xmlParser()) else {
            throw EPUBParseError.noOPF
        }

        var items: [String: ManifestItem] = [:]
        if let nodes = try? opfDoc.select("item").array() {
            for item in nodes {
                let id = attribute(item, "id")
                guard !id.isEmpty else { continue }
                items[id] = ManifestItem(
                    href: attribute(item, "href"),
                    properties: attribute(item, "properties").lowercased(),
                    mediaType: attribute(item, "media-type").lowercased()
                )
            }
        }

        var spineIDs: [String] = []
        var spineTOCID = ""
        if let spine = try? opfDoc.select("spine").first() {
            spineTOCID = attribute(spine, "toc")
            if let refs = try? spine.select("itemref").array() {
                for ref in refs {
                    let idref = attribute(ref, "idref")
                    if !idref.isEmpty { spineIDs.append(idref) }
                }
            }
        }

        // 目录：EPUB3 优先 nav.xhtml，退 EPUBC2 的 toc.ncx。这本书 nav 里有几十条真章节。
        var toc: [TOCItem] = []
        if let navItem = items.values.first(where: { $0.properties.split(separator: " ").contains("nav") }) {
            toc = parseNavigation(opfDir: opfDir, opfBase: opfBase, href: navItem.href)
        }
        if toc.isEmpty {
            var ncxHref = spineTOCID.isEmpty ? "" : (items[spineTOCID]?.href ?? "")
            if ncxHref.isEmpty {
                ncxHref = items.values.first(where: { $0.mediaType.contains("dtbncx") })?.href ?? ""
            }
            if !ncxHref.isEmpty {
                toc = parseNCX(opfDir: opfDir, opfBase: opfBase, href: ncxHref)
            }
        }

        var tocByPath: [String: [TOCItem]] = [:]
        for item in toc {
            tocByPath[item.path, default: []].append(item)
        }

        var chapters: [EPUBChapter] = []
        var index = 0

        for idref in spineIDs {
            guard let item = items[idref] else { continue }
            let href = (item.href.removingPercentEncoding ?? item.href)
            let normalized = normalizePath(href)
            let fileURL = opfDir.appendingPathComponent(href)
            guard let html = readString(fileURL), let doc = try? SwiftSoup.parse(html) else { continue }

            let tocItems = tocByPath[normalized] ?? []
            let fallback = inferTitle(doc)
            let pieces = split(doc: doc, toc: tocItems, fallbackTitle: fallback)
            for piece in pieces {
                let text = piece.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard text.count >= 8 else { continue }
                index += 1
                let title = piece.title.isEmpty ? "第 \(index) 节" : piece.title
                chapters.append(EPUBChapter(id: index, title: title, text: text))
            }
        }

        guard !chapters.isEmpty else { throw EPUBParseError.empty }

        let title = metadataValue(opfDoc, suffix: "title")
        let author = metadataValue(opfDoc, suffix: "creator")
        let fallbackName = fileURL.deletingPathExtension().lastPathComponent
        return EPUBBook(
            title: title.isEmpty ? fallbackName : title,
            author: author,
            chapters: chapters
        )
    }

    // MARK: 目录来源

    private static func parseNavigation(opfDir: URL, opfBase: String, href: String) -> [TOCItem] {
        let clean = href.removingPercentEncoding ?? href
        guard let html = readString(opfDir.appendingPathComponent(clean)),
              let doc = try? SwiftSoup.parse(html) else { return [] }

        var anchors: [Element] = []
        if let navs = try? doc.select("nav").array(), !navs.isEmpty {
            let tocNav = navs.first { element in
                let type = (try? element.attr("epub:type")) ?? ""
                return type.lowercased().contains("toc")
            } ?? navs[0]
            anchors = (try? tocNav.select("a").array()) ?? []
        }
        if anchors.isEmpty {
            anchors = (try? doc.select("a").array()) ?? []
        }

        var result: [TOCItem] = []
        var seen = Set<String>()
        for node in anchors {
            let raw = attribute(node, "href")
            guard !raw.isEmpty else { continue }
            let title = ((try? node.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }
            guard cleanTitle(title) != "" else { continue }
            let split = splitHref(raw)
            let path = normalizePath(resolvePath(base: clean, target: split.path))
            guard !path.isEmpty else { continue }
            let key = "\(path)#\(split.anchor)|\(title)"
            if seen.contains(key) { continue }
            seen.insert(key)
            result.append(TOCItem(title: title, path: path, anchor: split.anchor))
        }
        return result
    }

    private static func parseNCX(opfDir: URL, opfBase: String, href: String) -> [TOCItem] {
        let clean = href.removingPercentEncoding ?? href
        guard let xml = readString(opfDir.appendingPathComponent(clean)),
              let doc = try? SwiftSoup.parse(xml, "", Parser.xmlParser()) else { return [] }
        guard let points = try? doc.select("navPoint").array() else { return [] }

        var result: [TOCItem] = []
        for point in points {
            let labelNode = try? point.select("navLabel").first()
            let textNode = labelNode.flatMap { try? $0.select("text").first() }
            var title = ((try? textNode?.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if title.isEmpty {
                title = ((try? labelNode?.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !title.isEmpty, cleanTitle(title) != "" else { continue }

            let contentNode = try? point.select("content").first()
            var src = ""
            if let node = contentNode { src = attribute(node, "src") }
            guard !src.isEmpty else { continue }
            let split = splitHref(src)
            let path = normalizePath(resolvePath(base: clean, target: split.path))
            guard !path.isEmpty else { continue }
            result.append(TOCItem(title: title, path: path, anchor: split.anchor))
        }
        return result
    }

    // MARK: 切章

    private static func split(doc: Document, toc: [TOCItem], fallbackTitle: String) -> [Piece] {
        for tag in ["script", "style", "nav"] {
            if let nodes = try? doc.select(tag).array() {
                for node in nodes { try? node.remove() }
            }
        }
        guard let body = try? doc.body() else { return [] }

        let all = (try? body.getAllElements().array()) ?? []
        var orderOf: [ObjectIdentifier: Int] = [:]
        var anchorOrder: [String: Int] = [:]
        var blocks: [(el: Element, order: Int)] = []

        for (i, el) in all.enumerated() {
            orderOf[ObjectIdentifier(el)] = i
            let id = el.id()
            if !id.isEmpty, anchorOrder[id] == nil { anchorOrder[id] = i }
            guard let tag = try? el.tagName().lowercased() else { continue }
            if tag == "p" || tag == "h1" || tag == "h2" || tag == "h3"
                || tag == "h4" || tag == "h5" || tag == "h6" {
                blocks.append((el, i))
            }
        }

        let texts = blocks.map { ((try? $0.el.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }

        if texts.isEmpty {
            let flat = ((try? body.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let title = cleanTitle(fallbackTitle)
            return flat.isEmpty ? [] : [Piece(title: title, text: flat)]
        }

        // 每个目录条目换算成"从第几个段落开始"
        var starts: [(pos: Int, title: String)] = []
        for item in toc {
            var pos: Int?
            if item.anchor.isEmpty {
                pos = 0
            } else if let anchorIndex = anchorOrder[item.anchor] {
                pos = blocks.firstIndex { $0.order >= anchorIndex }
            } else {
                // 锚点丢了，就拿标题文字在正文里找
                let target = normalize(item.title)
                if target.count >= 2 {
                    pos = texts.firstIndex { normalize($0).hasPrefix(target) }
                        ?? texts.firstIndex { normalize($0).contains(target) }
                }
            }
            if let pos { starts.append((pos, item.title)) }
        }
        starts.sort { $0.pos < $1.pos }

        var dedup: [(pos: Int, title: String)] = []
        for start in starts where dedup.last?.pos != start.pos {
            dedup.append(start)
        }

        if dedup.isEmpty {
            let title = cleanTitle(fallbackTitle)
            let text = texts.filter { !$0.isEmpty }.joined(separator: "\n\n")
            return [Piece(title: title.isEmpty ? "正文" : title, text: text)]
        }

        var pieces: [Piece] = []
        if dedup[0].pos > 0 {
            let head = texts[0..<dedup[0].pos].filter { !$0.isEmpty }.joined(separator: "\n\n")
            if head.count > 30 {
                pieces.append(Piece(title: "前言", text: head))
            }
        }

        for (i, start) in dedup.enumerated() {
            let end = i + 1 < dedup.count ? dedup[i + 1].pos : texts.count
            guard end > start.pos else { continue }
            var slice = Array(texts[start.pos..<end])
            slice = stripLeadingTitle(slice, title: start.title)
            let text = slice.filter { !$0.isEmpty }.joined(separator: "\n\n")
            guard text.count >= 8 else { continue }
            let title = cleanTitle(start.title)
            pieces.append(Piece(title: title.isEmpty ? "正文" : title, text: text))
        }
        return pieces
    }

    /// 正文开头往往重复一遍章节名，去掉，别让读者看到"第六章"两遍。
    private static func stripLeadingTitle(_ lines: [String], title: String) -> [String] {
        var result = lines
        let target = normalize(title)
        guard !target.isEmpty else { return result }
        var removed = 0
        while removed < 2, let first = result.first {
            let line = normalize(first)
            if line.isEmpty {
                result.removeFirst()
                continue
            }
            if line == target
                || (target.count >= 4 && line.contains(target))
                || (line.count >= 4 && target.contains(line)) {
                result.removeFirst()
                removed += 1
            } else {
                break
            }
        }
        return result
    }

    // MARK: 杂项

    private static func inferTitle(_ doc: Document) -> String {
        for tag in ["h1", "h2", "h3"] {
            if let node = try? doc.select(tag).first() {
                let text = ((try? node.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if cleanTitle(text) != "" { return text }
            }
        }
        let docTitle = ((try? doc.title()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanTitle(docTitle) != "" { return docTitle }
        return ""
    }

    private static func cleanTitle(_ raw: String) -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }
        let lower = text.lowercased()
        if lower == "unknown" || lower == "untitled" || lower == "无标题"
            || lower == "undefined" || lower == "无题" { return "" }
        if lower.hasPrefix("unknown") { return "" }
        return text
    }

    private static func normalize(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "\u{3000}", with: "")
            .replacingOccurrences(of: "\n", with: "")
    }

    private static func splitHref(_ raw: String) -> (path: String, anchor: String) {
        let text = raw.removingPercentEncoding ?? raw
        if let hash = text.firstIndex(of: "#") {
            return (String(text[text.startIndex..<hash]), String(text[text.index(after: hash)...]))
        }
        return (text, "")
    }

    private static func resolvePath(base: String, target: String) -> String {
        if target.hasPrefix("/") { return String(target.dropFirst()) }
        var parts = base.split(separator: "/").map(String.init)
        if !parts.isEmpty { parts.removeLast() }
        for piece in target.split(separator: "/").map(String.init) {
            if piece == ".." {
                if !parts.isEmpty { parts.removeLast() }
            } else if piece == "." || piece.isEmpty {
                continue
            } else {
                parts.append(piece)
            }
        }
        return parts.joined(separator: "/")
    }

    private static func normalizePath(_ path: String) -> String {
        var parts: [String] = []
        for piece in path.replacingOccurrences(of: "\\", with: "/").split(separator: "/").map(String.init) {
            if piece == ".." {
                if !parts.isEmpty { parts.removeLast() }
            } else if piece == "." || piece.isEmpty {
                continue
            } else {
                parts.append(piece)
            }
        }
        return parts.joined(separator: "/")
    }

    private static func readString(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        if let text = String(data: data, encoding: .utf8) { return text }
        if let text = String(data: data, encoding: .utf16) { return text }
        return String(data: data, encoding: .isoLatin1)
    }

    private static func xmlAttribute(_ xml: String, tag: String, attribute: String) -> String {
        guard let doc = try? SwiftSoup.parse(xml, "", Parser.xmlParser()) else { return "" }
        guard let node = try? doc.select(tag).first() else { return "" }
        return attributeText(node, attribute)
    }

    private static func attribute(_ node: Element, _ name: String) -> String {
        (try? node.attr(name)) ?? ""
    }

    private static func attributeText(_ node: Element?, _ name: String) -> String {
        guard let node else { return "" }
        return attribute(node, name)
    }

    /// opf 的 metadata 里 dc:title / dc:creator 的命名空间前缀不固定，按标签名后缀找。
    private static func metadataValue(_ doc: Document, suffix: String) -> String {
        guard let meta = try? doc.select("metadata").first() else { return "" }
        guard let all = try? meta.getAllElements().array() else { return "" }
        for el in all {
            let name: String
            do { name = try el.tagName().lowercased() } catch { continue }
            if name == suffix || name.hasSuffix(":" + suffix) {
                let own = (try? el.text()) ?? ""
                if !own.isEmpty { return own }
            }
        }
        return ""
    }
}
