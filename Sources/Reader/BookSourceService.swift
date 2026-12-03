import Foundation
import SwiftSoup

/// 书源的四步流水线：搜索 → 详情 → 目录 → 正文。
struct BookSourceService {

    // MARK: 搜索

    static func search(keyword: String, source: BookSource, page: Int = 1) async throws -> [BookCandidate] {
        guard !source.searchUrl.isEmpty else { throw BookSourceError.emptyRule("searchUrl") }
        guard !source.ruleSearch.bookList.isEmpty else { throw BookSourceError.emptyRule("ruleSearch.bookList") }
        let request = try searchRequest(keyword: keyword, source: source, page: page)
        let response = try await ReaderNetwork.fetch(request, referer: URL(string: source.url))
        var html = response.html
        var pageURL = response.finalURL
        var containers = try BookRuleEngine.nodes(source.ruleSearch.bookList, html: html)

        // 移动 UA 拿到的是手机版页面，选择器是按桌面版写的就一条都选不到。
        // 源自己没指定 UA 时，换桌面 UA 再来一次。
        if containers.isEmpty, !source.header.keys.contains(where: { $0.lowercased() == "user-agent" }) {
            if let retry = try? searchRequest(keyword: keyword, source: source, page: page, desktopUA: true),
               let retried = try? await ReaderNetwork.fetch(retry, referer: URL(string: source.url)),
               let retryContainers = try? BookRuleEngine.nodes(source.ruleSearch.bookList, html: retried.html),
               !retryContainers.isEmpty {
                containers = retryContainers
                html = retried.html
                pageURL = retried.finalURL
            }
        }
        return containers.compactMap { node in
            let name = BookRuleEngine.first(source.ruleSearch.name, node: node, baseURL: pageURL)
            let rawURL = BookRuleEngine.first(source.ruleSearch.bookUrl, node: node, baseURL: pageURL)
            let bookURL = absolute(rawURL, base: pageURL)
            guard !name.isEmpty, !bookURL.isEmpty, URLSanitizer.make(bookURL) != nil else { return nil }
            return BookCandidate(
                name: name,
                author: BookRuleEngine.first(source.ruleSearch.author, node: node, baseURL: pageURL),
                coverURL: absolute(BookRuleEngine.first(source.ruleSearch.coverUrl, node: node, baseURL: pageURL), base: pageURL),
                intro: BookRuleEngine.first(source.ruleSearch.intro, node: node, baseURL: pageURL),
                kind: BookRuleEngine.first(source.ruleSearch.kind, node: node, baseURL: pageURL),
                lastChapter: BookRuleEngine.first(source.ruleSearch.lastChapter, node: node, baseURL: pageURL),
                bookURL: bookURL,
                sourceID: source.id,
                sourceName: source.name
            )
        }
    }

