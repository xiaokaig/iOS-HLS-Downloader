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
    /// 编译进度：已编译好的规则组数 / 总组数，供订阅页画进度条。
    @Published private(set) var compiledGroups = 0
    @Published private(set) var totalGroups = 0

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
        let target = ruleVersion
        // 新规则解析完成前，旧域名集合与已编译的规则组继续生效，不清空：
        // 以前这里立刻 domains = [] / compiledVersion = -1，解析那几百毫秒里导航层等于完全不拦。
        // 域名和新列表要等解析（以及编译）完成、且版本号仍是本轮时才一次性替换。
        compiledGroups = 0
        totalGroups = 0
        cosmeticSource = nil
        cosmeticSourceVersion = -1
        // 解析上万条规则要几百毫秒，以前在主线程上做，正好撞上首帧和首次导航，这里挪到后台队列。
        // 解析期间 isBlocked 继续用上一份 domains，不会出现「规则真空」；解析结果带回主线程、
        // 且版本号仍是本轮时，才整体替换。
        let limit = full ? Self.fullLimit : Self.regularLimit
        let cacheKey = Self.fingerprint(next, limit: limit)
        let started = Date()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            // 规则没变的话直接读上次落盘的域名集合：真机实测解析 3 万条要 1.45 秒，
            // 读缓存几十毫秒，冷启动那一下就省下来了（解析结果本身已经限过条数，存下来不会膨胀）。
            if let cached = Self.loadCachedDomains(key: cacheKey) {
                DispatchQueue.main.async {
                    guard let self else { return }
                    let seconds = String(format: "%.2f", Date().timeIntervalSince(started))
                    self.applyDomains(
                        cached,
                        target: target,
                        full: full,
                        includeBuiltIn: includeBuiltIn,
                        resourceRules: resourceRules,
                        seconds: seconds,
                        cached: true
                    )
                }
                return
            }
            let parsed = Self.parseDomains(from: text, includeBuiltIn: includeBuiltIn, limit: limit)
            Self.saveCachedDomains(parsed, key: cacheKey)
            DispatchQueue.main.async {
                guard let self else { return }
                let seconds = String(format: "%.2f", Date().timeIntervalSince(started))
                self.applyDomains(
                    parsed,
                    target: target,
                    full: full,
                    includeBuiltIn: includeBuiltIn,
                    resourceRules: resourceRules,
                    seconds: seconds,
                    cached: false
                )
            }
        }
    }

    private func applyDomains(
        _ parsed: Set<String>,
        target: Int,
        full: Bool,
        includeBuiltIn: Bool,
        resourceRules: Bool,
        seconds: String,
        cached: Bool
    ) {
        guard target == ruleVersion else { return }
        domains = parsed
        domainCount = parsed.count
        AppDiagnostics.shared.log(
            "ADBLOCK",
            "规则解析：\(parsed.count) 个域名（完整模式=\(full)，内建=\(includeBuiltIn)，资源拦截=\(resourceRules)，用时 \(seconds) 秒\(cached ? "，命中缓存" : "")）"
        )
        guard resourceRules else {
            // 只做导航拦截：不编译内容拦截器，页面打开速度完全不受规则条数影响。
            compiledLists = []
            compiledVersion = ruleVersion
            isCompiling = false
            degraded = false
            return
        }
        scheduleCompile(target: target)
    }

    // MARK: - 域名集合缓存

    private static var cacheFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AdRuleCache", isDirectory: true)
    }

    private static var cacheTextURL: URL { cacheFolder.appendingPathComponent("domains.plist") }
    private static var cacheKeyURL: URL { cacheFolder.appendingPathComponent("domains.key") }

    /// 输入指纹。Swift 自带的 hashValue 每次进程启动种子不同，不能拿来比对缓存，这里手写 FNV-1a。
    private static func fingerprint(_ inputs: Inputs, limit: Int) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in inputs.text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100_0000_01b3
        }
        return "\(hash)-\(inputs.text.utf8.count)-\(inputs.includeBuiltIn)-\(inputs.full)-\(inputs.resourceRules)-\(limit)"
    }

    private static func loadCachedDomains(key: String) -> Set<String>? {
        guard let stored = try? String(contentsOf: cacheKeyURL, encoding: .utf8), stored == key else { return nil }
        guard let data = try? Data(contentsOf: cacheTextURL),
              let list = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String],
              !list.isEmpty else { return nil }
        return Set(list)
    }

    private static func saveCachedDomains(_ domains: Set<String>, key: String) {
        let folder = cacheFolder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let data = try? PropertyListSerialization.data(
            fromPropertyList: domains.sorted(),
            format: .binary,
            options: 0
        ) else { return }
        // 先写数据再写指纹：中途被杀也不会让新指纹配上旧数据。
        try? data.write(to: cacheTextURL, options: .atomic)
        try? key.write(to: cacheKeyURL, atomically: true, encoding: .utf8)
    }

    /// 编译放到首帧之后：冷启动时内容进程正在拉起，规则编译会和它抢 CPU。
    private func scheduleCompile(target: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, target == self.ruleVersion else { return }
            self.compile()
        }
    }

    // MARK: - 匹配

    func isBlocked(host: String) -> Bool {
        guard !domains.isEmpty else { return false }
        let normalized = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard normalized.contains(".") else { return false }
        // 先把整串主机名到一级域名的所有后缀列出来，白名单优先判断。
        // 以前是一层一层「查白名单、不中就查广告库」，导致 chat.deepseek.com 这种子域
        // 在广告库里先命中，永远走不到 deepseek.com 的白名单。
        var suffixes: [String] = []
        var labels = normalized.split(separator: ".")
        while labels.count >= 2 {
            suffixes.append(labels.joined(separator: "."))
            labels.removeFirst()
        }
        if suffixes.contains(where: { adNeverBlock.contains($0) }) { return false }
        return suffixes.contains(where: { domains.contains($0) })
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
        // 白名单必须在这里也生效：导航层 isBlocked 有判断，但内容拦截器是按域名表
        // 直接编的，订阅里一条 ||github.com^ 就能把整站拦死。
        // 顺带把「哪些白名单站被订阅规则命中过」记下来：白名单是兜底，但命中说明
        // 订阅里有整域封杀，界面上要能看见，不然只能猜规则从哪来。
        let excluded = domains.intersection(adNeverBlock)
        if !excluded.isEmpty {
            AppDiagnostics.shared.log(
                "ADBLOCK",
                "订阅规则命中白名单，已排除：\(excluded.sorted().joined(separator: ","))",
                deduplicateFor: 0
            )
        }
        let list = domains.filter { !adNeverBlock.contains($0) }.sorted()
        guard !list.isEmpty else {
            compiledLists = []
            compiledVersion = target
            return
        }
        let chunks = stride(from: 0, to: list.count, by: Self.chunkSize).map {
            Array(list[$0..<min($0 + Self.chunkSize, list.count)])
        }
        isCompiling = true
        compiledGroups = 0
        totalGroups = chunks.count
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
                self.compiledGroups = index + 1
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
        compiledGroups = totalGroups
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
        let rules: [[String: Any]] = subset.compactMap { domain -> [String: Any]? in
            guard let filter = Self.urlFilter(forDomain: domain) else { return nil }
            return [
                "trigger": [
                    "url-filter": filter,
                    // 明确列资源类型等于把 document 排除在外：主文档被 block 的话，
                    // 整个页面直接打不开，WebKit 报 WebKitErrorDomain 104。
                    "resource-type": [
                        "image", "style-sheet", "script", "font",
                        "media", "raw", "svg-document", "popup", "ping"
                    ],
                    // 只拦第三方。站点自己的资源一律放行：广告名单里混进整站域名时，
                    // 至少页面还能正常显示，而不是白屏。
                    "load-type": ["third-party"]
                ],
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

    /// 域名 → 匹配它和它子域下资源的正则。
    ///
    /// 这里以前写的是 `url-filter: ".*"` + `if-domain: [domain]`，方向是反的：
    /// if-domain 表示「这条规则在哪些页面上生效」，不是「要拦哪个域名」。
    /// 结果变成「只要打开这个域名，页面里所有东西全拦」，连主文档一起拦掉了，
    /// 表现就是 WebKitErrorDomain 104 / URL 已被内容拦截器阻止。
    nonisolated static func urlFilter(forDomain domain: String) -> String? {
        guard isValidAdDomain(domain) else { return nil }
        let escaped = domain
            .replacingOccurrences(of: ".", with: "\\.")
            .replacingOccurrences(of: "-", with: "\\-")
        return "^https?://([^/]+\\.)?" + escaped + "([:/]|$)"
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
    nonisolated static func parseDomains(from text: String, includeBuiltIn: Bool, limit: Int) -> Set<String> {
        var domains = includeBuiltIn ? adBuiltinDomains : []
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

    nonisolated private static func normalizedDomain(_ raw: String) -> String? {
        var value = raw
        if let cut = value.firstIndex(where: { "^/|*~?#".contains($0) }) {
            value = String(value[..<cut])
        }
        value = value.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return value.isEmpty ? nil : value
    }

    nonisolated static func isValidAdDomain(_ domain: String) -> Bool {
        guard domain.utf8.count <= 253, domain.contains(".") else { return false }
        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        return labels.count >= 2 && labels.allSatisfy { label in
            label.utf8.count <= 63 &&
            label.range(of: #"^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$"#, options: .regularExpression) != nil
        }
    }

    // MARK: - 元素隐藏

    static func makeCosmeticScript(from text: String, limit: Int) -> String? {
        var entries: [[String: Any]] = []
        var exceptions: [[String: Any]] = []
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            // 例外：#@#。订阅里常用它把某个站的某块“豁免”掉，不解析就等于把订阅作者
            // 已经标好的豁免丢了，同站既有 ## 又有 #@# 时就会误伤。
            if let marker = line.range(of: "#@#") {
                let hosts = String(line[..<marker.lowerBound])
                    .split(separator: ",")
                    .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                let selector = String(line[marker.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !hosts.isEmpty, !selector.isEmpty, selector.count <= 1200 else { continue }
                exceptions.append(["hosts": hosts, "selector": selector])
                continue
            }
            guard let marker = line.range(of: "##") else { continue }
            let hosts = String(line[..<marker.lowerBound])
                .split(separator: ",")
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            let selector = String(line[marker.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !hosts.isEmpty, !selector.isEmpty, selector.count <= 1200 else { continue }
            entries.append(["hosts": hosts, "selector": selector])
            if entries.count >= limit { break }
        }
        guard !entries.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: ["rules": entries, "exceptions": exceptions]),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return """
        (() => {
          const payload = \(json);
          const host = location.hostname.toLowerCase();
          const matches = list => (list || []).filter(rule => rule.hosts.some(domain => host === domain || host.endsWith('.' + domain)));
          const blocked = new Set(matches(payload.exceptions).map(rule => rule.selector));
          const selectors = matches(payload.rules).map(rule => rule.selector).filter(selector => !blocked.has(selector));
          // 幂等更新：同一条脚本既用于文档开始注入，也用于保存规则后的页面内热更新。
          // 以前这里见到已有 style 就直接 return，热更新永远改不动已生效的旧规则。
          const existing = document.getElementById('__app_ad_cosmetic_rules');
          if (!selectors.length) {
            if (existing) existing.textContent = '';
            return;
          }
          // 站点自己的 !important 规则（组件库工具类、状态切换）常会用更高权重盖掉
          // display:none，只剩 visibility:hidden 生效，元素就变成一块占位空白。
          // 给每条选择器补一个 ID 权重并把样式表放到 head 末尾，确保我们的规则赢；
          // 再顺手把高度/内边距收成 0 兜底，避免出现留白。
          const boosted = selector => {
            if (selector.includes('::')) return selector;
            return ':is(' + selector + '):not(#__app_ad_cosmetic_boost)';
          };
          const declarations = '{display:none!important;visibility:hidden!important;height:0!important;min-height:0!important;max-height:0!important;padding-top:0!important;padding-bottom:0!important;margin-top:0!important;margin-bottom:0!important;border-top-width:0!important;border-bottom-width:0!important;overflow:hidden!important}';
          const css = selectors.map(selector => boosted(selector) + declarations).join('\\n');
          let style = existing;
          if (!style) {
            style = document.createElement('style');
            style.id = '__app_ad_cosmetic_rules';
          }
          style.textContent = css;
          const mount = () => {
            const target = document.head || document.documentElement;
            if (style.parentNode !== target || target.lastElementChild !== style) target.appendChild(style);
          };
          mount();
          if (!window.__appCosmeticMounted) {
            window.__appCosmeticMounted = true;
            // 页面自己的样式表通常比文档开始时的注入晚，DOM 就绪 / 加载完后再挪到末尾。
            document.addEventListener('DOMContentLoaded', () => {
              const node = document.getElementById('__app_ad_cosmetic_rules');
              if (node) (document.head || document.documentElement).appendChild(node);
            });
            window.addEventListener('load', () => {
              const node = document.getElementById('__app_ad_cosmetic_rules');
              if (node) (document.head || document.documentElement).appendChild(node);
            });
          }
        })();
        """
    }

}

// MARK: - 规则数据

/// 兜底白名单：这些主力站点即便被规则命中也不拦，避免解析口径问题再次误伤。
/// 放在类型外面是为了让后台解析线程也能直接读，不必回到主 actor。
private let adNeverBlock: Set<String> = [
    "baidu.com", "deepseek.com", "github.com", "apple.com", "icloud.com",
    "bilibili.com", "zhihu.com", "weibo.com", "qq.com", "weixin.qq.com",
    "taobao.com", "tmall.com", "jd.com", "alipay.com",
    "doubao.com", "douyin.com", "youtube.com", "bing.com",
    // 搜索引擎是入口，被规则拦掉等于浏览器废了；名单里混进来的整域规则也不让步。
    "duckduckgo.com", "google.com", "google.com.hk", "gstatic.com",
    "sogou.com", "so.com", "yandex.com", "startpage.com"
]

/// 内置的常见广告域名，即使用户一条订阅都没下载，也有基础拦截。
private let adBuiltinDomains: Set<String> = [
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
