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

/// 单个订阅允许的最大字节数。规则文件正常在几百 KB 到几 MB，超过这个量级说明源不对
/// （或者被 CDN 换成了别的东西），没必要把内存和主线程一起拖死。
/// 放在类型外面：后台下载线程要直接读，不能挂在主 actor 上。
private let adMaxSubscriptionBytes: Int64 = 32 * 1024 * 1024

/// 订阅文件超过上限：直接放弃这一条，保留本地旧规则。
struct SubscriptionTooLarge: LocalizedError {
    let limit: Int64
    let expected: Int64

    var errorDescription: String? {
        let size = ByteCountFormatter.string(fromByteCount: expected > 0 ? expected : limit, countStyle: .file)
        let cap = ByteCountFormatter.string(fromByteCount: limit, countStyle: .file)
        return "订阅文件约 \(size)，超过上限 \(cap)"
    }
}

/// 广告规则仓库：管理订阅列表、自定义规则，并把启用中的规则合并成一段文本交给 WebKit。
@MainActor
final class AdBlockStore: ObservableObject {
    static let shared = AdBlockStore()

    @Published private(set) var subscriptions: [AdSubscription] = []
    @Published private(set) var customRules: [String] = []
    @Published private(set) var isRefreshing = false
    @Published private(set) var status: String = "尚未更新"

    /// 更新阶段：下载订阅 → 合并解析 → 交给引擎编译。
    enum RefreshPhase: Equatable {
        case idle
        case downloading
        case merging
        case finished
    }

    /// 单个订阅在这次更新里的状态，供列表逐行显示。
    enum SubscriptionState: Equatable {
        case waiting
        case downloading(received: Int64, expected: Int64)
        case done(count: Int)
        case failed
    }

    @Published private(set) var refreshPhase: RefreshPhase = .idle
    @Published private(set) var refreshCompleted = 0
    @Published private(set) var refreshTotal = 0
    @Published private(set) var refreshCurrentName = ""
    @Published private(set) var refreshCurrentID: String?
    @Published private(set) var subscriptionStates: [String: SubscriptionState] = [:]
    @Published private(set) var refreshStartedAt: Date?
    @Published private(set) var refreshFinishedAt: Date?

    private var refreshTask: Task<Void, Never>?
    /// 每一轮更新一个 token：上一轮迟到的进度回调 / 结果写入靠它丢弃。
    private var refreshRunID = UUID()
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

    /// 点「更新」走这里：包成可取消的 Task，UI 的取消按钮才有东西可取消。
    /// 自动更新（refreshIfNeeded）也走同一条路，保证「取消」对两种来源都有效。
    func startRefresh() {
        guard !isRefreshing else { return }
        // 先把状态立起来再建 Task：否则连点两下会起两个任务，后一个把前一个的句柄顶掉，
        // 「取消」就失效了。整个下载 + 合并过程 isRefreshing 都为 true，合并阶段不会被再启动一次。
        isRefreshing = true
        let runID = UUID()
        refreshRunID = runID
        refreshTask = Task { [weak self] in
            await self?.runRefresh(runID: runID)
            // 只有句柄仍属于本轮任务时才清空：上一轮收尾不能把新一轮的句柄抹掉。
            guard let self, self.refreshRunID == runID else { return }
            self.refreshTask = nil
        }
    }

    func cancelRefresh() {
        guard isRefreshing else { return }
        refreshTask?.cancel()
        // 任务句柄清掉，避免下一轮拿到一个已经结束的 Task 反复 cancel。
        refreshTask = nil
        status = "已取消更新：已下载的订阅已保存，其余保留旧规则"
        AppDiagnostics.shared.log("ADBLOCK", "用户取消订阅更新（已完成 \(refreshCompleted)/\(refreshTotal)）")
    }

