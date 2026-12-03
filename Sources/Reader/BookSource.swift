import Foundation

/// 阅读（Legado / 阅读 3.0）书源。只取浏览器能用到的字段：搜索、详情、目录、正文。
/// 解析一律容错：任何字段缺失或类型不对都退回空串，导入不会因为一个字段整条失败。
struct BookSource: Identifiable, Codable, Hashable {
    var id: String
    var name: String
    var url: String
    var group: String
    /// 0 文本 1 音频 2 图片 3 文件；当前只跑文本。
    var type: Int
    var enabled: Bool
    var header: [String: String]
    var searchUrl: String
    var exploreUrl: String
    var weight: Int
    var ruleSearch: RuleSearch
    var ruleBookInfo: RuleBookInfo
    var ruleToc: RuleToc
    var ruleContent: RuleContent
    var lastCheckAt: Date?
    var lastCheckOK: Bool?
    var lastCheckMessage: String?

    var host: String { URL(string: url)?.host?.lowercased() ?? url }

    static func makeID(url: String, name: String) -> String {
        "\(url)|\(name)".stableHash
    }
}

struct RuleSearch: Codable, Hashable {
    var bookList = ""
    var name = ""
    var author = ""
    var kind = ""
    var wordCount = ""
    var lastChapter = ""
    var intro = ""
    var coverUrl = ""
    var bookUrl = ""
}

struct RuleBookInfo: Codable, Hashable {
    var name = ""
    var author = ""
    var intro = ""
    var coverUrl = ""
    var tocUrl = ""
    var wordCount = ""
    var lastChapter = ""
    var kind = ""
}

struct RuleToc: Codable, Hashable {
    var chapterList = ""
    var chapterName = ""
    var chapterUrl = ""
    var isVolume = ""
}

struct RuleContent: Codable, Hashable {
    var content = ""
    var replaceRegex = ""
}

// MARK: - 从 Legado JSON 解析

extension BookSource {
    /// Legado 导出的是数组，也可能是单个对象或 `{"sources":[...]}` 包裹，这里都认。
    static func parseList(from data: Data) throws -> [BookSource] {
        let object = try JSONSerialization.jsonObject(with: data)
        var items: [[String: Any]] = []
        if let array = object as? [[String: Any]] {
            items = array
        } else if let single = object as? [String: Any] {
            if let array = single["sources"] as? [[String: Any]] {
                items = array
            } else {
                items = [single]
            }
        }
        let sources = items.compactMap { BookSource(dictionary: $0) }
        guard !sources.isEmpty else { throw BookSourceError.emptyImport }
        return sources
    }

    init?(dictionary raw: [String: Any]) {
        let url = Self.string(raw["bookSourceUrl"])
        let name = Self.string(raw["bookSourceName"])
        guard !url.isEmpty, !name.isEmpty else { return nil }
        self.init(
            id: Self.makeID(url: url, name: name),
            name: name,
            url: url,
            group: Self.string(raw["bookSourceGroup"]),
            type: Self.int(raw["bookSourceType"]),
            enabled: (raw["enabled"] as? Bool) ?? true,
            header: Self.headers(raw["header"]),
            searchUrl: Self.string(raw["searchUrl"]),
            exploreUrl: Self.string(raw["exploreUrl"]),
            weight: Self.int(raw["weight"]),
            ruleSearch: Self.ruleSearch(raw["ruleSearch"]),
            ruleBookInfo: Self.ruleBookInfo(raw["ruleBookInfo"]),
            ruleToc: Self.ruleToc(raw["ruleToc"]),
            ruleContent: Self.ruleContent(raw["ruleContent"]),
            lastCheckAt: nil,
            lastCheckOK: nil,
            lastCheckMessage: nil
        )
    }

    private static func string(_ value: Any?) -> String {
        switch value {
        case let text as String: return text
        case let number as NSNumber: return number.stringValue
        default: return ""
        }
    }

    private static func int(_ value: Any?) -> Int {
        switch value {
        case let number as NSNumber: return number.intValue
        case let text as String: return Int(text) ?? 0
        default: return 0
        }
    }

    /// header 在书源里是一段 JSON 字符串，少数源直接写对象。
    private static func headers(_ value: Any?) -> [String: String] {
        if let text = value as? String, let data = text.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return object.reduce(into: [String: String]()) { result, pair in
                let value = string(pair.value)
                if !value.isEmpty { result[pair.key] = value }
            }
        }
        if let object = value as? [String: Any] {
            return object.reduce(into: [String: String]()) { result, pair in
                let value = string(pair.value)
                if !value.isEmpty { result[pair.key] = value }
            }
        }
        return [:]
    }

    private static func ruleSearch(_ value: Any?) -> RuleSearch {
        let raw = value as? [String: Any] ?? [:]
        return RuleSearch(
            bookList: string(raw["bookList"]),
            name: string(raw["name"]),
            author: string(raw["author"]),
            kind: string(raw["kind"]),
            wordCount: string(raw["wordCount"]),
            lastChapter: string(raw["lastChapter"]),
            intro: string(raw["intro"]),
            coverUrl: string(raw["coverUrl"]),
            bookUrl: string(raw["bookUrl"])
        )
    }

    private static func ruleBookInfo(_ value: Any?) -> RuleBookInfo {
        let raw = value as? [String: Any] ?? [:]
        return RuleBookInfo(
            name: string(raw["name"]),
            author: string(raw["author"]),
            intro: string(raw["intro"]),
            coverUrl: string(raw["coverUrl"]),
            tocUrl: string(raw["tocUrl"]),
            wordCount: string(raw["wordCount"]),
            lastChapter: string(raw["lastChapter"]),
            kind: string(raw["kind"])
        )
    }

    private static func ruleToc(_ value: Any?) -> RuleToc {
        let raw = value as? [String: Any] ?? [:]
        return RuleToc(
            chapterList: string(raw["chapterList"]),
            chapterName: string(raw["chapterName"]),
            chapterUrl: string(raw["chapterUrl"]),
            isVolume: string(raw["isVolume"])
        )
    }

    private static func ruleContent(_ value: Any?) -> RuleContent {
        let raw = value as? [String: Any] ?? [:]
        return RuleContent(
            content: string(raw["content"]),
            replaceRegex: string(raw["replaceRegex"])
        )
    }
}

enum BookSourceError: LocalizedError {
    case emptyImport
    case invalidURL
    case emptyRule(String)
    case network(String)
    case parse(String)

    var errorDescription: String? {
        switch self {
        case .emptyImport: return "没有解析到有效书源"
        case .invalidURL: return "书源地址不合法"
        case .emptyRule(let field): return "书源缺少规则：\(field)"
        case .network(let message): return "网络请求失败：\(message)"
        case .parse(let message): return "解析失败：\(message)"
        }
    }
}

extension String {
    /// 稳定短哈希：用来给书源生成 id，避免同名书源互相覆盖。
    var stableHash: String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }
}
