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

/// 极简 EPUB 解析：解压 → container.xml 找 opf → 按 spine 顺序取 xhtml → 提纯文本。
/// Kavita 的 epub 是整本单文件，spine 每一项就是一节。
enum EPUBParser {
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

        guard let manifest = try? SwiftSoup.parse(opfXML, "", Parser.xmlParser()) else {
            throw EPUBParseError.noOPF
        }

        var hrefByID: [String: String] = [:]
        if let items = try? manifest.select("item").array() {
            for item in items {
                let id = attribute(item, "id")
                let href = attribute(item, "href")
                if !id.isEmpty, !href.isEmpty { hrefByID[id] = href }
            }
        }

        var order: [String] = []
        if let refs = try? manifest.select("itemref").array() {
            for ref in refs {
                let idref = attribute(ref, "idref")
                if let href = hrefByID[idref] { order.append(href) }
            }
        }

        var chapters: [EPUBChapter] = []
        var index = 0
        for href in order {
            let decodedHref = href.removingPercentEncoding ?? href
            let fileURL = opfDir.appendingPathComponent(decodedHref)
            guard let html = readString(fileURL) else { continue }
            guard let doc = try? SwiftSoup.parse(html) else { continue }

            let heading = firstText(doc, "h1").isEmpty
                ? (firstText(doc, "h2").isEmpty ? firstText(doc, "title") : firstText(doc, "h2"))
                : firstText(doc, "h1")

            let bodyText = plainText(doc)
            if bodyText.count < 20 { continue }
            index += 1
            let title = heading.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "第 \(index) 节"
                : heading.trimmingCharacters(in: .whitespacesAndNewlines)
            chapters.append(EPUBChapter(id: index, title: title, text: bodyText))
        }

        guard !chapters.isEmpty else { throw EPUBParseError.empty }

        let title = metadataValue(manifest, suffix: "title")
        let author = metadataValue(manifest, suffix: "creator")
        let fallback = fileURL.deletingPathExtension().lastPathComponent
        return EPUBBook(
            title: title.isEmpty ? fallback : title,
            author: author,
            chapters: chapters
        )
    }

    /// 正文按段落取。SwiftSoup 的 text() 会把整页压成一整段，读起来是灾难，
    /// 所以优先拿 <p>，没有 <p> 再按 <br> 切，最后才退化成整段文本。
    private static func plainText(_ doc: Document) -> String {
        for tag in ["script", "style", "nav"] {
            if let nodes = try? doc.select(tag).array() {
                for node in nodes { try? node.remove() }
            }
        }
        guard let body = try? doc.body() else { return "" }

        var paragraphs: [String] = []
        if let nodes = try? body.select("p").array(), nodes.count >= 2 {
            for node in nodes {
                let text = ((try? node.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { paragraphs.append(text) }
            }
        }

        if paragraphs.isEmpty {
            let raw = (try? body.html()) ?? ""
            let pieces = raw
                .replacingOccurrences(of: "(?i)<br\\s*/?>", with: "\n", options: .regularExpression)
                .replacingOccurrences(of: "(?i)</p\\s*>", with: "\n", options: .regularExpression)
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .components(separatedBy: "\n")
            paragraphs = pieces
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }

        if paragraphs.isEmpty {
            paragraphs = [((try? body.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)]
        }
        return paragraphs.filter { !$0.isEmpty }.joined(separator: "\n\n")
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

    private static func firstText(_ node: Element, _ css: String) -> String {
        do {
            guard let el = try node.select(css).first() else { return "" }
            return try el.text()
        } catch {
            return ""
        }
    }

    private static func attribute(_ node: Element, _ name: String) -> String {
        do {
            return try node.attr(name)
        } catch {
            return ""
        }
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
