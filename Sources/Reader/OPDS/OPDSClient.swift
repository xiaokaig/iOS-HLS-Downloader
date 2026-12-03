import Foundation
import SwiftSoup

/// OPDS 1.2（Atom）条目。Kavita、Calibre-Web、Komga 都是这套。
struct OPDSEntry: Identifiable, Hashable {
    let id: String
    let title: String
    let author: String
    let summary: String
    let coverURL: String
    /// 导航类（还能继续点进去）
    let navURL: String
    /// 直接可下载的 epub / pdf
    let downloadURL: String
    let format: String
    let sizeText: String

    var canDownload: Bool { !downloadURL.isEmpty }
    var canNavigate: Bool { !navURL.isEmpty }
}

struct OPDSFeed {
    let title: String
    let entries: [OPDSEntry]
    let nextURL: String
    let total: Int
}

enum OPDSError: LocalizedError {
    case badURL
    case http(Int)
    case parse(String)

    var errorDescription: String? {
        switch self {
        case .badURL: return "书库地址不合法"
        case .http(let code): return "书库返回 HTTP \(code)"
        case .parse(let text): return "解析书库失败：\(text)"
        }
    }
}

enum OPDSClient {
    /// 书库根地址存在 UserDefaults，默认值就是自己那台 Kavita。
    static let defaultCatalog = "https://example.com/api/opds/REDACTED"

    static func load(_ urlString: String) async throws -> OPDSFeed {
        guard let url = URLSanitizer.make(urlString) else { throw OPDSError.badURL }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        request.setValue("application/atom+xml, application/xml;q=0.9, */*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue("iOS-HLS-Downloader OPDS", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw OPDSError.parse("没有响应") }
        guard (200..<300).contains(http.statusCode) else { throw OPDSError.http(http.statusCode) }
        let xml = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        return parse(xml, base: url)
    }

    static func parse(_ xml: String, base: URL) -> OPDSFeed {
        guard let doc = try? SwiftSoup.parse(xml, "", Parser.xmlParser()) else {
            return OPDSFeed(title: "书库", entries: [], nextURL: "", total: 0)
        }

        let feedTitle = firstText(doc, "feed > title").isEmpty ? "书库" : firstText(doc, "feed > title")
        let total = Int(firstText(doc, "totalResults")) ?? 0

        var nextURL = ""
        if let links = try? doc.select("feed > link").array() {
            for link in links where attr(link, "rel") == "next" {
                nextURL = absolute(attr(link, "href"), base: base)
            }
        }

        var entries: [OPDSEntry] = []
        let nodes = (try? doc.select("entry").array()) ?? []
        for (index, node) in nodes.enumerated() {
            let title = firstText(node, "title")
            if title.isEmpty { continue }
            let rawID = firstText(node, "id")
            let author = firstText(node, "author > name")
            let summary = firstText(node, "summary")
            let sizeText = firstText(node, "extent")

            var nav = ""
            var download = ""
            var format = ""
            var cover = ""
            if let links = try? node.select("link").array() {
                for link in links {
                    let rel = attr(link, "rel")
                    let href = attr(link, "href")
                    let type = attr(link, "type")
                    if rel == "subsection" {
                        if nav.isEmpty { nav = absolute(href, base: base) }
                    } else if rel.hasPrefix("http://opds-spec.org/acquisition") {
                        if download.isEmpty {
                            download = absolute(href, base: base)
                            format = type
                        }
                    } else if rel == "http://opds-spec.org/image/thumbnail" || rel == "http://opds-spec.org/image" {
                        if cover.isEmpty { cover = absolute(href, base: base) }
                    }
                }
            }
            if format.isEmpty, !download.isEmpty {
                format = download.lowercased().hasSuffix(".pdf") ? "application/pdf" : "application/epub+zip"
            }

            let id = rawID.isEmpty ? "\(base.absoluteString)#\(index)" : rawID
            entries.append(OPDSEntry(
                id: id,
                title: title,
                author: author,
                summary: summary,
                coverURL: cover,
                navURL: nav,
                downloadURL: download,
                format: format,
                sizeText: sizeText
            ))
        }

        return OPDSFeed(title: feedTitle, entries: entries, nextURL: nextURL, total: total)
    }

    /// 搜索地址：Kavita 的 OpenSearch 模板是 `<root>/series?query={searchTerms}`。
    static func searchURL(catalog: String, keyword: String) -> String {
        var base = catalog
        while base.hasSuffix("/") { base.removeLast() }
        let encoded = keyword.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? keyword
        return "\(base)/series?query=\(encoded)"
    }

    static func absolute(_ href: String, base: URL) -> String {
        let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") { return trimmed }
        if let url = URL(string: trimmed, relativeTo: base) { return url.absoluteURL.absoluteString }
        return trimmed
    }

    // MARK: SwiftSoup 安全取值（select / text 都 throws，且 Optional 嵌套容易写错类型）

    private static func firstText(_ node: Element, _ css: String) -> String {
        do {
            let found = try node.select(css).first()
            guard let found else { return "" }
            return try found.text()
        } catch {
            return ""
        }
    }

    private static func attr(_ node: Element, _ name: String) -> String {
        do {
            return try node.attr(name)
        } catch {
            return ""
        }
    }
}
