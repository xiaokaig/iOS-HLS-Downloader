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
    /// 封面图原始字节。epub 里没写封面就是 nil，书架会退回占位图标。
    var coverData: Data? = nil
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
        var manifestOrder: [(id: String, item: ManifestItem)] = []
        if let nodes = try? opfDoc.select("item").array() {
            for item in nodes {
                let id = attribute(item, "id")
                guard !id.isEmpty else { continue }
                let entry = ManifestItem(
                    href: attribute(item, "href"),
                    properties: attribute(item, "properties").lowercased(),
                    mediaType: attribute(item, "media-type").lowercased()
                )
                items[id] = entry
                manifestOrder.append((id, entry))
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

        // spine 缺失或全读不到时，用 manifest 里所有 html 兜底，再不行就扫目录。
        if spineIDs.isEmpty {
            spineIDs = manifestOrder
                .filter { isHTML(mediaType: $0.item.mediaType, href: $0.item.href) }
                .map { $0.id }
        }

        for idref in spineIDs {
            guard let item = items[idref] else { continue }
            guard let chapterURL = resolveResource(folder: folder, opfDir: opfDir, href: item.href) else { continue }
            guard let html = readString(chapterURL), let doc = try? SwiftSoup.parse(html) else { continue }

            let normalized = normalizePath(item.href.removingPercentEncoding ?? item.href)
            let tocItems = tocByPath[normalized] ?? []
            let pieces = split(doc: doc, toc: tocItems, fallbackTitle: inferTitle(doc))
            appendChapters(pieces, to: &chapters, index: &index)
        }

        // 还有一种情况：spine 里写的文件全都没解出来（txt 转 epub 常见），
        // 直接按目录里所有 html 文件顺序拼一遍，至少能看。
        if chapters.isEmpty {
            let candidates = scanHTMLFiles(in: folder)
            for candidateURL in candidates {
                guard let html = readString(candidateURL), let doc = try? SwiftSoup.parse(html) else { continue }
                let pieces = split(doc: doc, toc: [], fallbackTitle: inferTitle(doc))
                appendChapters(pieces, to: &chapters, index: &index)
            }
        }

        // 最后一层：有些"epub"其实是把整本 txt 塞了进来。
        if chapters.isEmpty {
            let txtFiles = allFiles(in: folder)
                .filter { $0.pathExtension.lowercased() == "txt" }
                .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            for url in txtFiles {
                guard let raw = readString(url) else { continue }
                let pieces = splitPlainText(raw, fallbackTitle: url.deletingPathExtension().lastPathComponent)
                appendChapters(pieces, to: &chapters, index: &index)
            }
        }

        guard !chapters.isEmpty else { throw EPUBParseError.empty }

        let title = metadataValue(opfDoc, suffix: "title")
        let author = metadataValue(opfDoc, suffix: "creator")
        let fallbackName = fileURL.deletingPathExtension().lastPathComponent

        var coverData: Data?
        if let href = coverHref(doc: opfDoc, items: items, order: manifestOrder),
           let coverURL = resolveResource(folder: folder, opfDir: opfDir, href: href) {
            coverData = try? Data(contentsOf: coverURL)
        }
        return EPUBBook(
            title: title.isEmpty ? fallbackName : title,
            author: author,
            chapters: chapters,
            coverData: coverData
        )
    }

    // MARK: 封面

    /// 只取封面图，不排正文：书架补封面用，几千章的大书也不至于整本解析一遍。
    static func coverDataOnly(fileURL: URL) -> Data? {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("epubcover-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try fm.unzipItem(at: fileURL, to: folder)
        } catch {
            return nil
        }
        defer { try? fm.removeItem(at: folder) }

        guard let containerXML = readString(folder.appendingPathComponent("META-INF/container.xml")) else { return nil }
        let opfPath = xmlAttribute(containerXML, tag: "rootfile", attribute: "full-path")
        guard !opfPath.isEmpty else { return nil }
        let opfURL = folder.appendingPathComponent(opfPath)
        let opfDir = opfURL.deletingLastPathComponent()
        guard let opfXML = readString(opfURL),
              let opfDoc = try? SwiftSoup.parse(opfXML, "", Parser.xmlParser()) else { return nil }

        var items: [String: ManifestItem] = [:]
        var order: [(id: String, item: ManifestItem)] = []
        if let nodes = try? opfDoc.select("item").array() {
            for node in nodes {
                let id = attribute(node, "id")
                guard !id.isEmpty else { continue }
                let entry = ManifestItem(
                    href: attribute(node, "href"),
                    properties: attribute(node, "properties").lowercased(),
                    mediaType: attribute(node, "media-type").lowercased()
                )
                items[id] = entry
                order.append((id, entry))
            }
        }

        guard let href = coverHref(doc: opfDoc, items: items, order: order),
              let url = resolveResource(folder: folder, opfDir: opfDir, href: href),
              let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        return data
    }

    /// 封面在哪：EPUB3 看 `properties="cover-image"`，EPUB2 看 `<meta name="cover" content="id">`，
    /// 都没有就退而抓文件名带 cover 的图片。
    private static func coverHref(doc: Document,
                                  items: [String: ManifestItem],
                                  order: [(id: String, item: ManifestItem)]) -> String? {
        if let hit = order.first(where: { $0.item.properties.split(separator: " ").contains("cover-image") }) {
            return hit.item.href
        }
        if let metas = try? doc.select("meta").array() {
            for meta in metas where attribute(meta, "name").lowercased() == "cover" {
                let id = attribute(meta, "content")
                if !id.isEmpty, let item = items[id] { return item.href }
            }
        }
        return order.first {
            $0.item.mediaType.hasPrefix("image/") && $0.item.href.lowercased().contains("cover")
        }?.item.href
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

    /// 「节」再切成章节：split 按目录切、chunk 把过长的节按字数切开，两层都要走。
    /// 三条解析路径（spine、html 兜底、txt 兜底）共用这一处，省得各写一遍还写错。
    private static func appendChapters(_ pieces: [Piece],
                                       to chapters: inout [EPUBChapter],
                                       index: inout Int) {
        for piece in pieces {
            for part in chunk(title: piece.title, text: piece.text) {
                let text = part.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                index += 1
                let title = part.title.isEmpty ? "第 \(index) 节" : part.title
                chapters.append(EPUBChapter(id: index, title: title, text: text))
            }
        }
    }

    private static func split(doc: Document, toc: [TOCItem], fallbackTitle: String) -> [Piece] {
        for tag in ["script", "style", "nav"] {
            if let nodes = try? doc.select(tag).array() {
                for node in nodes { try? node.remove() }
            }
        }
        // 有的 txt 转 epub 没有 <body>，doc 本身就是根，body() 会返回 nil。
        let body: Element = (try? doc.body()) ?? (doc as Element)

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

        var texts = blocks.map { ((try? $0.el.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }

        // 没有 <p>/<h*> 的书（大量 txt 转 epub 是这样）：正文全在 <div> + <br> 里。
        // 这时按叶子 div 取段，再不行就整段按换行切。
        if texts.filter({ !$0.isEmpty }).isEmpty {
            blocks = leafDivBlocks(all: all, orderOf: orderOf)
            texts = blocks.map { ((try? $0.el.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        }

        if texts.filter({ !$0.isEmpty }).isEmpty {
            let flat = ((try? body.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let lines = flat
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let joined = lines.count > 1 ? lines.joined(separator: "\n\n") : flat
            let title = cleanTitle(fallbackTitle)
            return joined.isEmpty ? [] : [Piece(title: title, text: joined)]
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
            guard !text.isEmpty else { continue }
            let title = cleanTitle(start.title)
            pieces.append(Piece(title: title.isEmpty ? "正文" : title, text: text))
        }
        return pieces
    }

    /// 没有 p/h 的书：取最内层 div 当段落。
    private static func leafDivBlocks(all: [Element], orderOf: [ObjectIdentifier: Int]) -> [(el: Element, order: Int)] {
        var result: [(el: Element, order: Int)] = []
        for (i, el) in all.enumerated() {
            guard let tag = try? el.tagName().lowercased(), tag == "div" else { continue }
            let children = (try? el.children().array()) ?? []
            let hasBlockChild = children.contains { child in
                guard let t = try? child.tagName().lowercased() else { return false }
                return t == "div" || t == "p" || t.hasPrefix("h")
            }
            if hasBlockChild { continue }
            let text = ((try? el.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { continue }
            result.append((el, orderOf[ObjectIdentifier(el)] ?? i))
        }
        return result
    }

    /// 单章太长（有的 epub 整本一个文件）会拖垮分页，按段落切成若干块。
    private static let maxChapterCharacters = 60_000

    private static func chunk(title: String, text: String) -> [Piece] {
        let limit = maxChapterCharacters
        guard text.count > limit else { return [Piece(title: title, text: text)] }

        var units: [String] = []
        for para in text.components(separatedBy: "\n\n") {
            if para.count <= limit {
                units.append(para)
                continue
            }
            var start = para.startIndex
            while start < para.endIndex {
                let end = para.index(start, offsetBy: limit, limitedBy: para.endIndex) ?? para.endIndex
                units.append(String(para[start..<end]))
                start = end
            }
        }

        var buckets: [String] = []
        var bucket = ""
        for unit in units {
            if !bucket.isEmpty, bucket.count + unit.count + 2 > limit {
                buckets.append(bucket)
                bucket = ""
            }
            bucket += bucket.isEmpty ? unit : "\n\n" + unit
        }
        if !bucket.isEmpty { buckets.append(bucket) }
        guard buckets.count > 1 else { return [Piece(title: title, text: text)] }

        return buckets.enumerated().map { offset, part in
            Piece(title: "\(title)（\(offset + 1)/\(buckets.count)）", text: part)
        }
    }

    private static func isHTML(mediaType: String, href: String) -> Bool {
        if mediaType.contains("html") { return true }
        let lower = href.lowercased()
        return lower.hasSuffix(".xhtml") || lower.hasSuffix(".html") || lower.hasSuffix(".htm")
    }

    private static func allFiles(in folder: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: folder,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var files: [URL] = []
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
            if values?.isRegularFile == true { files.append(url) }
        }
        return files
    }

    /// opf 里写的路径可能大小写不对、带百分号、或指到解压目录外面，逐级兜底。
    private static func resolveResource(folder: URL, opfDir: URL, href: String) -> URL? {
        let clean = href.removingPercentEncoding ?? href
        let candidates = [
            opfDir.appendingPathComponent(href),
            opfDir.appendingPathComponent(clean),
            folder.appendingPathComponent(clean)
        ]
        for url in candidates where FileManager.default.fileExists(atPath: url.path) {
            return url
        }
        let target = normalizePath(clean).lowercased()
        for url in allFiles(in: folder) {
            var relative = url.path
            if relative.hasPrefix(folder.path + "/") {
                relative = String(relative.dropFirst(folder.path.count + 1))
            }
            if relative.lowercased() == target { return url }
        }
        return nil
    }

    private static func scanHTMLFiles(in folder: URL) -> [URL] {
        allFiles(in: folder)
            .filter { url in
                let lower = url.lastPathComponent.lowercased()
                return lower.hasSuffix(".xhtml") || lower.hasSuffix(".html") || lower.hasSuffix(".htm")
            }
            .filter { url in
                let path = url.path.lowercased()
                if path.contains("/meta-inf/") { return false }
                let name = url.lastPathComponent.lowercased()
                if name.hasPrefix("nav") || name.hasPrefix("toc") || name.contains("cover") { return false }
                return true
            }
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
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

    private static func splitPlainText(_ raw: String, fallbackTitle: String) -> [Piece] {
        let lines = raw.components(separatedBy: .newlines)
        var pieces: [Piece] = []
        var currentTitle = cleanTitle(fallbackTitle)
        var buffer: [String] = []

        func flush() {
            let text = buffer.joined(separator: "\n\n")
            if !text.isEmpty {
                pieces.append(Piece(title: currentTitle.isEmpty ? "正文" : currentTitle, text: text))
            }
            buffer = []
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if isChapterHeading(trimmed) {
                flush()
                currentTitle = trimmed
                continue
            }
            if !trimmed.isEmpty { buffer.append(trimmed) }
        }
        flush()
        return pieces
    }

    private static func isChapterHeading(_ line: String) -> Bool {
        guard !line.isEmpty, line.count <= 40 else { return false }
        let pattern = "^(第[0-9零一二三四五六七八九十百千万两〇○]+[章节回卷篇]|Chapter\\s*[0-9]+|序章|序言|楔子|引子|尾声|后记|番外)"
        return line.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func readString(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        if let text = String(data: data, encoding: .utf8) { return text }
        // 中文 txt 常是 GB18030，isoLatin1 兜底会整篇乱码。
        let gb18030 = String.Encoding(rawValue: 0x80000632)
        if let text = String(data: data, encoding: gb18030) { return text }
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