    /// 书源规则经常给相对路径，统一按当前页补成绝对地址。
    private static func absolute(_ raw: String, base: URL?) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.hasPrefix("//") { return "https:" + trimmed }
        if let url = URLSanitizer.make(trimmed), url.scheme != nil { return trimmed }
        guard let base else { return trimmed }
        return URL(string: trimmed, relativeTo: base)?.absoluteURL.absoluteString ?? trimmed
    }

    /// 书源地址后面可以跟一段 JSON 选项，最常见的写法是
    /// `https://x/search,{"method":"POST","body":"key={{key}}"}`，不解析这段就只能发 GET，
    /// 大量站在搜索上是 POST，会全部搜不到。
    private static func searchRequest(keyword: String, source: BookSource, page: Int, desktopUA: Bool = false) throws -> URLRequest {
        let encoded = keyword.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? keyword
        var path = source.searchUrl
        var options: [String: Any] = [:]
        if let comma = path.range(of: ",{", options: .backwards) {
            let jsonText = String(path[path.index(after: comma.lowerBound)...])
            if let data = jsonText.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                options = object
                path = String(path[..<comma.lowerBound])
            }
        }

        // 书源里除 key/page 外还常用 source.key（就是书源地址本身）、source.name。
        // 以前这些变量原样留在 URL 里，导致 URL(string:) 直接失败、整条源被判"地址不合法"。
        func expand(_ value: String) -> String {
            var text = value
            text = text.replacingOccurrences(of: "{{source.key}}", with: source.url)
            text = text.replacingOccurrences(of: "{{source.bookSourceUrl}}", with: source.url)
            text = text.replacingOccurrences(of: "{{source.name}}", with: source.name)
            text = text.replacingOccurrences(of: "{{baseUrl}}", with: source.url)
            text = text.replacingOccurrences(of: "{{key}}", with: encoded)
            text = text.replacingOccurrences(of: "{{page}}", with: "\(page)")
            return text
        }

        path = expand(path)
        if let range = path.range(of: "{{") {
            let fragment = String(path[range.lowerBound...].prefix(24))
            throw BookSourceError.network("搜索地址含不支持的变量 \(fragment)")
        }
        if path.hasPrefix("/") {
            path = source.url.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + path
        }
        let lowered = path.lowercased()
        if lowered.hasPrefix("@js:") || lowered.hasPrefix("data:") || lowered == "-" || lowered.isEmpty {
            throw BookSourceError.network("JS 脚本书源，暂不支持")
        }
        guard let url = URLSanitizer.make(path),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw BookSourceError.invalidURL
        }

        var request = URLRequest(url: url)
        let method = ((options["method"] as? String) ?? "GET").uppercased()
        request.httpMethod = method
        if let body = options["body"] as? String {
            let expanded = expand(body)
            request.httpBody = expanded.data(using: .utf8)
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            }
        }
        var headers = source.header
        if let extra = options["headers"] as? [String: Any] {
            for (key, value) in extra {
                if let text = value as? String, !text.isEmpty { headers[key] = text }
            }
        }
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if desktopUA, request.value(forHTTPHeaderField: "User-Agent") == nil {
            request.setValue(ReaderNetwork.desktopUserAgent, forHTTPHeaderField: "User-Agent")
        }
        return request
    }

    // MARK: 详情 + 目录

    static func detail(candidate: BookCandidate, source: BookSource) async throws -> BookDetail {
        guard let bookURL = URLSanitizer.make(candidate.bookURL) else { throw BookSourceError.invalidURL }
        let (html, finalURL) = try await ReaderNetwork.fetch(bookURL, headers: source.header, referer: URL(string: source.url))
        let info = source.ruleBookInfo
        let name = BookRuleEngine.first(info.name, html: html, baseURL: finalURL)
        let intro = BookRuleEngine.first(info.intro, html: html, baseURL: finalURL)
        let cover = absolute(BookRuleEngine.first(info.coverUrl, html: html, baseURL: finalURL), base: finalURL)
        var tocURL = absolute(BookRuleEngine.first(info.tocUrl, html: html, baseURL: finalURL), base: finalURL)
        if tocURL.isEmpty { tocURL = finalURL.absoluteString }
        let chapters = try await chapters(tocURL: tocURL, source: source, fallbackHTML: html, fallbackURL: finalURL)
        return BookDetail(
            name: name.isEmpty ? candidate.name : name,
            author: BookRuleEngine.first(info.author, html: html, baseURL: finalURL).isEmptyPrompt(candidate.author),
            intro: intro.isEmpty ? candidate.intro : intro,
            coverURL: cover.isEmpty ? candidate.coverURL : cover,
            kind: BookRuleEngine.first(info.kind, html: html, baseURL: finalURL).isEmptyPrompt(candidate.kind),
            lastChapter: BookRuleEngine.first(info.lastChapter, html: html, baseURL: finalURL).isEmptyPrompt(candidate.lastChapter),
            tocURL: tocURL,
            chapters: chapters
        )
    }

    static func chapters(tocURL: String, source: BookSource, fallbackHTML: String? = nil, fallbackURL: URL? = nil) async throws -> [BookChapter] {
        guard !source.ruleToc.chapterList.isEmpty else { throw BookSourceError.emptyRule("ruleToc.chapterList") }
        var html = fallbackHTML ?? ""
        var baseURL = fallbackURL
        if fallbackHTML == nil || tocURL != fallbackURL?.absoluteString {
            if let url = URLSanitizer.make(tocURL) {
                let result = try await ReaderNetwork.fetch(url, headers: source.header, referer: URL(string: source.url))
                html = result.html
                baseURL = result.finalURL
            }
        }
        let containers = try BookRuleEngine.nodes(source.ruleToc.chapterList, html: html)
        // 诊断日志整串放在主线程构造：AppDiagnostics 及其 safeURL 都是 MainActor 隔离。
        let count = containers.count
        let htmlLength = html.count
        let rulePreview = String(source.ruleToc.chapterList.prefix(80))
        let name = source.name
        await MainActor.run {
            AppDiagnostics.shared.log(
                "READER",
                "目录 源=\(name) toc=\(AppDiagnostics.safeURL(baseURL)) 规则=\(rulePreview) 容器=\(count) html长度=\(htmlLength)",
                deduplicateFor: 0
            )
        }
        return containers.compactMap { node in
            let title = BookRuleEngine.first(source.ruleToc.chapterName, node: node, baseURL: baseURL)
            let rawLink = BookRuleEngine.first(source.ruleToc.chapterUrl, node: node, baseURL: baseURL)
            let link = absolute(rawLink, base: baseURL)
            guard !title.isEmpty, !link.isEmpty, URLSanitizer.make(link) != nil else { return nil }
            return BookChapter(title: title, url: link)
        }
    }

    // MARK: 正文

    static func content(chapter: BookChapter, source: BookSource) async throws -> [String] {
        guard let url = URLSanitizer.make(chapter.url) else { throw BookSourceError.invalidURL }
        guard !source.ruleContent.content.isEmpty else { throw BookSourceError.emptyRule("ruleContent.content") }
        let (html, finalURL) = try await ReaderNetwork.fetch(url, headers: source.header, referer: URL(string: source.url))
        let fragment = BookRuleEngine.htmlFragment(source.ruleContent.content, html: html)
        var text = fragment.isEmpty
            ? BookRuleEngine.first(source.ruleContent.content, html: html, baseURL: finalURL)
            : Self.plainText(fromHTML: fragment)
        text = applyReplaceRules(text, raw: source.ruleContent.replaceRegex)
        let paragraphs = splitParagraphs(text)
        guard !paragraphs.isEmpty else { throw BookSourceError.parse("正文规则没有取到内容") }
        return paragraphs
    }

    /// replaceRegex 在书源里写成 `正则##替换`，多组之间用换行分隔。
    private static func applyReplaceRules(_ text: String, raw: String) -> String {
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return text }
        var result = text
        for line in raw.components(separatedBy: "\n") {
            let parts = line.components(separatedBy: "##")
            guard parts.count >= 2, !parts[0].isEmpty else { continue }
            let pattern = parts[0]
            let template = parts.count >= 3 ? parts[2] : ""
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else { continue }
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: template)
        }
        return result
    }

    static func plainText(fromHTML html: String) -> String {
        var text = html
        text = text.replacingOccurrences(of: "(?i)<br\\s*/?>", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "(?i)</p\\s*>", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "(?i)</div\\s*>", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "(?i)<script[\\s\\S]*?</script>", with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "(?i)<style[\\s\\S]*?</style>", with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        text = decodeEntities(text)
        return text
    }

    private static func decodeEntities(_ text: String) -> String {
        var result = text
        let named: [String: String] = [
            "&nbsp;": " ", "&amp;": "&", "&lt;": "<", "&gt;": ">",
            "&quot;": "\"", "&#39;": "'", "&apos;": "'", "&mdash;": "—", "&hellip;": "…"
        ]
        for (key, value) in named {
            result = result.replacingOccurrences(of: key, with: value)
        }
        // 数字实体：&#1234; / &#x4E2D;
        if let regex = try? NSRegularExpression(pattern: "&#(x?)([0-9a-fA-F]+);") {
            let matches = regex.matches(in: result, options: [], range: NSRange(result.startIndex..<result.endIndex, in: result))
            for match in matches.reversed() {
                guard let whole = Range(match.range, in: result),
                      let hexRange = Range(match.range(at: 1), in: result),
                      let numberRange = Range(match.range(at: 2), in: result) else { continue }
                let isHex = !result[hexRange].isEmpty
                let digits = String(result[numberRange])
                guard let code = UInt32(digits, radix: isHex ? 16 : 10),
                      let scalar = Unicode.Scalar(code) else { continue }
                result.replaceSubrange(whole, with: String(Character(scalar)))
            }
        }
        return result
    }

    private static func splitParagraphs(_ text: String) -> [String] {
        text.components(separatedBy: "\n")
            .map { line in
                line.replacingOccurrences(of: "\u{00A0}", with: " ")
                    .replacingOccurrences(of: "\t", with: " ")
                    .trimmingCharacters(in: .whitespaces)
            }
            .filter { !$0.isEmpty }
    }
}

private extension String {
    func isEmptyPrompt(_ fallback: String) -> String { isEmpty ? fallback : self }
}
