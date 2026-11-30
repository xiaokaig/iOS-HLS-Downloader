import Foundation
import SwiftUI

/// 一个广告规则订阅源。
struct AdSubscription: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var url: String
    var enabled: Bool = true
    var ruleCount: Int = 0
    var skipped: Int = 0
    var updatedAt: Date?
    var isBuiltin: Bool = false
}

/// 广告规则仓库：管理订阅列表、自定义规则，并把启用中的规则合并成一段文本交给 WebKit。
@MainActor
final class AdBlockStore: ObservableObject {
    static let shared = AdBlockStore()

    @Published private(set) var subscriptions: [AdSubscription] = []
    @Published private(set) var customRules: [String] = []
    @Published private(set) var isRefreshing = false
    @Published private(set) var status: String = "尚未更新"
    /// 合并后的规则文本（订阅 + 自定义），供规则引擎解析用；不放进 UserDefaults 观察，避免每次 UI 更新都比较几 MB 字符串。
    @Published private(set) var mergedText: String = ""
    /// 规则内容版本：每次重建合并文本 +1，引擎据此判断要不要重编。
    @Published private(set) var rulesVersion = 0

    private let metadataKey = "adSubscriptions.v1"
    private let customKey = "adCustomRules.v1"
    private let mergedKey = "adBlockRulesMerged"
    private let summaryKey = "adBlockSummary"
    private let lastUpdatedKey = "adRulesLastUpdatedAt"
    private let legacyCustomKey = "customAdDomains"

    static let builtinFeeds: [(id: String, name: String, url: String)] = [
        ("easylist", "EasyList", "https://easylist.to/easylist/easylist.txt"),
        ("easylist-china", "EasyList China", "https://easylist-downloads.adblockplus.org/easylistchina.txt"),
        ("cjx", "CJX's Annoyance", "https://raw.githubusercontent.com/cjx82630/cjxlist/master/cjx-annoyance.txt"),
        ("easyprivacy", "EasyList Privacy", "https://easylist-downloads.adblockplus.org/easyprivacy.txt"),
        ("warning-removal", "EasyList Warning Removal", "https://easylist-msie.adblockplus.org/antiadblockfilters.txt"),
        ("ruadlist", "老毛子", "https://easylist-downloads.adblockplus.org/ruadlist+easylist.txt"),
    ]

    private init() {
        load()
    }

