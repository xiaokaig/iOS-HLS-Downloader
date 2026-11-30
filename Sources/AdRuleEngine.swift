import Foundation
import WebKit

/// 广告规则引擎：全 App 只解析一次、编译一次域名规则，所有标签页共享结果。
///
/// 以前每个标签页的 Coordinator 各自缓存编译结果，开一个新标签就把上万条规则重编一遍，
/// 切后台时还会继续排队（实测 10 万条要 1000 秒以上）。这里把「解析 / 编译 / 分发给各 WebView」
/// 集中到单例，用版本号驱动，只有规则真的变了才重编。
@MainActor
final class AdRuleEngine: ObservableObject {
    static let shared = AdRuleEngine()

    /// 输入版本：规则文本或开关变化时 +1。
    @Published private(set) var ruleVersion = 0
    /// 已编译好的版本：-1 表示还没编译出任何规则组。
    @Published private(set) var compiledVersion = -1
    @Published private(set) var isCompiling = false
    @Published private(set) var domainCount = 0
    @Published private(set) var lastCompileSeconds: Double = 0
    /// 触发降级（超出时间预算，只加载已编译的部分）。
    @Published private(set) var degraded = false

    private struct Inputs: Equatable {
        var text: String
        var includeBuiltIn: Bool
        var full: Bool
        var resourceRules: Bool
    }

    private static let regularLimit = 12_000
    /// 「完整规则」也不再吃满全量：10 万条会让 WebKit 编译和内存都失控。
    private static let fullLimit = 30_000
    private static let cosmeticRegularLimit = 3_000
    private static let cosmeticFullLimit = 12_000
    private static let chunkSize = 500
    private static let compileBudget: TimeInterval = 25

    private var inputs = Inputs(text: "", includeBuiltIn: true, full: false, resourceRules: false)
    private var domains: Set<String> = []
    private var compiledLists: [WKContentRuleList] = []
    private var cosmeticSource: String?
    private var cosmeticSourceVersion = -1

    private init() {}

    // MARK: - 输入

    /// - Parameter resourceRules: 是否还要编译 WebKit 内容拦截器去挡图片/脚本等子资源。
    ///   编译上万条域名规则在真机上要几十秒到十几分钟，默认关掉，只靠导航层拦截。
    func configure(text: String, includeBuiltIn: Bool, full: Bool, resourceRules: Bool) {
        let next = Inputs(text: text, includeBuiltIn: includeBuiltIn, full: full, resourceRules: resourceRules)
        guard next != inputs else { return }
        inputs = next
        ruleVersion += 1
        degraded = false
        domainCount = 0
        compiledLists = []
        compiledVersion = -1
        cosmeticSource = nil
        cosmeticSourceVersion = -1
        domains = Self.parseDomains(
            from: text,
            includeBuiltIn: includeBuiltIn,
            limit: full ? Self.fullLimit : Self.regularLimit
        )
        domainCount = domains.count
        AppDiagnostics.shared.log(
            "ADBLOCK",
            "规则解析：\(domains.count) 个域名（完整模式=\(full)，内建=\(includeBuiltIn)，资源拦截=\(resourceRules)）"
        )
        guard resourceRules else {
            // 只做导航拦截：不编译内容拦截器，页面打开速度完全不受规则条数影响。
            compiledLists = []
            compiledVersion = ruleVersion
            isCompiling = false
            degraded = false
            return
        }
        compile()
    }

    // MARK: - 匹配

    func isBlocked(host: String) -> Bool {
        guard !domains.isEmpty else { return false }
        let normalized = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard normalized.contains(".") else { return false }
        var labels = normalized.split(separator: ".")
        while labels.count >= 2 {
            let candidate = labels.joined(separator: ".")
            if Self.neverBlock.contains(candidate) { return false }
            if domains.contains(candidate) { return true }
            labels.removeFirst()
        }
        return false
    }

    // MARK: - 分发

    var hasRuleLists: Bool { !compiledLists.isEmpty }