    /// 真正的更新流程。只允许通过 `startRefresh()` 调度，这样手动 / 自动更新共享同一个可取消的 Task。
    private func runRefresh(runID: UUID) async {
        // 调用方是 startRefresh()，进来时 isRefreshing 已经是 true（并会保持到合并结束）。
        let targets = subscriptions.filter(\.enabled)
        let startedAt = Date()
        refreshPhase = .downloading
        refreshStartedAt = startedAt
        refreshFinishedAt = nil
        refreshTotal = targets.count
        refreshCompleted = 0
        refreshCurrentName = ""
        refreshCurrentID = nil
        let initialStates: [String: SubscriptionState] = Dictionary(
            uniqueKeysWithValues: targets.map { ($0.id, SubscriptionState.waiting) }
        )
        subscriptionStates = initialStates
        status = "正在更新 0/\(targets.count) 个订阅…"
        var succeeded = 0
        var failures: [String] = []
        var cancelled = false

        for (offset, subscription) in targets.enumerated() {
            if Task.isCancelled {
                cancelled = true
                break
            }
            refreshCurrentName = subscription.name
            refreshCurrentID = subscription.id
            subscriptionStates[subscription.id] = .downloading(received: 0, expected: 0)
            status = "正在更新 \(offset + 1)/\(targets.count)：\(subscription.name)"
            do {
                let (lines, skipped) = try await Self.download(subscription) { [weak self] received, expected in
                    DispatchQueue.main.async {
                        // 回调是异步派发的：必须确认这条订阅仍是在下载项、状态仍是 downloading，
                        // 否则上一轮延迟到达的回调会把「完成」覆盖成「下载中」。
                        guard let self, self.refreshRunID == runID, self.refreshCurrentID == subscription.id else { return }
                        guard case .downloading = (self.subscriptionStates[subscription.id] ?? SubscriptionState.failed) else { return }
                        self.subscriptionStates[subscription.id] = .downloading(received: received, expected: expected)
                    }
                }
                if Task.isCancelled {
                    cancelled = true
                    break
                }
                try write(lines, id: subscription.id)
                if let index = subscriptions.firstIndex(where: { $0.id == subscription.id }) {
                    subscriptions[index].ruleCount = lines.count
                    subscriptions[index].skipped = skipped
                    subscriptions[index].updatedAt = Date()
                }
                subscriptionStates[subscription.id] = .done(count: lines.count)
                succeeded += 1
            } catch {
                if Task.isCancelled {
                    cancelled = true
                    break
                }
                subscriptionStates[subscription.id] = .failed
                failures.append(subscription.name)
                AppDiagnostics.shared.log("ADBLOCK", "订阅下载失败：\(subscription.name) · \(error.localizedDescription)")
            }
            refreshCompleted = offset + 1
        }

        refreshCurrentName = ""
        refreshCurrentID = nil
        refreshFinishedAt = Date()
        persist()

        if cancelled {
            // 已经下载完的订阅照旧生效；没下到的清掉行内状态，回落到「上次更新」。
            refreshPhase = .idle
            subscriptionStates = [:]
            rebuildMerged()
            status = "已取消更新：完成 \(refreshCompleted)/\(refreshTotal) 个订阅，其余保留旧规则"
            isRefreshing = false
            AppDiagnostics.shared.log("ADBLOCK", "订阅更新已取消：完成 \(refreshCompleted)/\(refreshTotal)")
            return
        }

        refreshPhase = .merging
        status = "正在合并规则…"
        // 让「合并中」这一帧有机会画出来，再进同步的合并计算。
        await Task.yield()
        rebuildMerged()

        let elapsed = String(format: "%.1f", Date().timeIntervalSince(startedAt))
        if succeeded == 0 {
            status = "更新失败：所有订阅均不可用"
        } else if failures.isEmpty {
            status = "更新完成：\(succeeded) 个订阅 · 用时 \(elapsed) 秒"
        } else {
            status = "更新完成 \(succeeded) 个；失败：\(failures.joined(separator: "、"))（保留旧规则）· 用时 \(elapsed) 秒"
        }
        refreshPhase = .finished
        // 合并（rebuildMerged）也算在更新过程里：它结束之前不允许再启动一轮。
        isRefreshing = false
        AppDiagnostics.shared.log("ADBLOCK", "订阅更新：成功 \(succeeded) / 失败 \(failures.count)，用时 \(elapsed) 秒")
    }

