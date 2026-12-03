import Foundation
import SwiftSoup

/// 书源的四步流水线：搜索 → 详情 → 目录 → 正文。
struct BookSourceService {

    // MARK: 搜索

    static func search(keyword: String, source: BookSource, page: Int = 1) async throws -> [BookCandidate] {
        guard !source.searchUrl.isEmpty else { throw BookSourceError.emptyRule("searchUrl") }
        guard !source.ruleSearch.bookList.isEmpty else { throw BookSourceError.emptyRule("ruleSearch.bookList") }
        let url = try searchURL(keyword: keyword, source: source, page: page)
        let (html, finalURL) = try await ReaderNetwork.fetch(url, headers: source.header, referer: URL(string: source.url))
        let containers = try BookRuleEngine.elements(source.ruleSearch.bookList, html: html)
        let pageURL = finalURL
        return containers.compactMap { element in
            let name = BookRuleEngine.first(source.ruleSearch.name, element: element, baseURL: pageURL)
            let bookURL = BookRuleEngine.first(source.ruleSearch.bookUrl, element: element, baseURL: pageURL)
            guard !name.isEmpty, !bookURL.isEmpty, let resolved = URL(string: bookURL) else { return nil }
            return BookCandidate(
                name: name,
                author: BookRuleEngine.first(source.ruleSearch.author, element: element, baseURL: pageURL),
                coverURL: BookRuleEngine.first(source.ruleSearch.coverUrl, element: element, baseURL: pageURL),
                intro: BookRuleEngine.first(source.ruleSearch.intro, element: element, baseURL: pageURL),
                kind: BookRuleEngine.first(source.ruleSearch.kind, element: element, baseURL: pageURL),
                lastChapter: BookRuleEngine.first(source.ruleSearch.lastChapter, element: element, baseURL: pageURL),
                bookURL: resolved.absoluteString,
                sourceID: source.id,
                sourceName: source.name
            )
        }
    }

    private static func searchURL(keyword: String, source: BookSource, page: Int) throws -> URL {
        let encoded = keyword.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? keyword
        var path = source.searchUrl
            .replacingOccurrences(of: "{{key}}", with: encoded)
            .replacingOccurrences(of: "{{page}}", with: "\(page)")
            .replacingOccurrences(of: "{{baseUrl}}", with: source.url)
        if path.hasPrefix("/") {
            path = source.url.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + path
        }
        guard let url = URL(string: path) else { throw BookSourceError.invalidURL }
        return url
    }

    // MARK: 详情 + 目录

    static func detail(candidate: BookCandidate, source: BookSource) async throws -> BookDetail {
        guard let bookURL = URL(string: candidate.bookURL) else { throw BookSourceError.invalidURL }
        let (html, finalURL) = try await ReaderNetwork.fetch(bookURL, headers: source.header, referer: URL(string: source.url))
        let info = source.ruleBookInfo
        let name = BookRuleEngine.first(info.name, html: html, baseURL: finalURL)
        let intro = BookRuleEngine.first(info.intro, html: html, baseURL: finalURL)
        let cover = BookRuleEngine.first(info.coverUrl, html: html, baseURL: finalURL)
        var tocURL = BookRuleEngine.first(info.tocUrl, html: html, baseURL: finalURL)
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
            if let url = URL(string: tocURL) {
                let result = try await ReaderNetwork.fetch(url, headers: source.header, referer: URL(string: source.url))
                html = result.html
                baseURL = result.finalURL
            }
        }
        let containers = try BookRuleEngine.elements(source.ruleToc.chapterList, html: html)
        return containers.compactMap { element in
            let title = BookRuleEngine.first(source.ruleToc.chapterName, element: element, baseURL: baseURL)
            let link = BookRuleEngine.first(source.ruleToc.chapterUrl, element: element, baseURL: baseURL)
            guard !title.isEmpty, !link.isEmpty, URL(string: link) != nil else { return nil }
            return BookChapter(title: title, url: link)
        }
    }

    // MARK: 正文

    static func content(chapter: BookChapter, source: BookSource) async throws -> [String] {
        guard let url = URL(string: chapter.url) else { throw BookSourceError.invalidURL }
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
