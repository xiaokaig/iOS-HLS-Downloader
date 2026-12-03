import Foundation
import CoreFoundation

/// 书源请求：带 UA / 自定义头 / Referer，按 Content-Type 与实际内容猜编码（不少站还是 GBK）。
/// 书源里的搜索地址经常带中文、空格、花括号之类，`URL(string:)` 会直接返回 nil，
/// 表现为「unsupported URL」。这里按 RFC 把非法字符补成百分号编码，已有的 %XX 原样保留。
enum URLSanitizer {
    private static let allowed = CharacterSet(charactersIn:
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~:/?#[]@!$&'()*+,;=")

    static func make(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        if let url = URL(string: trimmed), url.scheme != nil { return url }

        var out = ""
        var index = trimmed.startIndex
        while index < trimmed.endIndex {
            let ch = trimmed[index]
            if ch == "%" {
                let rest = trimmed[trimmed.index(after: index)...]
                let hex = String(rest.prefix(2))
                if hex.count == 2, hex.allSatisfy({ $0.isHexDigit }) {
                    out.append("%" + hex)
                    index = trimmed.index(index, offsetBy: 3)
                    continue
                }
            }
            if ch.unicodeScalars.count == 1, let scalar = ch.unicodeScalars.first, scalar.isASCII, allowed.contains(scalar) {
                out.append(ch)
            } else if let encoded = String(ch).addingPercentEncoding(withAllowedCharacters: .alphanumerics) {
                out.append(encoded)
            }
            index = trimmed.index(after: index)
        }
        return URL(string: out)
    }
}

enum ReaderNetwork {
    static let defaultUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 Mobile/15E148 Safari/604.1"
    /// 不少书源的选择器是照桌面版页面写的，移动 UA 返回的结构完全不同，空结果时用它重试一次。
    static let desktopUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15"

    static func fetch(_ url: URL, headers: [String: String], referer: URL? = nil, timeout: TimeInterval = 15) async throws -> (html: String, finalURL: URL) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        return try await fetch(request, referer: referer, timeout: timeout)
    }

    /// 直接发一条构造好的请求：书源里的搜索 POST、带 body 的规则都走这里。
    ///
    /// 书源里一大半站点写死 http://，在 iOS 上会直接撞 ATS。实测这些站大多同时支持 https，
    /// 所以先把 http 换成 https 试一次，失败（证书错、404、403）再回落到原 http。
    static func fetch(_ request: URLRequest, referer: URL? = nil, timeout: TimeInterval = 15) async throws -> (html: String, finalURL: URL) {
        if let url = request.url, url.scheme == "http" {
            let text = url.absoluteString
            if text.hasPrefix("http://"), let httpsURL = URL(string: "https://" + text.dropFirst("http://".count)) {
                var probe = request
                probe.url = httpsURL
                if let result = try? await perform(probe, referer: referer, timeout: min(timeout, 8)) {
                    return result
                }
            }
        }
        return try await perform(request, referer: referer, timeout: timeout)
    }

    private static func perform(_ original: URLRequest, referer: URL?, timeout: TimeInterval) async throws -> (html: String, finalURL: URL) {
        var request = original
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if request.value(forHTTPHeaderField: "User-Agent") == nil {
            request.setValue(defaultUserAgent, forHTTPHeaderField: "User-Agent")
        }
        if request.value(forHTTPHeaderField: "Accept") == nil {
            request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        }
        if let referer {
            request.setValue(referer.absoluteString, forHTTPHeaderField: "Referer")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw BookSourceError.network("没有拿到响应")
        }
        guard (200..<400).contains(http.statusCode) else {
            throw BookSourceError.network("HTTP \(http.statusCode)")
        }
        let contentType = http.value(forHTTPHeaderField: "Content-Type")
        let html = decode(data, contentType: contentType)
        guard let finalURL = http.url ?? request.url else {
            throw BookSourceError.network("响应地址缺失")
        }
        return (html, finalURL)
    }

    static func decode(_ data: Data, contentType: String?) -> String {
        if let charset = charset(in: contentType), let encoding = encoding(named: charset),
           let text = String(data: data, encoding: encoding) {
            return text
        }
        // 页面里可能用 meta 声明编码，先按 ASCII 摸一遍。
        let head = String(decoding: data.prefix(2048), as: UTF8.self).lowercased()
        if let range = head.range(of: "charset=") {
            let tail = head[range.upperBound...].prefix(20)
            let name = tail.prefix { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
            if let encoding = encoding(named: String(name)), let text = String(data: data, encoding: encoding) {
                return text
            }
        }
        if let text = String(data: data, encoding: .utf8) { return text }
        if let text = String(data: data, encoding: .gb18030) { return text }
        return String(decoding: data, as: UTF8.self)
    }

    private static func charset(in contentType: String?) -> String? {
        guard let contentType = contentType?.lowercased(), let range = contentType.range(of: "charset=") else { return nil }
        let value = contentType[range.upperBound...].prefix { $0 != ";" && $0 != " " }
        return value.isEmpty ? nil : String(value)
    }

    private static func encoding(named name: String) -> String.Encoding? {
        let lowered = name.lowercased()
        switch lowered {
        case "utf-8", "utf8": return .utf8
        case "gbk", "gb2312", "gb18030", "x-gbk": return .gb18030
        case "big5": return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.big5.rawValue)))
        case "iso-8859-1", "latin1": return .isoLatin1
        default: return nil
        }
    }
}

extension String.Encoding {
    /// GB18030 覆盖 GBK / GB2312，老站基本都能读。
    static let gb18030 = String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
    )
}