    /// 按自动更新间隔判断是否需要刷新。
    /// 走 `startRefresh()` 而不是直接跑更新流程：自动更新同样要能被「取消」按钮取消。
    func refreshIfNeeded(interval: TimeInterval) {
        guard interval > 0, !isRefreshing else { return }
        let last = UserDefaults.standard.double(forKey: lastUpdatedKey)
        guard Date().timeIntervalSince1970 - last >= interval else { return }
        startRefresh()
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

    /// 流式下载，边收边回调字节数，订阅页才有真实的下载进度可显示。
    /// nonisolated：逐字节累积几 MB 的文本不能放在主 actor 上跑。
    nonisolated private static func download(
        _ subscription: AdSubscription,
        onProgress: @escaping (Int64, Int64) -> Void
    ) async throws -> ([String], Int) {
        guard let url = URL(string: subscription.url) else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 45
        request.setValue("text/plain", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        // Content-Length 只当提示用：先按它拒绝明显超限的响应，但真正收数据时还要再数一遍，
        // 因为服务器可以给假的长度，也可能完全没有长度（chunked）。
        let expected = http.expectedContentLength > 0 ? http.expectedContentLength : 0
        if expected > adMaxSubscriptionBytes {
            throw SubscriptionTooLarge(limit: adMaxSubscriptionBytes, expected: expected)
        }
        var buffer: [UInt8] = []
        let reserved = expected > 0 ? Int(min(expected, adMaxSubscriptionBytes)) : 256 * 1024
        buffer.reserveCapacity(reserved)
        var lastReported = 0
        for try await byte in bytes {
            buffer.append(byte)
            if Int64(buffer.count) > adMaxSubscriptionBytes {
                throw SubscriptionTooLarge(limit: adMaxSubscriptionBytes, expected: expected)
            }
            if buffer.count - lastReported >= 64 * 1024 {
                lastReported = buffer.count
                onProgress(Int64(buffer.count), expected)
            }
            if Task.isCancelled { throw CancellationError() }
        }
        onProgress(Int64(buffer.count), expected)
        guard let text = String(data: Data(buffer), encoding: .utf8) else {
            throw URLError(.badServerResponse)
        }
        return parse(text)
    }

    /// 把 ABP / hosts 文本归一化成「域名行 + 元素隐藏行」，其余规则计入跳过。
    nonisolated static func parse(_ text: String) -> ([String], Int) {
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

    nonisolated static func isValidAdDomain(_ domain: String) -> Bool {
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

    /// 整体进度：已完成订阅数 + 当前订阅已下载的比例，0…1。
    var refreshFraction: Double {
        guard refreshTotal > 0 else { return 0 }
        var done = Double(refreshCompleted)
        if let id = refreshCurrentID,
           case let .downloading(received, expected)? = subscriptionStates[id],
           expected > 0 {
            done += min(1, Double(received) / Double(expected))
        }
        return min(1, done / Double(refreshTotal))
    }

    /// 列表每一行在更新过程中显示的状态；没有进行中的更新时回落到「上次更新」。
    func stateText(for subscription: AdSubscription) -> String {
        guard let state = subscriptionStates[subscription.id] else {
            return lastUpdatedText(for: subscription)
        }
        switch state {
        case .waiting:
            return "等待中"
        case let .downloading(received, expected):
            if expected > 0 {
                let percent = min(100, Int(Double(received) / Double(expected) * 100))
                return "下载中 \(percent)%（\(Self.byteText(received)) / \(Self.byteText(expected))）"
            }
            return "下载中 \(Self.byteText(received))"
        case let .done(count):
            return "完成 · \(count.formatted()) 条"
        case .failed:
            return "失败 · 保留旧规则"
        }
    }

    static func byteText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }
}