    /// 把当前已编译的规则组装进某个 WebView 的控制器；版本没变就什么都不做。
    func applyRules(to contentController: WKUserContentController) {
        contentController.removeAllContentRuleLists()
        compiledLists.forEach { contentController.add($0) }
    }

    func cosmeticScript() -> String? {
        if cosmeticSourceVersion != ruleVersion {
            cosmeticSourceVersion = ruleVersion
            cosmeticSource = Self.makeCosmeticScript(
                from: inputs.text,
                limit: inputs.full ? Self.cosmeticFullLimit : Self.cosmeticRegularLimit
            )
        }
        return cosmeticSource
    }

    // MARK: - 编译

    private func compile() {
        let target = ruleVersion
        let list = domains.sorted()
        guard !list.isEmpty else {
            compiledLists = []
            compiledVersion = target
            return
        }
        let chunks = stride(from: 0, to: list.count, by: Self.chunkSize).map {
            Array(list[$0..<min($0 + Self.chunkSize, list.count)])
        }
        isCompiling = true
        let started = Date()
        compile(chunks, index: 0, accumulated: [], target: target, started: started, forcedPartial: false)
    }

    private func compile(
        _ chunks: [[String]],
        index: Int,
        accumulated: [WKContentRuleList],
        target: Int,
        started: Date,
        forcedPartial: Bool
    ) {
        guard target == ruleVersion else {
            isCompiling = false
            return
        }
        guard index < chunks.count else {
            finish(accumulated, target: target, started: started, partial: false)
            return
        }
        // 超出时间预算就不再往下编：留着已编好的部分，先把网页放出来。
        if Date().timeIntervalSince(started) > Self.compileBudget, !accumulated.isEmpty {
            finish(accumulated, target: target, started: started, partial: true)
            return
        }
        compileChunk(chunks[index]) { [weak self] lists in
            guard let self else { return }
            Task { @MainActor in
                guard target == self.ruleVersion else {
                    self.isCompiling = false
                    return
                }
                self.compile(
                    chunks,
                    index: index + 1,
                    accumulated: accumulated + lists,
                    target: target,
                    started: started,
                    forcedPartial: forcedPartial
                )
            }
        }
    }

    private func finish(_ lists: [WKContentRuleList], target: Int, started: Date, partial: Bool) {
        compiledLists = lists
        compiledVersion = target
        isCompiling = false
        degraded = partial
        lastCompileSeconds = Date().timeIntervalSince(started)
        let seconds = String(format: "%.1f", lastCompileSeconds)
        AppDiagnostics.shared.log(
            "ADBLOCK",
            "网页资源规则已加载：\(domainCount) 个域名，规则组 \(lists.count) 组，耗时 \(seconds) 秒\(partial ? "（超时降级）" : "")"
        )
    }