    private var supportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AdBlockRules", isDirectory: true)
    }

    private func fileURL(for id: String) -> URL {
        supportDirectory.appendingPathComponent("\(id).txt")
    }

    // MARK: - 读写

    private func load() {
        try? FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)

        if let data = UserDefaults.standard.data(forKey: metadataKey),
           let saved = try? JSONDecoder().decode([AdSubscription].self, from: data) {
            subscriptions = saved
        } else {
            subscriptions = Self.builtinFeeds.map {
                AdSubscription(id: $0.id, name: $0.name, url: $0.url, isBuiltin: true)
            }
        }
        // 补齐新增的内建源
        for feed in Self.builtinFeeds where !subscriptions.contains(where: { $0.id == feed.id }) {
            subscriptions.append(AdSubscription(id: feed.id, name: feed.name, url: feed.url, isBuiltin: true))
        }

        if let data = UserDefaults.standard.data(forKey: customKey),
           let saved = try? JSONDecoder().decode([String].self, from: data) {
            customRules = saved
        } else {
            // 从旧版本的单行文本迁移
            let legacy = UserDefaults.standard.string(forKey: legacyCustomKey) ?? ""
            customRules = legacy
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }

        let merged = UserDefaults.standard.string(forKey: mergedKey) ?? ""
        mergedText = merged
        syncRuleEngine()
        if !merged.isEmpty {
            status = "已生效：\(Self.lineCount(merged)) 条规则"
            UserDefaults.standard.set(
                "\(subscriptions.filter(\.enabled).count) 个订阅 · 自定义 \(customRules.count) 条",
                forKey: summaryKey
            )
        }
        persist()
    }

    /// 启动时就把合并规则喂给引擎，避免第一个标签页导航时还没有规则可用。
    /// 开关值直接读 UserDefaults，口径与 AppStorage 默认值保持一致。
    private func syncRuleEngine() {
        let defaults = UserDefaults.standard
        AdRuleEngine.shared.configure(
            text: mergedText,
            includeBuiltIn: defaults.object(forKey: "adBlockBuiltinEnabled") as? Bool ?? true,
            full: defaults.object(forKey: "adBlockFullRules") as? Bool ?? false,
            resourceRules: defaults.object(forKey: "adBlockResourceRulesEnabled") as? Bool ?? false
        )
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(subscriptions) {
            UserDefaults.standard.set(data, forKey: metadataKey)
        }
        if let data = try? JSONEncoder().encode(customRules) {
            UserDefaults.standard.set(data, forKey: customKey)
        }
    }

    private func write(_ lines: [String], id: String) throws {
        try FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        try lines.joined(separator: "\n").write(to: fileURL(for: id), atomically: true, encoding: .utf8)
    }

    private func storedLines(id: String) -> [String] {
        guard let text = try? String(contentsOf: fileURL(for: id), encoding: .utf8) else { return [] }
        return text.components(separatedBy: .newlines).filter { !$0.isEmpty }
    }

    /// 把启用中的订阅与自定义规则合并成一段文本，写进 UserDefaults 供浏览器读取。
    func rebuildMerged() {
        var lines = customRules
        for subscription in subscriptions where subscription.enabled {
            lines.append(contentsOf: storedLines(id: subscription.id))
        }
        let merged = Array(Set(lines)).sorted().joined(separator: "\n")
        UserDefaults.standard.set(merged, forKey: mergedKey)
        mergedText = merged
        rulesVersion += 1
        syncRuleEngine()
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastUpdatedKey)
        status = merged.isEmpty ? "尚无可用规则" : "已生效：\(Self.lineCount(merged)) 条规则"
        let enabledCount = subscriptions.filter(\.enabled).count
        UserDefaults.standard.set(
            merged.isEmpty ? "" : "\(enabledCount) 个订阅 · 自定义 \(customRules.count) 条",
            forKey: summaryKey
        )
    }

    // MARK: - 订阅

    func setEnabled(_ enabled: Bool, id: String) {
        guard let index = subscriptions.firstIndex(where: { $0.id == id }) else { return }
        subscriptions[index].enabled = enabled
        persist()
        rebuildMerged()
    }

    @discardableResult
    func addSubscription(name: String, url: String) -> Bool {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URL(string: trimmedURL), ["http", "https"].contains(parsed.scheme?.lowercased() ?? ""), parsed.host != nil else {
            return false
        }
        let displayName = trimmedName.isEmpty ? (parsed.host ?? "自定义订阅") : trimmedName
        let subscription = AdSubscription(
            id: "custom-\(UUID().uuidString.prefix(8))",
            name: displayName,
            url: parsed.absoluteString
        )
        subscriptions.append(subscription)
        persist()
        rebuildMerged()
        return true
    }

    func removeSubscription(id: String) {
        guard let index = subscriptions.firstIndex(where: { $0.id == id }), !subscriptions[index].isBuiltin else { return }
        let removed = subscriptions.remove(at: index)
        try? FileManager.default.removeItem(at: fileURL(for: removed.id))
        persist()
        rebuildMerged()
    }

    func refreshAll() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        let targets = subscriptions.filter(\.enabled)
        status = "正在更新 \(targets.count) 个订阅…"
        var succeeded = 0
        var failures: [String] = []

        for index in subscriptions.indices where subscriptions[index].enabled {
            let subscription = subscriptions[index]
            do {
                let (lines, skipped) = try await Self.download(subscription)
                try write(lines, id: subscription.id)
                subscriptions[index].ruleCount = lines.count
                subscriptions[index].skipped = skipped
                subscriptions[index].updatedAt = Date()
                succeeded += 1
            } catch {
                failures.append(subscription.name)
            }
        }

        isRefreshing = false
        persist()
        rebuildMerged()
        if succeeded == 0 {
            status = "更新失败：所有订阅均不可用"
        } else if failures.isEmpty {
            status = "更新完成：\(succeeded) 个订阅"
        } else {
            status = "更新完成 \(succeeded) 个；失败：\(failures.joined(separator: "、"))（保留旧规则）"
        }
        AppDiagnostics.shared.log("ADBLOCK", "订阅更新：成功 \(succeeded) / 失败 \(failures.count)")
    }

    /// 按自动更新间隔判断是否需要刷新。
    func refreshIfNeeded(interval: TimeInterval) async {
        guard interval > 0, !isRefreshing else { return }
        let last = UserDefaults.standard.double(forKey: lastUpdatedKey)
        guard Date().timeIntervalSince1970 - last >= interval else { return }
        await refreshAll()
    }

    // MARK: - 自定义规则

    func addCustomRule(_ rule: String) {
        let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !customRules.contains(trimmed) else { return }
        customRules.append(trimmed)
        persist()
        rebuildMerged()
    }

    func removeCustomRules(at offsets: IndexSet) {
        customRules.remove(atOffsets: offsets)
        persist()
        rebuildMerged()
    }

    func removeCustomRule(_ rule: String) {
        customRules.removeAll { $0 == rule }
        persist()
        rebuildMerged()
    }

    /// 当前启用规则总数（订阅 + 自定义），用于设置页摘要。
    var activeRuleCount: Int {
        let stored = subscriptions.filter(\.enabled).reduce(0) { $0 + $1.ruleCount }
        return stored + customRules.count
    }

    // MARK: - 下载与解析

    private static func download(_ subscription: AdSubscription) async throws -> ([String], Int) {
        guard let url = URL(string: subscription.url) else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 45
        request.setValue("text/plain", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let text = String(data: data, encoding: .utf8) else {
            throw URLError(.badServerResponse)
        }
        return parse(text)
    }

    /// 把 ABP / hosts 文本归一化成「域名行 + 元素隐藏行」，其余规则计入跳过。
    static func parse(_ text: String) -> ([String], Int) {
        var domains = Set<String>()
        var cosmetic = Set<String>()
        var skipped = 0

        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("!") || line.hasPrefix("[") { continue }
            if line.hasPrefix("@@") {
                skipped += 1
                continue
            }
            if line.contains("##"), !line.contains("#@#"), !line.hasPrefix("##") {
                cosmetic.insert(line)
                continue
            }
            let normalized = line.lowercased()
            if normalized.hasPrefix("||") {
                let body = String(normalized.dropFirst(2))
                let host = String(body.prefix { $0 != "^" && $0 != "/" && $0 != "$" && $0 != "*" && $0 != "|" })
                if isValidAdDomain(host) { domains.insert(host) } else { skipped += 1 }
            } else {
                let fields = normalized.split(whereSeparator: { $0.isWhitespace })
                if fields.count >= 2, fields[0] == "0.0.0.0" || fields[0] == "127.0.0.1" {
                    var accepted = 0
                    for field in fields.dropFirst() {
                        let host = String(field)
                        if isValidAdDomain(host) {
                            domains.insert(host)
                            accepted += 1
                        }
                    }
                    if accepted == 0 { skipped += 1 }
                } else if isValidAdDomain(normalized) {
                    domains.insert(normalized)
                } else {
                    skipped += 1
                }
            }
        }

        return (domains.sorted() + cosmetic.sorted(), skipped)
    }

    static func isValidAdDomain(_ domain: String) -> Bool {
        guard domain.utf8.count <= 253, domain.contains(".") else { return false }
        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        return labels.count >= 2 && labels.allSatisfy { label in
            label.utf8.count <= 63 &&
            label.range(of: #"^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$"#, options: .regularExpression) != nil
        }
    }

    static func lineCount(_ text: String) -> Int {
        text.components(separatedBy: .newlines).filter { !$0.isEmpty }.count
    }

    func lastUpdatedText(for subscription: AdSubscription) -> String {
        let count = subscription.ruleCount > 0 ? "\(subscription.ruleCount.formatted()) 条规则" : "尚未下载"
        guard let updatedAt = subscription.updatedAt else { return count }
        let relative = RelativeDateTimeFormatter()
        relative.locale = Locale(identifier: "zh_CN")
        relative.unitsStyle = .full
        return "\(count) · 上次更新于 \(relative.localizedString(for: updatedAt, relativeTo: Date()))"
    }
}
