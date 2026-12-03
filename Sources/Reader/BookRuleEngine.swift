import Foundation
import SwiftSoup

/// 阅读 3.0 书源规则求值。覆盖绝大多数源在用的写法：
/// CSS 选择器（含 `class.` / `id.` / `tag.` 前缀、`@text` / `@html` / `@attr` 后缀、索引）、
/// JSONPath（`$.data[*].title`）、正则（`:正则`）、`&&` 串联、`##正则##替换`、`{{变量}}`。
/// 明确不支持 `<js>` 与 XPath：遇到就返回空，由调用方记日志，不会让整条规则崩掉。
enum BookRuleEngine {

    // MARK: - 对外入口

    /// 取第一个非空结果，适合书名、作者、封面这类单值字段。
    static func first(_ rule: String, html: String, baseURL: URL?, variables: [String: String] = [:]) -> String {
        values(rule, html: html, baseURL: baseURL, variables: variables)
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    /// 取全部结果，适合列表字段的书名、链接等。
    static func values(_ rule: String, html: String, baseURL: URL?, variables: [String: String] = [:]) -> [String] {
        let expanded = expandVariables(rule, variables: variables)
        guard !expanded.isEmpty else { return [] }
        let segments = splitChain(expanded)
        guard !segments.isEmpty else { return [] }
        var currentHTML = html
        var results: [String] = []
        for (index, segment) in segments.enumerated() {
            let isLast = index == segments.count - 1
            let produced = evaluate(segment, html: currentHTML, baseURL: baseURL)
            if isLast {
                results = produced
            } else {
                // 下一段要吃上一段的结果：元素按 HTML 拼回去，文本原样拼。
                currentHTML = produced.joined(separator: "\n")
            }
        }
        return results.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// 直接在已选中的节点上套子规则：目录动辄几百章，每条都重新 parse 整页太慢。
    static func first(_ rule: String, element: Element, baseURL: URL?) -> String {
        let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.contains("&&") || trimmed.hasPrefix("$") || trimmed.hasPrefix(":")
            || trimmed.hasPrefix("<js>") || trimmed.hasPrefix("//") {
            let html = (try? element.outerHtml()) ?? ""
            return first(trimmed, html: html, baseURL: baseURL)
        }
        var selector = trimmed
        var replacement: (pattern: String, template: String)?
        if let range = selector.range(of: "##") {
            let head = String(selector[..<range.lowerBound])
            let rest = String(selector[range.upperBound...])
            if let second = rest.range(of: "##") {
                replacement = (String(rest[..<second.lowerBound]), String(rest[second.upperBound...]))
                selector = head
            }
        }
        var value = cssValues(selector, root: element, baseURL: baseURL).first ?? ""
        if let replacement {
            value = applyReplace(value, pattern: replacement.pattern, template: replacement.template)
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 取节点的内部 HTML：正文要保留换行，走 text 会被压成一段。
    static func htmlFragment(_ rule: String, html: String) -> String {
        var base = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = base.components(separatedBy: "@")
        if let last = parts.last, attributeName(last) != nil {
            base = parts.dropLast().joined(separator: "@")
        }
        guard !base.isEmpty else { return html }
        return values(base + "@html", html: html, baseURL: nil).first ?? ""
    }

    /// 列表容器可能是 HTML 节点，也可能是 JSON 数组里的对象，两者走不同的取值方式。
    enum Node {
        case element(Element)
        case json(Any)
    }

    /// 选列表：`$` 开头按 JSONPath 切 JSON，其余按 CSS 选节点。
    static func nodes(_ rule: String, html: String) throws -> [Node] {
        guard !rule.isEmpty else { return [] }
        let cleaned = cleanListRule(rule)
        if cleaned.hasPrefix("$") {
            guard let data = html.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
                return []
            }
            return JSONPath.query(cleaned, root: root).map { Node.json($0) }
        }
        let document = try SwiftSoup.parse(html)
        // 书源的列表规则带 `@` 链：`class.book-list@tag.li`。
        // 整串丢给 CSS 会因为 `@` 非法直接选空，这里和单值规则一样按段下钻。
        var current: [Element] = [document]
        for part in cleaned.components(separatedBy: "@") {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, attributeName(trimmed) == nil else { continue }
            let (selector, wantIndex) = splitIndex(normalizePrefix(trimmed))
            var next: [Element] = []
            for element in current {
                if selector.isEmpty {
                    next.append(element)
                    continue
                }
                guard let selected = try? element.select(selector) else { continue }
                next.append(contentsOf: selected.array())
            }
            if let wantIndex { next = pick(next, index: wantIndex) }
            current = next
            if current.isEmpty { return [] }
        }
        return current.map { Node.element($0) }
    }

    /// 在一个列表节点上取字段。
    static func first(_ rule: String, node: Node, baseURL: URL?) -> String {
        switch node {
        case .element(let element):
            return first(rule, element: element, baseURL: baseURL)
        case .json(let value):
            let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return "" }
            // 规则里允许简写：`title` / `.title` 都当 `$.title`。
            var path = trimmed
            if !path.hasPrefix("$") {
                path = path.hasPrefix(".") ? "$" + path : "$." + path
            }
            guard let first = JSONPath.query(path, root: value).first else { return "" }
            return JSONPath.string(first)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
    }

    /// 取列表容器：先按 `bookList` / `chapterList` 选中节点，再对每个节点套子规则。
    static func elements(_ rule: String, html: String) throws -> [Element] {
        guard !rule.isEmpty else { return [] }
        let document = try SwiftSoup.parse(html)
        let cleaned = cleanListRule(rule)
        return try document.select(cleaned).array()
    }

    // MARK: - 变量

    private static func expandVariables(_ rule: String, variables: [String: String]) -> String {
        var result = rule
        for (key, value) in variables {
            result = result.replacingOccurrences(of: "{{\(key)}}", with: value)
        }
        return result
    }

    // MARK: - 规则分段

    /// `&&` 串联，逗号不作为分隔符（CSS 里逗号是并列选择器）。
    private static func splitChain(_ rule: String) -> [String] {
        rule.components(separatedBy: "&&")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func cleanListRule(_ rule: String) -> String {
        var value = rule
        for prefix in ["@css:", "@CSS:"] where value.hasPrefix(prefix) {
            value = String(value.dropFirst(prefix.count))
        }
        if value.hasPrefix("@") { value = String(value.dropFirst()) }
        return normalizePrefix(value)
    }

    // MARK: - 单段求值

    private static func evaluate(_ segment: String, html: String, baseURL: URL?) -> [String] {
        // `规则##正则##替换`：先选，再替换。
        var selector = segment
        var replacement: (pattern: String, template: String)?
        if let range = segment.range(of: "##") {
            selector = String(segment[..<range.lowerBound])
            let rest = String(segment[range.upperBound...])
            if let second = rest.range(of: "##") {
                replacement = (String(rest[..<second.lowerBound]), String(rest[second.upperBound...]))
            }
        }

        var produced: [String]
        let trimmed = selector.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("$") {
            produced = jsonValues(trimmed, json: html)
        } else if trimmed.hasPrefix(":") {
            produced = regexValues(String(trimmed.dropFirst()), text: html)
        } else if trimmed.hasPrefix("<js>") || trimmed.hasPrefix("@js:") || trimmed.lowercased().hasPrefix("@xpath:") || trimmed.hasPrefix("//") {
            // 脚本规则和 XPath 这一版不跑；返回空让界面显示"该书源需要脚本"。
            produced = []
        } else {
            produced = cssValues(trimmed, html: html, baseURL: baseURL)
        }

        if let replacement {
            produced = produced.map { applyReplace($0, pattern: replacement.pattern, template: replacement.template) }
        }
        return produced
    }

    private static func applyReplace(_ text: String, pattern: String, template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }

    // MARK: - CSS

    private static func cssValues(_ rule: String, html: String, baseURL: URL?) -> [String] {
        guard let document = try? SwiftSoup.parse(html) else { return [] }
        return cssValues(rule, root: document, baseURL: baseURL)
    }

    private static func cssValues(_ rule: String, root: Element, baseURL: URL?) -> [String] {
        let parts = rule.components(separatedBy: "@")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !parts.isEmpty else { return [] }

        // 最后一段若是属性名，就是取值方式，不参与选择。
        var attribute: String?
        if let last = parts.last, let name = attributeName(last) {
            attribute = name
        }
        let selectorParts = attribute == nil ? parts : Array(parts.dropLast())

        var current: [Element] = [root]
        for (index, raw) in selectorParts.enumerated() {
            let (selector, wantIndex) = splitIndex(normalizePrefix(raw))
            var next: [Element] = []
            for element in current {
                if selector.isEmpty {
                    next.append(element)
                    continue
                }
                guard let selected = try? element.select(selector) else { continue }
                next.append(contentsOf: selected.array())
            }
            if index == selectorParts.count - 1, let wantIndex {
                next = pick(next, index: wantIndex)
            } else if index == 0 && selectorParts.count == 1, wantIndex == nil {
                // 只选一次时把全部结果都留着，由调用方决定取第一个还是全部。
            }
            current = next
            if current.isEmpty { return [] }
        }

        return current.compactMap { element in
            value(of: element, attribute: attribute, baseURL: baseURL)
        }
    }

    private static func pick(_ elements: [Element], index: Int) -> [Element] {
        if index >= 0 {
            return index < elements.count ? [elements[index]] : []
        }
        let target = elements.count + index
        return target >= 0 && target < elements.count ? [elements[target]] : []
    }

    private static func attributeName(_ part: String) -> String? {
        let lowered = part.lowercased()
        if lowered.hasPrefix("attr.") { return String(part.dropFirst(5)) }
        switch lowered {
        case "text", "owntext", "textnodes", "html", "outerhtml", "all": return lowered
        default: break
        }
        // 常见属性：href / src / content / value / data-src 之类
        if lowered.hasPrefix("data-") { return part }
        return nil
    }

    private static func value(of element: Element, attribute: String?, baseURL: URL?) -> String? {
        switch attribute {
        case nil:
            return (try? element.text()) ?? ""
        case "text", "textnodes":
            return (try? element.text()) ?? ""
        case "owntext":
            return (try? element.ownText()) ?? ""
        case "html":
            return (try? element.html()) ?? ""
        case "outerhtml", "all":
            return (try? element.outerHtml()) ?? ""
        default:
            let name = attribute ?? ""
            let raw = (try? element.attr(name)) ?? ""
            guard !raw.isEmpty else { return "" }
            if ["href", "src", "data-src", "data-original", "content"].contains(name.lowercased()),
               let url = resolve(raw, base: baseURL) {
                return url.absoluteString
            }
            return raw
        }
    }

    private static func resolve(_ raw: String, base: URL?) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("javascript"), !trimmed.hasPrefix("#") else { return nil }
        if trimmed.hasPrefix("//") {
            return URL(string: "https:" + trimmed)
        }
        if let url = URL(string: trimmed), url.scheme != nil {
            return url
        }
        guard let base else { return nil }
        return URL(string: trimmed, relativeTo: base)?.absoluteURL
    }

    /// Legado 的选择器方言：`class.x` → `.x`，`id.x` → `#x`，`tag.x` → `x`。
    ///
    /// `class.a b c` 在 Legado 里表示"同时具备 a、b、c 三个 class"，必须翻成 CSS 的
    /// 交集写法 `.a.b.c`；照字面当后代选择器用会一条都选不到，这也是大量源"无结果"的原因。
    private static func normalizePrefix(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("class.") {
            let names = String(value.dropFirst(6))
                .split(whereSeparator: { $0 == " " || $0 == "\t" })
                .map(String.init)
                .filter { !$0.isEmpty }
            if !names.isEmpty {
                value = names.map { "." + $0 }.joined()
            }
        } else if value.hasPrefix("id.") {
            value = "#" + String(value.dropFirst(3))
        } else if value.hasPrefix("tag.") {
            value = String(value.dropFirst(4))
        }
        return value
    }

    /// 抽出尾部的索引：`class.item.0`、`class.item[-1]`。
    private static func splitIndex(_ raw: String) -> (String, Int?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasSuffix("]"), let open = trimmed.lastIndex(of: "[") {
            let inside = String(trimmed[trimmed.index(after: open)..<trimmed.index(before: trimmed.endIndex)])
            if let index = Int(inside) {
                return (String(trimmed[..<open]), index)
            }
        }
        // 只有最后一段是纯数字时才当索引，避免吃掉 `.list-item-2` 这类合法 class。
        if let dot = trimmed.lastIndex(of: ".") {
            let tail = String(trimmed[trimmed.index(after: dot)...])
            if let index = Int(tail), !tail.isEmpty {
                let head = String(trimmed[..<dot])
                if !head.isEmpty { return (head, index) }
            }
        }
        return (trimmed, nil)
    }

    // MARK: - 正则

    private static func regexValues(_ pattern: String, text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else { return [] }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = regex.matches(in: text, options: [], range: range)
        return matches.compactMap { match in
            let group = match.numberOfRanges > 1 ? 1 : 0
            guard let resultRange = Range(match.range(at: group), in: text) else { return nil }
            return String(text[resultRange])
        }
    }

    // MARK: - JSONPath

    private static func jsonValues(_ path: String, json: String) -> [String] {
        guard let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return [] }
        return JSONPath.query(path, root: root).compactMap { JSONPath.string($0) }
    }
}

/// 够用的 JSONPath 子集：`$`、`.key`、`[*]`、`[0]`、`['key']`、`..key`（按任意层级找）。
enum JSONPath {
    static func query(_ path: String, root: Any) -> [Any] {
        var tokens = tokenize(path)
        var current: [Any] = [root]
        while !tokens.isEmpty {
            let token = tokens.removeFirst()
            var next: [Any] = []
            for value in current {
                switch token {
                case .key(let key, let recursive):
                    if recursive {
                        next.append(contentsOf: deepValues(value, key: key))
                    } else if let dict = value as? [String: Any], let child = dict[key] {
                        next.append(child)
                    }
                case .index(let index):
                    if let array = value as? [Any] {
                        if index >= 0, index < array.count { next.append(array[index]) }
                        else if index < 0, array.count + index >= 0 { next.append(array[array.count + index]) }
                    }
                case .all:
                    if let array = value as? [Any] {
                        next.append(contentsOf: array)
                    } else if let dict = value as? [String: Any] {
                        next.append(contentsOf: dict.values)
                    }
                }
            }
            current = next
            if current.isEmpty { return [] }
        }
        return current
    }

    static func string(_ value: Any) -> String? {
        switch value {
        case let text as String: return text
        case let number as NSNumber: return number.stringValue
        case is NSNull: return nil
        case let dict as [String: Any]:
            guard let data = try? JSONSerialization.data(withJSONObject: dict) else { return nil }
            return String(data: data, encoding: .utf8)
        case let array as [Any]:
            guard let data = try? JSONSerialization.data(withJSONObject: array) else { return nil }
            return String(data: data, encoding: .utf8)
        default: return nil
        }
    }

    private enum Token {
        case key(String, recursive: Bool)
        case index(Int)
        case all
    }

    private static func tokenize(_ path: String) -> [Token] {
        var tokens: [Token] = []
        var rest = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if rest.hasPrefix("$") { rest = String(rest.dropFirst()) }
        var recursiveNext = false
        while !rest.isEmpty {
            if rest.hasPrefix("..") {
                rest = String(rest.dropFirst(2))
                recursiveNext = true
                continue
            }
            if rest.hasPrefix(".") {
                rest = String(rest.dropFirst())
                continue
            }
            if rest.hasPrefix("[") {
                guard let close = rest.firstIndex(of: "]") else { break }
                let inside = String(rest[rest.index(after: rest.startIndex)..<close])
                rest = String(rest[rest.index(after: close)...])
                recursiveNext = false
                if inside == "*" {
                    tokens.append(.all)
                } else if let index = Int(inside) {
                    tokens.append(.index(index))
                } else {
                    let key = inside.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
                    tokens.append(.key(key, recursive: false))
                }
                continue
            }
            // 读到下一个 . 或 [ 为止
            let stop = rest.firstIndex { $0 == "." || $0 == "[" } ?? rest.endIndex
            let key = String(rest[..<stop])
            rest = String(rest[stop...])
            if !key.isEmpty {
                tokens.append(.key(key, recursive: recursiveNext))
            }
            recursiveNext = false
        }
        return tokens
    }

    private static func deepValues(_ value: Any, key: String) -> [Any] {
        var found: [Any] = []
        if let dict = value as? [String: Any] {
            if let child = dict[key] { found.append(child) }
            for child in dict.values { found.append(contentsOf: deepValues(child, key: key)) }
        } else if let array = value as? [Any] {
            for child in array { found.append(contentsOf: deepValues(child, key: key)) }
        }
        return found
    }
}
