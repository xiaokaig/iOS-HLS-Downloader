import Foundation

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
