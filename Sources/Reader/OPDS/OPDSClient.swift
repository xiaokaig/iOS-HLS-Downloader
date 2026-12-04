import Foundation
import SwiftSoup

/// OPDS 1.2（Atom）条目。Kavita、Calibre-Web、Komga 都是这套。
struct OPDSEntry: Identifiable, Hashable, Codable {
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
    /// 漫画：OPDS-PSE 图片流地址，里面带 {pageNumber} 占位。
    let pageStreamURL: String
    let pageCount: Int
    /// 漫画图片接口需要的认证（Komga 走 Basic Auth），解析时由页面层注入。
    var username: String? = nil
    var password: String? = nil

    var canDownload: Bool { !downloadURL.isEmpty }
    var canNavigate: Bool { !navURL.isEmpty }
    var isComic: Bool { !pageStreamURL.isEmpty && pageCount > 0 }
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
    static func load(_ urlString: String, username: String? = nil, password: String? = nil) async throws -> OPDSFeed {
        guard let url = URLSanitizer.make(urlString) else { throw OPDSError.badURL }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        request.setValue("application/atom+xml, application/xml;q=0.9, */*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue("iOS-HLS-Downloader OPDS", forHTTPHeaderField: "User-Agent")
        if let username, !username.isEmpty {
            let token = Data("\(username):\(password ?? "")".utf8).base64EncodedString()
            request.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
        }
        await log("请求 \(describe(url)) auth=\(username?.isEmpty == false ? "basic" : "无")")
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            await log("请求失败 \(describe(url)) 原因=\(error.localizedDescription)")
            throw error
        }
        guard let http = response as? HTTPURLResponse else {
            await log("没有 HTTP 响应 \(describe(url))")
            throw OPDSError.parse("没有响应")
        }
        guard (200..<300).contains(http.statusCode) else {
            await log("HTTP \(http.statusCode) \(describe(url)) 字节=\(data.count) 认证=\(http.value(forHTTPHeaderField: "WWW-Authenticate") ?? "无")")
            throw OPDSError.http(http.statusCode)
        }
        let xml = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        let feed = parse(xml, base: url)
        await log("解析 \(describe(url)) 状态=\(http.statusCode) 字节=\(data.count) 条目=\(feed.entries.count) 标题=\(feed.title.prefix(20))")
        return feed
    }

    static func parse(_ xml: String, base: URL) -> OPDSFeed {
        guard let doc = try? SwiftSoup.parse(xml, "", Parser.xmlParser()) else {
            return OPDSFeed(title: "书库", entries: [], nextURL: "", total: 0)
        }

        let rawFeedTitle = firstText(doc, "feed > title")
        let feedTitle = cleanText(rawFeedTitle).isEmpty ? "书库" : cleanText(rawFeedTitle)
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
            let rawTitle = firstText(node, "title")
            // Komga 的 publisher 条目把整个 <a> 塞进了 title 里，
            // 直接显示就是 `&lt;a target=_blank href="/item/%E4%B8%80...`。剥掉标签再取文字。
            var title = cleanText(rawTitle)
            if title.isEmpty { title = fallbackTitle(node) }
            if title.isEmpty { continue }
            let rawID = firstText(node, "id")
            let author = cleanText(firstText(node, "author > name"))
            let summary = cleanText(firstText(node, "summary"))
            let sizeText = firstText(node, "extent")

            var nav = ""
            var download = ""
            var format = ""
            var cover = ""
            var pageStream = ""
            var pageCount = 0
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
                    } else if rel == "http://vaemendis.net/opds-pse/stream" {
                        pageStream = absolute(href, base: base)
                        pageCount = pageCountOf(link)
                    }
                }
            }
            if format.isEmpty, !download.isEmpty {
                format = download.lowercased().hasSuffix(".pdf") ? "application/pdf" : "application/epub+zip"
            }

            if index < 2 {
                let rels = ((try? node.select("link").array()) ?? []).map { attr($0, "rel") }
                let detail = "条目[\(index)] rel=\(rels.joined(separator: ",")) pse=\(pageStream.isEmpty ? "无" : "有") 页数=\(pageCount)"
                Task { @MainActor in AppDiagnostics.shared.log("OPDS", detail) }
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
                sizeText: sizeText,
                pageStreamURL: pageStream,
                pageCount: pageCount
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

    /// PSE 的页数属性前缀各家不一样（p5:count / count / opds-pse:count），挨个试。
    private static func pageCountOf(_ link: Element) -> Int {
        for name in ["p5:count", "count", "opds-pse:count", "opdsPse:count", "pse:count"] {
            let raw = attr(link, name)
            if let value = Int(raw.trimmingCharacters(in: .whitespaces)), value > 0 { return value }
        }
        return 0
    }

    private static func describe(_ url: URL) -> String {
        let host = url.host ?? "?"
        let parts = url.path.split(separator: "/").prefix(2).map(String.init).joined(separator: "/")
        return host + "/" + parts
    }

    private static func log(_ text: String) async {
        await MainActor.run {
            AppDiagnostics.shared.log("OPDS", text)
        }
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

    /// OPDS 里偶尔会把 HTML 片段当纯文本塞进 title，二次解析取文字。
    static func cleanText(_ raw: String) -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return "" }
        guard value.contains("<") || value.contains("&") else { return value }
        if let doc = try? SwiftSoup.parse(value), let text = try? doc.text() {
            let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { return cleaned }
        }
        let stripped = value
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped
    }

    /// title 实在取不出来时，用条目链接的最后一段（百分号解码后）当名字。
    private static func fallbackTitle(_ node: Element) -> String {
        guard let links = try? node.select("link").array() else { return "" }
        for link in links {
            let href = attr(link, "href")
            guard !href.isEmpty else { continue }
            var path = href
            if let query = path.firstIndex(of: "?") { path = String(path[path.startIndex..<query]) }
            while path.hasSuffix("/") { path.removeLast() }
            guard let last = path.split(separator: "/").last else { continue }
            let decoded = String(last).removingPercentEncoding ?? String(last)
            if decoded.count >= 1, decoded.count <= 40 { return decoded }
        }
        return ""
    }
}
