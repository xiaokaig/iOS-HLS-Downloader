import Foundation

/// 把「分享页」翻译成真正的播放地址。
///
/// 部分采集站（例如非凡系）给的不是 m3u8，而是形如
/// `https://vip.ffzy-plays.com/share/<hash>` 的 HTML 页面。
/// 直接丢给 AVPlayer 只会拿到 403（服务端不给非浏览器 UA 的请求）。
/// 这里只做一件保守的事：取回页面，从里面找第一条 m3u8 地址。
enum TVBoxPlaybackResolver {
    private static let mediaExtensions: Set<String> = [
        "m3u8", "m3u", "mp4", "m4v", "flv", "mkv", "ts", "mov", "m4a", "mp3", "aac"
    ]

    static func looksPlayable(_ url: URL) -> Bool {
        mediaExtensions.contains(url.pathExtension.lowercased())
    }

    /// 本身就是媒体地址就原样返回；否则尝试从 HTML 里解析出 m3u8。
    static func resolvePlayableURL(_ url: URL, headers: [String: String] = [:]) async -> URL? {
        if looksPlayable(url) { return url }
        guard let text = try? await fetchPage(url, headers: headers) else { return nil }
        return firstM3U8(in: text, baseURL: url)
    }

    static func firstM3U8(in text: String, baseURL: URL) -> URL? {
        // JSON 里常见转义成 \/ 或 \u002F 的形式，先还原再匹配。
        let normalized = text
            .replacingOccurrences(of: "\\/", with: "/")
            .replacingOccurrences(of: "\\u002F", with: "/")
            .replacingOccurrences(of: "\\u002f", with: "/")

        if let absolute = firstMatch(
            pattern: #"(?:https?:)?//[^\s"'<>\\]+?\.m3u8[^\s"'<>\\]*"#,
            in: normalized,
            baseURL: baseURL
        ) {
            return absolute
        }
        // 相对写法：src="index.m3u8" 或 "url":"../hls/index.m3u8"
        return firstMatch(
            pattern: #"["']([^"'<>\\\s]+\.m3u8[^"'<>\\\s]*)["']"#,
            in: normalized,
            baseURL: baseURL
        )
    }

    private static func firstMatch(pattern: String, in text: String, baseURL: URL) -> URL? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        for match in regex.matches(in: text, range: range) {
            guard let swiftRange = Range(match.range, in: text) else { continue }
            var raw = String(text[swiftRange])
            if raw.hasPrefix("\"") || raw.hasPrefix("'") {
                raw.removeFirst()
            }
            if raw.hasSuffix("\"") || raw.hasSuffix("'") {
                raw.removeLast()
            }
            if raw.hasPrefix("//") {
                raw = (baseURL.scheme ?? "https") + ":" + raw
            }
            if let url = URL(string: raw, relativeTo: baseURL)?.absoluteURL,
               ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                return url
            }
        }
        return nil
    }

    private static func fetchPage(_ url: URL, headers: [String: String]) async throws -> String {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("text/html,application/xhtml+xml,application/xml,*/*", forHTTPHeaderField: "Accept")
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        if headers["Referer"] == nil {
            if let scheme = url.scheme, let host = url.host {
                request.setValue("\(scheme)://\(host)/", forHTTPHeaderField: "Referer")
            }
        }
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return String(decoding: data, as: UTF8.self)
    }
}