    private func compileChunk(_ subset: [String], completion: @escaping ([WKContentRuleList]) -> Void) {
        guard let store = WKContentRuleListStore.default() else {
            completion([])
            return
        }
        let rules: [[String: Any]] = subset.map { domain in
            [
                "trigger": ["url-filter": ".*", "if-domain": [domain, "*." + domain]],
                "action": ["type": "block"]
            ]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: rules),
              let encoded = String(data: data, encoding: .utf8) else {
            completion([])
            return
        }
        // 标识符只跟内容有关：WebKit 会复用编译缓存，重启也不用重编。
        let identifier = "BrowserAdRules-\(Self.stableHash(subset.joined(separator: ",")))"
        store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: encoded) { list, error in
            guard let list else {
                let detail = error as NSError?
                let message = detail?.localizedDescription ?? "未知错误"
                DispatchQueue.main.async {
                    AppDiagnostics.shared.log("ERROR", "广告规则组编译失败 count=\(subset.count) error=\(message)")
                }
                completion([])
                return
            }
            completion([list])
        }
    }

    static func stableHash(_ text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }

    // MARK: - 解析

    /// 只收「纯域名」规则。带 `$` 修饰符、路径、通配、正则的都跳过：
    /// 菜单里无法用裸 if-domain 精确表达它们，硬降级会误杀整站（百度、DeepSeek 都被拦过）。
    static func parseDomains(from text: String, includeBuiltIn: Bool, limit: Int) -> Set<String> {
        var domains = includeBuiltIn ? builtInAdDomains : []
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if domains.count >= limit { break }
            var line = rawLine.trimmingCharacters(in: .whitespaces).lowercased()
            guard !line.isEmpty, !line.hasPrefix("!"), !line.hasPrefix("["), !line.hasPrefix("#") else { continue }
            if line.contains("$") || line.contains("##") || line.contains("#@#") || line.hasPrefix("@@") { continue }
            if line.hasPrefix("||") {
                line = String(line.dropFirst(2))
            } else {
                let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
                if fields.count >= 2, fields[0] == "0.0.0.0" || fields[0] == "127.0.0.1" {
                    line = String(fields[1])
                } else if fields.count > 1 {
                    continue
                }
            }
            if let host = normalizedDomain(line), isValidAdDomain(host) {
                domains.insert(host)
            }
        }
        return domains
    }

    private static func normalizedDomain(_ raw: String) -> String? {
        var value = raw
        if let cut = value.firstIndex(where: { "^/|*~?#".contains($0) }) {
            value = String(value[..<cut])
        }
        value = value.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return value.isEmpty ? nil : value
    }

    static func isValidAdDomain(_ domain: String) -> Bool {
        guard domain.utf8.count <= 253, domain.contains(".") else { return false }
        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        return labels.count >= 2 && labels.allSatisfy { label in
            label.utf8.count <= 63 &&
            label.range(of: #"^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$"#, options: .regularExpression) != nil
        }
    }

    // MARK: - 元素隐藏

    static func makeCosmeticScript(from text: String, limit: Int) -> String? {
        let entries: [[String: Any]] = text.split(separator: "\n", omittingEmptySubsequences: false).compactMap { raw in
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            guard let marker = line.range(of: "##"), !line.contains("#@#") else { return nil }
            let hosts = String(line[..<marker.lowerBound])
                .split(separator: ",")
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            let selector = String(line[marker.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !hosts.isEmpty, !selector.isEmpty, selector.count <= 500 else { return nil }
            return ["hosts": hosts, "selector": selector]
        }
        .prefix(limit)
        .map { $0 }
        guard !entries.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: entries),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return """
        (() => {
          const rules = \(json);
          const host = location.hostname.toLowerCase();
          const selectors = rules.filter(rule => rule.hosts.some(domain => host === domain || host.endsWith('.' + domain)))
            .map(rule => rule.selector);
          if (!selectors.length || document.getElementById('__app_ad_cosmetic_rules')) return;
          const style = document.createElement('style');
          style.id = '__app_ad_cosmetic_rules';
          style.textContent = selectors.map(selector => selector + '{display:none!important;visibility:hidden!important}').join('\\n');
          (document.head || document.documentElement).appendChild(style);
        })();
        """
    }

    /// 兜底白名单：这些主力站点即便被规则命中也不拦，避免解析口径问题再次误伤。
    private static let neverBlock: Set<String> = [
        "baidu.com", "deepseek.com", "github.com", "apple.com", "icloud.com",
        "bilibili.com", "zhihu.com", "weibo.com", "qq.com", "weixin.qq.com",
        "taobao.com", "tmall.com", "jd.com", "alipay.com", "xiaokaig.top",
        "doubao.com", "douyin.com", "youtube.com"
    ]

    private static let builtInAdDomains: Set<String> = [
        "doubleclick.net",
        "googlesyndication.com",
        "googleadservices.com",
        "adservice.google.com",
        "popads.net",
        "popcash.net",
        "propellerads.com",
        "taboola.com",
        "outbrain.com",
        "adnxs.com",
        "exoclick.com",
        "trafficjunky.net",
        "adsterra.com"
    ]
}
