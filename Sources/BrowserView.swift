import SwiftUI
import UIKit
import WebKit

@MainActor
final class AppDiagnostics: ObservableObject {
    static let shared = AppDiagnostics()

    @Published private(set) var recentText = ""
    private let fileURL: URL
    private let maxBytes = 2 * 1024 * 1024
    private let previewBytes = 20_000
    private var lastPreviewUpdate = Date.distantPast
    private var lastEventAt: [String: Date] = [:]
    private var suppressedCounts: [String: Int] = [:]
    private static let formatter: ISO8601DateFormatter = {
        let value = ISO8601DateFormatter()
        value.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return value
    }()

    private init() {
        let manager = FileManager.default
        // 日志放 Application Support：以前写在 Documents 里，会被「已下载」当成本地文件列出来。
        let support = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Diagnostics", isDirectory: true)
        try? manager.createDirectory(at: support, withIntermediateDirectories: true)
        let target = support.appendingPathComponent("app-diagnostics.log")
        let legacy = manager.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("app-diagnostics.log")
        if manager.fileExists(atPath: legacy.path) {
            if manager.fileExists(atPath: target.path) {
                try? manager.removeItem(at: legacy)
            } else {
                try? manager.moveItem(at: legacy, to: target)
            }
        }
        fileURL = target
        if !manager.fileExists(atPath: fileURL.path) {
            manager.createFile(atPath: fileURL.path, contents: nil)
        }
        refresh()
        log("APP", "诊断日志启动")
    }

    func log(_ category: String, _ message: String, deduplicateFor interval: TimeInterval = 1.0) {
        let key = category + "|" + message
        let now = Date()
        if let previous = lastEventAt[key], now.timeIntervalSince(previous) < interval {
            suppressedCounts[key, default: 0] += 1
            return
        }

        let suppressed = suppressedCounts.removeValue(forKey: key) ?? 0
        lastEventAt[key] = now
        if lastEventAt.count > 500 {
            lastEventAt = lastEventAt.filter { now.timeIntervalSince($0.value) < 30 }
        }

        let suffix = suppressed > 0 ? "（相同事件合并 \(suppressed) 次）" : ""
        append("[\(Self.formatter.string(from: now))] [\(category)] \(message)\(suffix)\n")
    }

    private func append(_ line: String) {
        guard let data = line.data(using: .utf8) else { return }
        do {
            let handle = try FileHandle(forWritingTo: fileURL)
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
            try handle.close()

            let size = ((try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            if size > maxBytes {
                var contents = (try? Data(contentsOf: fileURL)) ?? Data()
                let keepFrom = contents.count / 2
                if let newline = contents[keepFrom...].firstIndex(of: 10) {
                    contents = Data(contents[(newline + 1)...])
                } else {
                    contents = Data()
                }
                try contents.write(to: fileURL, options: .atomic)
            }
        } catch {
            NSLog("Diagnostics write failed: %@", error.localizedDescription)
        }

        if Date().timeIntervalSince(lastPreviewUpdate) > 0.5 || line.contains("[ERROR]") {
            refresh()
        }
    }

    func refresh() {
        guard let data = try? Data(contentsOf: fileURL),
              let value = String(data: data, encoding: .utf8) else { return }
        recentText = String(value.suffix(previewBytes))
        lastPreviewUpdate = Date()
    }

    func copyRecent(maxLines: Int = 200) -> String {
        let value = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? recentText
        return value.split(separator: "\n", omittingEmptySubsequences: false)
            .suffix(maxLines).joined(separator: "\n")
    }

    func exportURL() -> URL { fileURL }

    static func safeURL(_ url: URL?) -> String {
        guard var components = url.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) }) else {
            return url?.absoluteString ?? "<nil>"
        }
        if components.user != nil { components.user = "[redacted]" }
        if components.password != nil { components.password = "[redacted]" }
        let sensitive = ["token", "access_token", "auth", "authorization", "key", "api_key", "password", "sign", "signature"]
        components.queryItems = components.queryItems?.map { item in
            sensitive.contains(item.name.lowercased())
                ? URLQueryItem(name: item.name, value: "[redacted]")
                : item
        }
        return components.string ?? "<invalid-url>"
    }
}

@MainActor
final class BrowserController: ObservableObject {
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var isLoading = false
    @Published private(set) var estimatedProgress = 0.0
    @Published private(set) var showsNavigationProgress = false
    @Published private(set) var diagnostic = "等待输入网址"
    @Published private(set) var isShowingStartPage = true
    /// 新标签页的首次导航：第一帧就显示加载态，不先露起始页再突然换页。
    @Published private(set) var isColdStarting = false
    @Published private(set) var hasPresentedContent = false
    private var pendingColdURL: URL?
    @Published var webViewID = UUID()

    var webView: WKWebView?
    var retainedCoordinator: AnyObject?
    private var progressObservation: NSKeyValueObservation?
    private var requestedKey: String?
    /// 用户自己发起的那一次导航（地址栏输入、主页按钮、标签页打开）。
    /// 广告域名规则只拦页面脚本触发的跳转，不该拦用户明确要去的地方。
    private var userInitiatedKey: String?
    private var navigationStartedAt: Date?
    /// 最近一次用户发起/恢复的导航目标：临时导航失败后 WebView 里没有页面，
    /// reload() 会变成空操作，兜底得靠它重新 load。
    private(set) var lastRequestedURL: URL?
    /// 这一条导航链是否已经用掉自动重试额度。看门狗重连和普通网络错误重试共用一个额度：
    /// 谁先用掉，另一种就不能再重试，一条链自动重试总次数最多一次。
    private var automaticRetryUsedToken: UUID?
    /// 内容进程终止后是否已经自动重载过（同一个 URL 只重载一次）。
    private var processRecoveryKey: String?
    /// 规则更新触发的自动重载：冷启动时内容规则和资源规则先后就绪，
    /// 不节流会把刚打开的首屏连着刷两次。
    var lastRuleReloadKey: String?
    var lastRuleReloadAt = Date.distantPast
    /// 控制器出生时刻。冷启动那几秒里元素规则才装好，而首条导航往往已经响应完，
    /// 这时补一次整页重载就是白屏翻倍 + 闪烁，所以这段时间里不补刷，规则留给下次导航。
    let launchedAt = Date()
    /// 冷启动跳过的日志只打一条：内容规则和元素规则两条路径会各触发一次，重复记没有信息量。
    var loggedColdStartSkip = false
    struct BlockedNavigation: Identifiable {
        let id = UUID()
        let url: URL
        let host: String
    }

    /// 最近一次被广告规则拦掉、又可能是用户真想去的地方；界面上给一条能点「放行」的提示。
    @Published private(set) var blockedNavigation: BlockedNavigation?
    /// 用户在提示里放行过的域名（本次运行内有效）。
    private var allowedHosts: Set<String> = []

    /// 主文档 8 秒还没收到响应头就主动换连接重试。
    /// 真机日志里出现过「请求已发出」之后 30 秒一个字节没回来、同时别的站点 0.07 秒就通，
    /// 说明卡死的是一条坏连接，WebKit 自己不会换，等它报错要等到超时。
    private var stallWatchdog: DispatchWorkItem?
    /// 这次等待的截止时刻，只用来在日志里报告剩余预算（重定向时会打出来）。
    private var stallDeadline: Date?
    /// 本次导航的身份。用户每发起一次导航换一个，延迟任务只认自己的身份，
    /// 避免上一条导航的计时在切标签 / 新导航之后误伤当前这一条。
    private var navigationToken = UUID()
    /// 看门狗主动 stopLoading 断掉的导航。直接持有 WKNavigation 对象本身，
    /// 不存 ObjectIdentifier —— 对象释放后标识符会被复用，按它比对可能认错导航。
    /// 取消回调可能晚于 0.4 秒后的重新 load，所以这条记录不随新导航开始 / 完成而整体清空。
    private var watchdogAbortedNavigations: [(navigation: WKNavigation, token: UUID, at: Date)] = []
    /// 没有回调的记录靠存活时间和条数上限兜底，避免字典无限增长。
    private let watchdogAbortedLifetime: TimeInterval = 30
    private let watchdogAbortedLimit = 8
    /// 已经排队、还没执行的自动重试（看门狗 0.4 秒 / 网络错误 1.5 秒）。切走标签时要能撤掉，
    /// 否则页面在后台还会再发一次请求。ID 用来判断队里那个任务是不是还是当前这一个。
    private var pendingAutoRetry: DispatchWorkItem?
    private var pendingAutoRetryID: UUID?
    /// 我们自己发起的那条导航。didStartProvisionalNavigation 只认它：
    /// 页面脚本点出去的新导航没有可信的重试目标，给它计时会把用户正在开的新页掐掉换成旧地址。
    private var watchedNavigation: WKNavigation?
    @Published private(set) var failure: BrowserNavigationFailure?

    /// 某个主框架请求是不是用户自己发起的（而不是页面脚本跳转）。
    /// 一次性消费：匹配成功就立刻清掉标记，之后即使脚本跳到同一个 URL 也不会再被放行。
    func consumeUserInitiated(_ url: URL) -> Bool {
        guard let userInitiatedKey, userInitiatedKey == Self.navigationKey(url) else {
            return false
        }
        self.userInitiatedKey = nil
        return true
    }

    func observeProgress(of view: WKWebView) {
        progressObservation?.invalidate()
        progressObservation = view.observe(\.estimatedProgress, options: [.initial, .new]) { [weak self] observed, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.estimatedProgress = observed.estimatedProgress
                if observed.isLoading { self.showsNavigationProgress = true }
            }
        }
    }

    private func finishProgress() {
        estimatedProgress = 1
        showsNavigationProgress = true
        // 延迟收尾必须带上发起时的身份：0.35 秒里可能已经开了新导航，
        // 旧闭包不许把新导航的进度条提前归零。isLoading 与进度值一起做兜底。
        let token = navigationToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, self.navigationToken == token, !self.isLoading,
                  self.estimatedProgress >= 1 else { return }
            self.showsNavigationProgress = false
            self.estimatedProgress = 0
        }
    }

    /// 开一条新的导航链：换身份、撤旧计时、清掉上一轮的自动重试额度。
    private func beginNavigationAttempt() {
        navigationToken = UUID()
        automaticRetryUsedToken = nil
        // 不清理 watchdogAbortedNavigations：上一条导航的 -999 可能比新导航还晚到，
        // 删了就只能把它误记成用户取消。这里只换身份、清额度、撤计时。
        cancelStallWatchdog()
        // 用户已经发起了新导航：上一条链排队中的自动重试作废，别让它把新页面顶掉。
        cancelPendingAutoRetry()
        // 身份换了，未消费的程序导航标记与等待核对的快照一起作废。
        pendingProgrammaticNavigation = nil
        acceptedProgrammaticNavigation = nil
    }

    /// 阶段一：等待 decidePolicy 消费的一次性「程序发起导航」标记。
    /// 决策回调里拿不到 WKNavigation，只能用「身份 + 预期地址」做一次性匹配；
    /// 无论匹配与否都立即消费，避免残留到下一次网页导航上。
    private var pendingProgrammaticNavigation: (expectedKey: String, token: UUID, navigation: WKNavigation?)?

    /// 阶段二：决策阶段匹配成功后留下的导航对象快照，等 didStart 用对象恒等核对。
    /// 只有核对通过的那条导航才允许成为「当前可信导航」。
    private var acceptedProgrammaticNavigation: (navigation: WKNavigation, expectedKey: String, token: UUID)?

    /// 当前可信主文档导航对象。只由 didStart 的身份确认分支写入，
    /// 新的程序化导航发起时立即让位，旧导航的迟到回调再也拿不到这个身份。
    private var currentNavigationObject: WKNavigation?

    /// 可信主文档链：绑定具体导航对象，重定向地址按对象隔离，
    /// 旧导航迟到的重定向回调进不来。
    private struct MainDocumentChain {
        let navigation: WKNavigation
        let token: UUID
        /// 初始目标 + 每次 3xx 的目标，供错误归因与日志使用。
        var addressKeys: [String]
    }
    private var mainDocumentChain: MainDocumentChain?

    /// 新导航真正发起的瞬间让位：旧链立刻失去「当前归属资格」，不等 didStart。
    /// 只动归属字段，不碰 token、重试额度、看门狗——那些由 load() 自己按参数决定。
    private func retireCurrentNavigation(reason: String) {
        let hadChain = mainDocumentChain != nil || currentNavigationObject != nil
        mainDocumentChain = nil
        currentNavigationObject = nil
        acceptedProgrammaticNavigation = nil
        pendingProgrammaticNavigation = nil
        if hadChain {
            // 不在这里打 URL：调用点可能刚把 lastRequestedURL 换成新目标，打出来会误导。
            AppDiagnostics.shared.log("NAV", "旧主文档链让位（\(reason)）")
        }
    }

    /// 一次性消费阶段一标记：只要身份对得上就清掉，返回「地址是否也匹配」。
    /// 地址不匹配说明这条决策不是我们发起的那条导航，调用方按网页自主导航处理。
    func consumePendingProgrammaticNavigation(_ url: URL) -> Bool {
        guard let pending = pendingProgrammaticNavigation, pending.token == navigationToken else {
            return false
        }
        pendingProgrammaticNavigation = nil
        let matched = pending.expectedKey == Self.navigationKey(url)
        if matched {
            // 决策期拿不到 WKNavigation，先记下发起导航时保存的那个对象，等 didStart 核对。
            acceptedProgrammaticNavigation = pending.navigation.map {
                (navigation: $0, expectedKey: pending.expectedKey, token: pending.token)
            }
        }
        return matched
    }

    /// 网页自主导航已经开始，上一条导航排队的自动重试已经没有意义。
    /// 只撤排队任务，不换 token、不清额度、不动看门狗：新导航还没确认会真的加载。
    func cancelPendingAutoRetryForNewNavigation() {
        if cancelPendingAutoRetry() {
            AppDiagnostics.shared.log("NAV", "网页自主导航开始，取消上一条导航排队中的自动重试")
        }
    }

    /// 清理已经不可能再被消费的放行额度。
    /// 只有能证明「上一次 App 导航的放行额度已经作废」时才清：
    /// 没有待匹配的标记、没有等待核对的快照，而且额度和这次决策地址不一致。
    func discardStaleUserInitiatedAllowance(decisionURL: URL) {
        guard pendingProgrammaticNavigation == nil,
              acceptedProgrammaticNavigation == nil,
              let key = userInitiatedKey,
              key != Self.navigationKey(decisionURL) else { return }
        userInitiatedKey = nil
        AppDiagnostics.shared.log("NAV", "清理过期的用户主动放行额度")
    }

    /// 当前导航链登记的那条请求。
    /// 只存请求本身不够：网页自己点链接、提交表单、刷新、前进后退都不经过 load()，
    /// 记录可能还是上一条导航留下的，所以连同导航身份一起存，重试前必须能对上号才敢用。
    private struct NavigationRequestRecord {
        let request: URLRequest
        let token: UUID
    }
    private var navigationRequestRecord: NavigationRequestRecord?

    /// 幂等且不带请求体：只有这种请求重发一次是安全的。
    static func isSafeToReplay(_ request: URLRequest) -> Bool {
        let method = (request.httpMethod ?? "GET").uppercased()
        guard method == "GET" || method == "HEAD" else { return false }
        return request.httpBody == nil && request.httpBodyStream == nil
    }

    /// 导航回调确认「这条主框架请求交给 WebKit 自己加载」之后登记。
    /// 同时把导航目标同步成它：这类导航不经过 load()，不同步的话看门狗和失败重试
    /// 会拿上一条导航的地址当目标，等于把用户送回上一个页面。
    /// 只登记会真正发出的请求；被广告规则拦下、协议不支持、转新窗口的都在调用点之前返回，不会走到这里。
    /// - Parameter isProgrammatic: 这条决策是否被判定为 App 自己发起的那条导航。
    ///   网页自主导航没有经过 load()，身份、额度、旧计时都还挂在上一条导航上，这里补开一条新链。
    func noteAllowedMainFrameNavigation(_ request: URLRequest, isProgrammatic: Bool) {
        // 只认真正的网页导航：about:blank / data: 这类不值得当重试目标，也别顶掉上一页的地址
        // （返回起始页就是靠 loadHTMLString 往 WebView 里塞一张 about:blank）。
        guard let url = request.url,
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        if !isProgrammatic {
            // 网页自己发起的新导航：换身份，旧排队重试靠 token 失配自然作废。
            beginNavigationAttempt()
            // 这类导航在 didStart 里过不了身份核对，不会由那边写计时，
            // 所以开始时间在这里落下来，保证「正在加载」的耗时基准不为空。
            // 但它仍然不是可信导航：不建链、不设 currentNavigationObject。
            navigationStartedAt = Date()
            // 上一条可信链立即让位：它那条导航迟到的 didFail / didFinish
            // 不能再被当成「当前页面」的结果覆盖这次导航。
            retireCurrentNavigation(reason: "网页自主导航")
        }
        requestedKey = Self.navigationKey(url)
        lastRequestedURL = url
        navigationRequestRecord = NavigationRequestRecord(request: request, token: navigationToken)
        AppDiagnostics.shared.log(
            "NAV",
            "登记主框架导航 method=\(request.httpMethod ?? "GET") 程序发起=\(isProgrammatic) url=\(AppDiagnostics.safeURL(url))"
        )
    }

    /// - Parameter reusingToken: 看门狗自动重试时传回原来的导航身份，让重试额度不因重新 load 而重置。
    /// - Parameter force: 允许在「同一地址仍在加载」时照样发起导航。
    ///   只给桌面模式切换用：那时地址没变但必须按新的 UA / 内容模式重发一次主文档，
    ///   否则页面上正在跑的那条（可能已经卡住）会让切换永远不生效。
    ///   不额外调用 stopLoading：由 WKWebView 在新导航发起时自行取消旧导航。
    func load(_ url: URL, reusingToken token: UUID? = nil, force: Bool = false) {
        load(URLRequest(url: url, cachePolicy: .useProtocolCachePolicy, timeoutInterval: 20),
             reusingToken: token,
             force: force)
    }

    /// 带完整请求语义的导航入口：方法、body、请求头、cachePolicy / timeoutInterval 都按原请求发。
    /// m. 前缀改写在改完 host 之后走这里，不会退化成一条新的 GET。
    func load(_ request: URLRequest, reusingToken token: UUID? = nil, force: Bool = false) {
        guard let url = request.url else {
            AppDiagnostics.shared.log("NAV", "请求没有地址，忽略导航请求")
            return
        }
        guard let webView else {
            AppDiagnostics.shared.log("NAV", "WebView 尚未就绪，忽略导航请求")
            return
        }

        let key = Self.navigationKey(url)
        if !force, isLoading, requestedKey == key {
            AppDiagnostics.shared.log("NAV", "忽略重复导航 url=\(AppDiagnostics.safeURL(url))")
            return
        }

        requestedKey = key
        userInitiatedKey = key
        lastRequestedURL = url
        failure = nil
        isShowingStartPage = false
        navigationStartedAt = Date()
        if let token {
            // 看门狗的重试：沿用同一条导航链，重试额度不重置，避免无限重试。
            cancelStallWatchdog()
            navigationToken = token
        } else {
            beginNavigationAttempt()
        }
        // 登记放在这里而不是函数开头：身份 token 刚定下来，记录才和这次导航链对得上。
        navigationRequestRecord = NavigationRequestRecord(request: request, token: navigationToken)
        estimatedProgress = 0.03
        showsNavigationProgress = true
        diagnostic = "阶段：正在加载\n地址：\(url.absoluteString)"
        AppDiagnostics.shared.log("NAV", "用户发起导航 url=\(AppDiagnostics.safeURL(url))")
        // 导航真正发起：上一条可信链立即让位，不等它的 didStart。
        retireCurrentNavigation(reason: "新的程序化导航")
        // 计时不在这里起：改由 didStartProvisionalNavigation 武装，
        // WebView / 内容进程的启动耗时不再吃网络预算。
        let navigation = webView.load(request)
        watchedNavigation = navigation
        // 阶段一标记：WebKit 返回的对象一起存下来，didStart 阶段用它做对象恒等核对。
        pendingProgrammaticNavigation = (expectedKey: key, token: navigationToken, navigation: navigation)
        update(webView)
    }

    /// 后退 / 前进的看门狗：
    /// 历史目标地址只能从 backForwardList 取，取不到就明确不武装（绝不拿 lastRequestedURL 冒充），
    /// 否则重试会把用户送去一个不是他想去的页面。
    func goBack() {
        guard let webView, webView.canGoBack else { return }
        let target = webView.backForwardList.backItem?.url
        requestedKey = target.map(Self.navigationKey)
        if let target { lastRequestedURL = target }
        beginNavigationAttempt()
        retireCurrentNavigation(reason: "后退")
        AppDiagnostics.shared.log("NAV", "用户后退 url=\(AppDiagnostics.safeURL(target))")
        let navigation = webView.goBack()
        if let target {
            watchedNavigation = navigation
            pendingProgrammaticNavigation = (expectedKey: Self.navigationKey(target), token: navigationToken, navigation: navigation)
        } else {
            // 取不到目标：导航照常执行，但这次不给看门狗、不登记标记（不猜 URL），
            // 因此它在决策阶段会被当作网页自主导航处理，可信链也不会建立。
            watchedNavigation = nil
            AppDiagnostics.shared.log("NAV", "后退目标地址不可用，本次不武装看门狗、不登记程序导航标记")
        }
    }

    func goForward() {
        guard let webView, webView.canGoForward else { return }
        let target = webView.backForwardList.forwardItem?.url
        requestedKey = target.map(Self.navigationKey)
        if let target { lastRequestedURL = target }
        beginNavigationAttempt()
        retireCurrentNavigation(reason: "前进")
        AppDiagnostics.shared.log("NAV", "用户前进 url=\(AppDiagnostics.safeURL(target))")
        let navigation = webView.goForward()
        if let target {
            watchedNavigation = navigation
            pendingProgrammaticNavigation = (expectedKey: Self.navigationKey(target), token: navigationToken, navigation: navigation)
        } else {
            watchedNavigation = nil
            AppDiagnostics.shared.log("NAV", "前进目标地址不可用，本次不武装看门狗、不登记程序导航标记")
        }
    }

    // MARK: - 元素点选（手动隐藏广告元素）

    /// 在当前页面进入点选模式：网页里高亮跟手方块，点一下选中，父/子可逐级调整。
    func startAdElementPicker() {
        webView?.evaluateJavaScript(Self.adPickerStartScript, completionHandler: nil)
    }

    /// 往点选脚本发指令：parent / child / save / stop。
    func sendAdPickerCommand(_ command: String) {
        guard ["parent", "child", "preview", "save", "saved", "stop"].contains(command) else { return }
        let js = "window.__adPicker && window.__adPicker.\(command)()"
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    /// 点选脚本：不依赖内容规则，直接挂在当前文档上。
    private static let adPickerStartScript = """
    (() => {
      if (window.__adPicker) return;
      const layer = document.createElement('div');
      layer.id = '__ad_picker_layer';
      layer.style.cssText = 'position:fixed;inset:0;z-index:2147483646;pointer-events:none;';
      // 高亮框和 iframe 挡板分开存：清空高亮时不能把挡板一起清掉。
      const shieldLayer = document.createElement('div');
      shieldLayer.style.cssText = 'position:fixed;inset:0;pointer-events:none;';
      const frameLayer = document.createElement('div');
      frameLayer.style.cssText = 'position:fixed;inset:0;pointer-events:none;';
      layer.appendChild(shieldLayer);
      layer.appendChild(frameLayer);
      document.documentElement.appendChild(layer);
      let current = null;
      let matches = [];
      const send = (action, selector, count) => {
        try {
          window.webkit.messageHandlers.adPicker.postMessage({
            action: action,
            selector: selector || '',
            count: count || 0
          });
        } catch (e) {}
      };
      // 框架自动生成的 id / class 前缀，按不稳定处理。
      const looksGenerated = (value) => {
        const text = String(value || '');
        if (!text || text.length > 60) return true;
        if (/\\d{5,}/.test(text)) return true;
        if (/^[0-9a-f]{8,}$/i.test(text)) return true;
        if (/^(?:react|ember|radix|mui|css|sc|jsx|headlessui)-/i.test(text)) return true;
        if (/^:r[0-9a-z]+:/.test(text)) return true;
        if (/^(?:el|ant|van|ivu|n)-(?:id-)?\\d+/i.test(text)) return true;
        if (/^[A-Za-z0-9_-]{20,}$/.test(text) && /\\d/.test(text) && /[A-Za-z]/.test(text)) return true;
        return false;
      };
      const matchCount = (selector) => {
        try { return document.querySelectorAll(selector).length; } catch (e) { return 0; }
      };
      const STABLE_ATTRIBUTES = ['data-testid', 'data-test', 'data-id', 'data-key', 'aria-label', 'name', 'role'];
      const attributeSelectors = (el) => {
        const tag = el.tagName.toLowerCase();
        const found = [];
        const list = [];
        STABLE_ATTRIBUTES.forEach(attribute => {
          const value = el.getAttribute(attribute);
          if (!value || looksGenerated(value)) return;
          found.push([attribute, value]);
          list.push(tag + '[' + attribute + '=' + JSON.stringify(String(value)) + ']');
        });
        if (found.length >= 2) {
          const first = found[0];
          const second = found[1];
          list.push(tag + '[' + first[0] + '=' + JSON.stringify(String(first[1])) + ']'
            + '[' + second[0] + '=' + JSON.stringify(String(second[1])) + ']');
        }
        return { list: list, hasStable: found.length > 0 };
      };
      // 优先级：id → 语义属性（单/组合）→ 属性 + 一层父级限定 → class + 层级结构。
      // 每一档都必须实际 querySelectorAll 命中 1 个才算通过，不通过就继续往下试。
      const unique = (el) => {
        if (!el || !el.tagName) return '';
        if (el === document.documentElement) return 'html';
        if (el.id && !looksGenerated(el.id)) {
          const byId = '#' + CSS.escape(el.id);
          if (matchCount(byId) === 1) return byId;
        }
        const attributes = attributeSelectors(el);
        for (const candidate of attributes.list) {
          if (matchCount(candidate) === 1) return candidate;
        }
        const parent = el.parentElement;
        if (attributes.hasStable && parent && parent !== document.body && parent !== document.documentElement) {
          const scopes = parent.id && !looksGenerated(parent.id)
            ? ['#' + CSS.escape(parent.id)]
            : attributeSelectors(parent).list;
          for (const candidate of attributes.list) {
            for (const scope of scopes) {
              const scoped = scope + ' > ' + candidate;
              if (matchCount(scoped) === 1) return scoped;
            }
          }
        }
        const buildPath = (allowGenerated, maxDepth) => {
          const parts = [];
          let node = el;
          let depth = 0;
          while (node && node.nodeType === 1 && depth < maxDepth) {
            let part = node.tagName.toLowerCase();
            const cls = Array.from(node.classList || [])
              .slice(0, 2)
              .filter(c => c.length > 0 && c.length < 30 && (allowGenerated || !looksGenerated(c)));
            if (cls.length) part += '.' + cls.map(c => CSS.escape(c)).join('.');
            const parentNode = node.parentElement;
            if (parentNode) {
              const sameTag = Array.from(parentNode.children).filter(c => c.tagName === node.tagName);
              if (sameTag.length > 1) part += ':nth-of-type(' + (sameTag.indexOf(node) + 1) + ')';
            }
            parts.unshift(part);
            const candidate = parts.join(' > ');
            if (matchCount(candidate) === 1) return candidate;
            node = parentNode;
            depth += 1;
          }
          return parts.join(' > ');
        };
        // 先用干净的类名凑唯一路径；凑不出来再放宽，把框架哈希类名也算进去（多爬两层），
        // 再不行才退回可能命中多个的结构路径（命中数照样如实上报）。
        const clean = buildPath(false, 6);
        if (matchCount(clean) === 1) return clean;
        const relaxed = buildPath(true, 8);
        if (matchCount(relaxed) === 1) return relaxed;
        return matchCount(clean) > 0 ? clean : relaxed;
      };
      let previewNode = null;
      const clearPreview = () => {
        if (previewNode && previewNode.parentNode) previewNode.parentNode.removeChild(previewNode);
        if (previewNode) send('previewing', '', 0);
        previewNode = null;
      };
      const clearFrames = () => {
        while (frameLayer.firstChild) frameLayer.removeChild(frameLayer.firstChild);
        matches = [];
      };
      // 把选择器命中的元素全部画出来：第一个（当前点中的）蓝色实线，其余红色虚线。
      // 这样没保存就能看见「会命中几个」，不用等预览。
      const paint = () => {
        matches.forEach((node, position) => {
          const frame = frameLayer.children[position];
          if (!frame) return;
          const rect = node.getBoundingClientRect();
          const visible = rect.width > 0 || rect.height > 0;
          frame.style.display = visible ? 'block' : 'none';
          if (!visible) return;
          frame.style.top = rect.top + 'px';
          frame.style.left = rect.left + 'px';
          frame.style.width = rect.width + 'px';
          frame.style.height = rect.height + 'px';
        });
        refreshShields();
      };
      const draw = (el) => {
        if (!el || el === document.documentElement) return;
        clearPreview();
        current = el;
        const selector = unique(el);
        let nodes = [];
        try { nodes = Array.from(document.querySelectorAll(selector)); } catch (e) {}
        if (!nodes.length) nodes = [el];
        // 选择器命中多个元素时，把当前点中的那个排最前，蓝框永远落在手指点的元素上。
        if (nodes[0] !== el) {
          const index = nodes.indexOf(el);
          if (index > 0) nodes = [el].concat(nodes.slice(0, index), nodes.slice(index + 1));
        }
        clearFrames();
        // 命中太多时只画前 20 个框，数量仍然按真实命中数报。
        matches = nodes.slice(0, 20);
        matches.forEach((node, position) => {
          const frame = document.createElement('div');
          frame.style.cssText = 'position:fixed;pointer-events:none;border-radius:3px;' +
            (position === 0
              ? 'border:2px solid #0a84ff;background:rgba(10,132,255,0.16);'
              : 'border:1.5px dashed #ff3b30;background:rgba(255,59,48,0.10);');
          frameLayer.appendChild(frame);
        });
        paint();
        send('preview', selector, nodes.length);
      };
      // 点弹窗里的字，通常想隐藏的是整个弹窗：遮罩往往是它的祖先或并列兄弟，
      // 只隐藏弹窗本体的话遮罩还在，整页会一直发暗。
      const coverRatio = (node) => {
        const cs = getComputedStyle(node);
        if (cs.position !== 'fixed' && cs.position !== 'absolute') return 0;
        if (cs.display === 'none' || cs.visibility === 'hidden' || cs.opacity === '0') return 0;
        const vw = window.innerWidth || 1;
        const vh = window.innerHeight || 1;
        const rect = node.getBoundingClientRect();
        const width = Math.max(0, Math.min(rect.right, vw) - Math.max(rect.left, 0));
        const height = Math.max(0, Math.min(rect.bottom, vh) - Math.max(rect.top, 0));
        return (width * height) / (vw * vh);
      };
      // 选中图片/文字链这类小元素时，向上找「基本就是同一块」的容器一起隐藏：
      // 只隐藏里面那张图，外层卡片还占着原来的高度，页面上就是一块空白。
      const climbWrapper = (start) => {
        let node = start;
        for (let i = 0; i < 5; i++) {
          const parent = node.parentElement;
          if (!parent || parent === document.body || parent === document.documentElement) break;
          if (parent.querySelector('video')) break;
          const parentStyle = getComputedStyle(parent);
          if (parentStyle.position === 'fixed' || parentStyle.position === 'sticky') break;
          const a = node.getBoundingClientRect();
          const b = parent.getBoundingClientRect();
          if (a.width <= 0 || a.height <= 0) break;
          const sameBox = Math.abs(b.left - a.left) <= 6 && Math.abs(b.top - a.top) <= 6 &&
            Math.abs(b.right - a.right) <= 6 && Math.abs(b.bottom - a.bottom) <= 6;
          const padded = b.width >= a.width && b.height >= a.height &&
            b.width - a.width <= 80 && b.height - a.height <= 80 &&
            b.width * b.height <= a.width * a.height * 1.8 + 6400;
          const parentInline = parentStyle.display === 'inline' || parentStyle.display === 'contents';
          if (!(sameBox || padded || parentInline)) break;
          node = parent;
        }
        return node;
      };
      const effectiveTarget = (el) => {
        if (!el || el === document.body || el === document.documentElement) return el;
        // 含 video 的容器不合并：那多半是播放器本身。
        let node = el;
        for (let i = 0; i < 8 && node; i++) {
          if (coverRatio(node) >= 0.85) return node.querySelector('video') ? el : node;
          node = node.parentElement;
        }
        const scope = el.parentElement;
        if (scope && scope !== document.body && scope !== document.documentElement) {
          for (const sibling of scope.children) {
            if (sibling === el || sibling.tagName === 'VIDEO') continue;
            if (coverRatio(sibling) >= 0.85) return scope;
          }
        }
        return climbWrapper(el);
      };
      let lastPickAt = 0;
      const pickAt = (x, y, forced, event) => {
        if (event) { event.preventDefault(); event.stopPropagation(); }
        lastPickAt = Date.now();
        // 影子 DOM 里落到宿主元素上：隐藏宿主整块消失，样式表也够得着；选里面反而隐藏不了。
        const el = forced || document.elementFromPoint(x, y);
        if (!el || el === layer || el === shieldLayer || el === frameLayer || el.id === '__ad_picker_layer') return;
        draw(effectiveTarget(el));
      };
      // iframe 里的点击不会冒泡到父文档，用透明挡板只盖住 iframe 区域：
      // 点一下挡板就把整个 iframe 选中隐藏；touch-action: pan-y 保留纵向滚动。
      const iframeShields = new Map();
      const refreshShields = () => {
        const frames = Array.from(document.querySelectorAll('iframe'));
        const alive = new Set(frames);
        for (const [frame, shield] of iframeShields) {
          if (!alive.has(frame)) {
            if (shield.parentNode) shield.parentNode.removeChild(shield);
            iframeShields.delete(frame);
          }
        }
        frames.forEach(frame => {
          const rect = frame.getBoundingClientRect();
          const visible = rect.width >= 8 && rect.height >= 8 && rect.bottom > 0 && rect.right > 0 &&
            rect.top < window.innerHeight && rect.left < window.innerWidth;
          let shield = iframeShields.get(frame);
          if (!visible) { if (shield) shield.style.display = 'none'; return; }
          if (!shield) {
            shield = document.createElement('div');
            shield.style.cssText = 'position:fixed;pointer-events:auto;touch-action:pan-y;background:transparent;border-radius:2px;';
            shield.addEventListener('pointerdown', (event) => {
              shield.__press = { x: event.clientX, y: event.clientY, id: event.pointerId };
            });
            shield.addEventListener('pointerup', (event) => {
              const start = shield.__press;
              shield.__press = null;
              if (!start || event.pointerId !== start.id) return;
              // 手指点按时很容易有十几像素的抖动，阈值太紧会把正常点击当成滚动丢掉。
              if (Math.abs(event.clientX - start.x) > 24 || Math.abs(event.clientY - start.y) > 24) return;
              pickAt(event.clientX, event.clientY, frame, event);
            });
            shield.addEventListener('click', (event) => { event.preventDefault(); event.stopPropagation(); });
            shieldLayer.appendChild(shield);
            iframeShields.set(frame, shield);
          }
          shield.style.display = 'block';
          shield.style.left = rect.left + 'px';
          shield.style.top = rect.top + 'px';
          shield.style.width = rect.width + 'px';
          shield.style.height = rect.height + 'px';
        });
      };
      // 不用 click：站点自己在 touchstart / touchend 里 preventDefault 会吞掉 click，
      // 轮播、播放器控件这类元素就怎么点都选不中。按指针按下→抬起的位置判定，位移大的是滚动。
      let press = null;
      const onPointerDown = (event) => {
        if (event.isPrimary === false) return;
        if (event.pointerType === 'mouse' && event.button !== 0) return;
        if (event.target && shieldLayer.contains(event.target)) return;
        press = { x: event.clientX, y: event.clientY, id: event.pointerId };
      };
      const onPointerUp = (event) => {
        if (event.target && shieldLayer.contains(event.target)) { press = null; return; }
        const start = press;
        press = null;
        if (!start || event.pointerId !== start.id) return;
        if (Math.abs(event.clientX - start.x) > 24 || Math.abs(event.clientY - start.y) > 24) return;
        pickAt(event.clientX, event.clientY, null, event);
      };
      // click 兜底：有的页面/旧 WebKit 上 pointerup 会被 cancel 或根本不触发，
      // 第一版就是靠 click 选中的。pointerup 已经选过的话用时间戳去重，不重复画。
      const swallowClick = (event) => {
        event.preventDefault();
        event.stopPropagation();
        if (event.target && shieldLayer.contains(event.target)) return;
        if (Date.now() - lastPickAt < 400) return;
        pickAt(event.clientX, event.clientY, null, null);
      };
      const follow = () => { if (matches.length) paint(); };
      window.addEventListener('pointerdown', onPointerDown, true);
      window.addEventListener('pointerup', onPointerUp, true);
      window.addEventListener('click', swallowClick, true);
      window.addEventListener('scroll', follow, true);
      window.addEventListener('resize', follow);
      window.__adPicker = {
        parent() { if (current) draw(current.parentElement); },
        child() { if (current) draw(current.firstElementChild); },
        preview() {
          if (previewNode) { clearPreview(); return; }
          if (!current) return;
          const selector = unique(current);
          const style = document.createElement('style');
          style.id = '__ad_picker_preview';
          style.textContent = selector + '{display:none!important;visibility:hidden!important}';
          (document.head || document.documentElement).appendChild(style);
          previewNode = style;
          let count = 0;
          try { count = document.querySelectorAll(selector).length; } catch (e) {}
          send('previewing', selector, count);
        },
        save() {
          const selector = current ? unique(current) : '';
          let count = 0;
          try { count = selector ? document.querySelectorAll(selector).length : 0; } catch (e) {}
          send('save', selector, count);
        },
        // 保存后不退出点选：清掉当前选中的高亮，接着点下一个广告。
        saved() {
          clearPreview();
          clearFrames();
          current = null;
          send('reset', '', 0);
        },
        stop() {
          clearPreview();
          window.removeEventListener('pointerdown', onPointerDown, true);
          window.removeEventListener('pointerup', onPointerUp, true);
          window.removeEventListener('click', swallowClick, true);
          window.removeEventListener('scroll', follow, true);
          window.removeEventListener('resize', follow);
          if (layer.parentNode) layer.parentNode.removeChild(layer);
          delete window.__adPicker;
          document.documentElement.style.cursor = '';
        }
      };
      document.documentElement.style.cursor = 'crosshair';
      draw(document.body);
      send('ready', '');
    })();
    """

    func reload() {
        guard let webView else { return }
        if let current = webView.url {
            requestedKey = Self.navigationKey(current)
            lastRequestedURL = current
            navigationStartedAt = Date()
            failure = nil
            // 刷新同样由 didStartProvisionalNavigation 起算，不单独补一套计时。
            beginNavigationAttempt()
            retireCurrentNavigation(reason: "刷新")
            AppDiagnostics.shared.log("NAV", "用户刷新 url=\(AppDiagnostics.safeURL(current))")
            let navigation = webView.reload()
            watchedNavigation = navigation
            pendingProgrammaticNavigation = (expectedKey: Self.navigationKey(current), token: navigationToken, navigation: navigation)
        } else if let target = lastRequestedURL {
            // 临时导航失败（超时 / 连接不上）时 WebView 里从来没有 commit 过页面，
            // 这时 reload() 是空操作，必须重新发起一次 load 才有反应。
            AppDiagnostics.shared.log("NAV", "刷新兜底为重新加载 url=\(AppDiagnostics.safeURL(target))")
            requestedKey = nil
            load(target)
        }
        update(webView)
    }

    /// 用户点错误卡片上的「重试」。
    func retryLastFailure() {
        guard let target = lastRequestedURL else { return }
        AppDiagnostics.shared.log("NAV", "用户重试 url=\(AppDiagnostics.safeURL(target))")
        requestedKey = nil
        failure = nil
        // 手动重试也允许再自动重试一次：load() 会开新的一条导航链，额度随之清空。
        load(target)
    }

    /// 网页内容进程被系统回收：按最近一次目标自动重载一次，同一个 URL 只重载一次，避免死循环。
    /// 两个地址来源都为空时不再静默返回：只有 isShowingStartPage 明确为真才按起始页复位，
    /// 其余一律给出「恢复失败」，不留一张没有提示的白屏。
    func handleContentProcessTermination(view: WKWebView, tabURL: String? = nil) {
        cancelStallWatchdog()
        let target = view.url ?? lastRequestedURL
        let tabAddress = (tabURL ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        AppDiagnostics.shared.log(
            "WEBKIT",
            "内容进程终止 isShowingStartPage=\(isShowingStartPage) tab.url=\(tabAddress.isEmpty ? "<空>" : AppDiagnostics.safeURL(URL(string: tabAddress))) lastRequested=\(AppDiagnostics.safeURL(lastRequestedURL)) isLoading=\(isLoading) view.url=\(AppDiagnostics.safeURL(view.url))"
        )
        guard let target else {
            // 没有可恢复的地址：按失败收尾，状态一次清干净。
            resetAfterContentProcessLoss()
            if isShowingStartPage {
                diagnostic = "阶段：起始页（内容进程已回收）"
                AppDiagnostics.shared.log("WEBKIT", "内容进程终止时停在起始页，复位加载状态，不弹错误卡片")
            } else {
                diagnostic = "阶段：网页内容进程终止\n无法确定当前页面，未能自动恢复"
                failure = BrowserNavigationFailure(
                    stage: "网页内容进程终止，且没有可恢复的地址",
                    elapsed: "未知",
                    code: -1,
                    domain: "WebKit",
                    url: tabAddress.isEmpty ? nil : tabAddress
                )
                AppDiagnostics.shared.log("WEBKIT", "内容进程终止且无法确认是起始页（tab.url=\(tabAddress.isEmpty ? "<空>" : AppDiagnostics.safeURL(URL(string: tabAddress)))，lastRequested=<nil>），已标记恢复失败")
            }
            return
        }
        let key = Self.navigationKey(target)
        if processRecoveryKey == key {
            AppDiagnostics.shared.log("WEBKIT", "内容进程再次终止，放弃自动重载 url=\(AppDiagnostics.safeURL(target))")
            failure = BrowserNavigationFailure(stage: "网页内容进程终止", elapsed: "未知", code: -1, domain: "WebKit", url: target.absoluteString)
            resetAfterContentProcessLoss()
            return
        }
        processRecoveryKey = key
        AppDiagnostics.shared.log("WEBKIT", "内容进程终止，0.3 秒后自动重载 url=\(AppDiagnostics.safeURL(target))")
        // 恢复前先把超时基准与冷启动态归零，避免旧耗时被算进新一次加载。
        navigationStartedAt = nil
        isColdStarting = false
        let token = navigationToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            // 这 0.3 秒里用户已经发了新导航：别把人家刚点的页面顶掉。
            guard let self, self.navigationToken == token else { return }
            self.requestedKey = nil
            self.load(target)
        }
    }

    /// 内容进程没了之后的状态收尾：加载态、进度、冷启动、耗时基准、看门狗一起归零。
    /// update() 会按 view.isLoading 重新取值，所以先 update 再强制落定。
    private func resetAfterContentProcessLoss() {
        if let webView { update(webView) }
        isLoading = false
        estimatedProgress = 0
        showsNavigationProgress = false
        isColdStarting = false
        navigationStartedAt = nil
        cancelStallWatchdog()
        automaticRetryUsedToken = nil
        // 内容进程已经没了，旧导航对象不可能再正常收尾：让位，别让它的迟到回回调占着身份。
        retireCurrentNavigation(reason: "内容进程终止")
    }

    func stopLoading() {
        guard let webView, webView.isLoading else { return }
        AppDiagnostics.shared.log("NAV", "用户停止加载")
        // 用户主动停止：旧计时和旧重试额度一起作废，别在用户不要了之后再去重连。
        beginNavigationAttempt()
        retireCurrentNavigation(reason: "用户停止加载")
        // 这条导航链被用户放弃了：请求记录一并作废，免得之后被当成当前导航重发。
        navigationRequestRecord = nil
        webView.stopLoading()
        isLoading = false
        finishProgress()
        update(webView)
    }

    private var pendingStartPage = false

    /// 新标签页从建出来的那一刻就进入"正在打开"状态：地址栏已经有目标，
    /// 页面区域显示加载占位，等内容开始呈现再平滑淡入。
    func beginColdNavigation(to url: URL) {
        pendingColdURL = url
        isShowingStartPage = false
        isColdStarting = true
        hasPresentedContent = false
        estimatedProgress = 0.03
        showsNavigationProgress = true
        diagnostic = "阶段：正在打开新标签页\n地址：\(url.absoluteString)"
        AppDiagnostics.shared.log("NAV", "新标签页冷启动 url=\(AppDiagnostics.safeURL(url))")
        // 复用的 WebView 已经存在时不必排队，直接起导航，避免占位层卡住。
        if webView != nil {
            pendingColdURL = nil
            load(url)
        }
    }

    /// 新 WebView 建好后取一次待加载地址，保证冷启动只发一次导航。
    func takePendingNavigation() -> URL? {
        defer { pendingColdURL = nil }
        return pendingColdURL
    }

    /// 页面开始呈现（didCommit）：关掉占位层，网页淡入。
    /// 切走标签时把这一页的媒体暂停：WebView 被移出视图层级后音频仍会继续放，
    /// 切到别的标签还能听见声音。
    func suspendMediaPlayback() {
        guard let webView else { return }
        webView.evaluateJavaScript(Self.suspendMediaScript, completionHandler: nil)
    }

    /// 切回标签时修一次画面：WKWebView 移出窗口后内联视频的图层会丢，重新挂上常常是黑的。
    /// 这里让 video 重新出一帧，并把刚才暂停的接着播。
    func resumeMediaSurface() {
        guard let webView else { return }
        webView.evaluateJavaScript(Self.resumeMediaScript, completionHandler: nil)
    }

    private static let suspendMediaScript = """
    (() => {
      document.querySelectorAll("video,audio").forEach(m => {
        try { if (!m.paused) { m.__appWasPlaying = true; m.pause(); } } catch (e) {}
      });
    })();
    """

    private static let resumeMediaScript = """
    (() => {
      document.querySelectorAll("video").forEach(v => {
        try {
          if (v.readyState > 0) {
            const t = v.currentTime;
            v.currentTime = t;
            v.style.transform = "translateZ(0)";
          }
          if (v.__appWasPlaying) {
            v.__appWasPlaying = false;
            const p = v.play();
            if (p && p.catch) p.catch(() => {});
          }
        } catch (e) {}
      });
    })();
    """

    func isHostAllowed(_ host: String) -> Bool {
        allowedHosts.contains(host.lowercased())
    }

    func noteBlockedNavigation(_ url: URL) {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return }
        let item = BlockedNavigation(url: url, host: host)
        blockedNavigation = item
        // 8 秒没人理就自己消失，别一直压着页面。
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, self.blockedNavigation?.id == item.id else { return }
            self.blockedNavigation = nil
        }
    }

    func allowBlockedNavigation() {
        guard let pending = blockedNavigation else { return }
        allowedHosts.insert(pending.host)
        blockedNavigation = nil
        AppDiagnostics.shared.log("ADBLOCK", "用户手动放行域名 host=\(pending.host)")
        load(pending.url)
    }

    func dismissBlockedNavigation() {
        blockedNavigation = nil
    }

    /// 主文档响应头到了：网络这条路是通的，撤掉看门狗。
    func noteMainResponseHead() {
        cancelStallWatchdog()
        // 身份记录不在这里清：新的导航拿到响应后，旧导航的 -999 仍可能迟到，
        // 留着才能继续把它认成「看门狗断开」而不是用户取消。
    }

    /// - Parameter keepingDeadline: 切标签暂停排程时为 true：只取消这一轮计时，
    ///   保留 stallDeadline，切回来按剩余时间续上。
    private func cancelStallWatchdog(keepingDeadline: Bool = false) {
        stallWatchdog?.cancel()
        stallWatchdog = nil
        if !keepingDeadline { stallDeadline = nil }
    }

    /// 看门狗取消记录的有上限清理：按存活时间淘汰，再压一次条数上限。
    /// 加记录前和匹配取消回调前都要先跑一遍：过期记录不能继续参与「这是看门狗断的」判定，
    /// 否则一个早就没人管的旧对象会把新的 -999 认成看门狗主动取消。
    private func pruneWatchdogAbortedNavigations() {
        guard !watchdogAbortedNavigations.isEmpty else { return }
        let now = Date()
        watchdogAbortedNavigations.removeAll { now.timeIntervalSince($0.at) > watchdogAbortedLifetime }
        trimWatchdogAbortedNavigations()
    }

    /// 只保留最新的 watchdogAbortedLimit 条。
    /// append 之后必须再跑一次：已有 8 条时 prune 一个都删不掉，再 append 就成了 9 条。
    private func trimWatchdogAbortedNavigations() {
        if watchdogAbortedNavigations.count > watchdogAbortedLimit {
            watchdogAbortedNavigations.removeFirst(watchdogAbortedNavigations.count - watchdogAbortedLimit)
        }
    }

    /// 看门狗要断掉当前这条导航：先登记这个 WKNavigation 对象。
    /// 取消回调可能晚于 0.4 秒后的重新 load，按对象身份认才不会把它误记成用户取消。
    private func noteWatchdogAbort() {
        guard let navigation = watchedNavigation else { return }
        // 先按存活时间清理再加，免得新记录被旧记录挤掉判定时机。
        pruneWatchdogAbortedNavigations()
        watchdogAbortedNavigations.append((navigation, navigationToken, Date()))
        // 加完再压一次条数：这样「新增后最多 8 条」才真的成立。
        trimWatchdogAbortedNavigations()
    }

    /// 排队一个自动重试；同一时间只保留一个，新的会顶掉旧的。
    /// - Parameters:
    ///   - token: 原导航链身份，`load(reusingToken:)` 才不会重置重试额度。
    ///   - error: 触发这次重试的原始错误，看门狗超时传 nil。
    private func scheduleAutoRetry(after delay: TimeInterval, url: URL, token: UUID, error: NSError? = nil) {
        cancelPendingAutoRetry()
        let id = UUID()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // 取消和开跑都发生在主线程：这里同时挡掉「已取消」和「队里已经换成别人」两种情况。
            // 已经开跑的任务不可能再被撤，所以取消语义就是「开跑前撤掉」。
            guard self.pendingAutoRetryID == id, self.navigationToken == token else { return }
            self.pendingAutoRetry = nil
            self.pendingAutoRetryID = nil
            self.requestedKey = nil
            self.resumeAutoRetry(to: url, reusingToken: token, originalError: error)
        }
        pendingAutoRetry = work
        pendingAutoRetryID = id
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// 同一导航链内的自动重发。
    /// 幂等且无请求体的请求照原样重发（方法 / 头 / cachePolicy / timeoutInterval 都保留）；
    /// 非幂等或带请求体的请求不重发 —— 重发 POST 可能重复提交，改发 GET 又不是用户要的页面，
    /// 所以直接按失败收尾。
    /// 记录必须能证明属于当前导航链（身份 token 对得上、地址对得上）才敢复用；
    /// 对不上就放弃重试，绝不退回 URL 入口拿一条不知道是什么的请求去发。
    private func resumeAutoRetry(to url: URL, reusingToken token: UUID, originalError: NSError?) {
        guard let record = navigationRequestRecord, record.token == token else {
            AppDiagnostics.shared.log("NAV", "自动重试：没有当前导航链的请求记录，放弃重试 url=\(AppDiagnostics.safeURL(url))")
            finishUnretryableFailure(url: url, error: originalError)
            return
        }
        guard let requestURL = record.request.url,
              Self.navigationKey(requestURL) == Self.navigationKey(url) else {
            AppDiagnostics.shared.log(
                "NAV",
                "自动重试：请求记录与本次导航地址不一致，放弃重试 记录=\(AppDiagnostics.safeURL(record.request.url)) 目标=\(AppDiagnostics.safeURL(url))"
            )
            finishUnretryableFailure(url: url, error: originalError)
            return
        }
        guard Self.isSafeToReplay(record.request) else {
            AppDiagnostics.shared.log(
                "NAV",
                "非幂等请求不自动重试 method=\(record.request.httpMethod ?? "GET") 有体=\(record.request.httpBody != nil || record.request.httpBodyStream != nil) url=\(AppDiagnostics.safeURL(url))"
            )
            finishUnretryableFailure(url: url, error: originalError)
            return
        }
        load(record.request, reusingToken: token)
    }

    /// 不能自动重试时按失败收尾：状态一次清干净，给用户错误卡片，不留下假的「正在加载」。
    /// - Parameter error: 触发这次重试的原始错误（看门狗超时传 nil）。有就照原样上报，
    ///   不能把 CannotConnectToHost 之类统一写成超时，否则用户和日志都看不出真实故障。
    private func finishUnretryableFailure(url: URL, error: NSError?) {
        let elapsed = navigationStartedAt.map { String(format: "%.1f 秒", Date().timeIntervalSince($0)) } ?? "未知"
        isColdStarting = false
        cancelStallWatchdog()
        requestedKey = nil
        userInitiatedKey = nil
        navigationStartedAt = nil
        isLoading = false
        finishProgress()
        let stage = "连接失败（该请求不能自动重发）"
        diagnostic = "阶段：\(stage)\n地址：\(url.absoluteString)"
            + (error.map { "\n原因：\($0.localizedDescription)" } ?? "")
        failure = BrowserNavigationFailure(
            stage: error.map { "\(stage)：\($0.localizedDescription)" } ?? stage,
            elapsed: elapsed,
            // 保留原始错误域与错误码：连接被拒就得显示连接被拒，不能统一写成超时。
            code: error?.code ?? NSURLErrorTimedOut,
            domain: error?.domain ?? NSURLErrorDomain,
            url: url.absoluteString
        )
        AppDiagnostics.shared.log(
            "ERROR",
            "放弃自动重试 code=\(error?.code ?? NSURLErrorTimedOut) domain=\(error?.domain ?? NSURLErrorDomain) description=\(error?.localizedDescription ?? "无") url=\(AppDiagnostics.safeURL(url))"
        )
        if let webView { update(webView) }
    }

    /// 撤掉还没执行的自动重试；返回是否真的撤掉了一个。
    @discardableResult
    private func cancelPendingAutoRetry() -> Bool {
        guard let work = pendingAutoRetry else { return false }
        work.cancel()
        pendingAutoRetry = nil
        pendingAutoRetryID = nil
        return true
    }

    /// 切走标签、拆掉视图时调用：只撤这一轮的排程，保留原截止时间，
    /// 切回来才能接着用剩下的预算，而不是重新获得完整 8 秒。
    func suspendNavigationTimers() {
        cancelStallWatchdog(keepingDeadline: true)
        // 已经排队、还没执行的自动重试也要撤：切走的页面不该在后台再发一次请求。
        // 额度不回滚（不动 automaticRetryUsedToken），切回来不会重新拿到重试机会。
        if cancelPendingAutoRetry() {
            isLoading = false
            finishProgress()
            diagnostic = "阶段：已暂停（切走标签时取消了排队中的自动重试）"
            AppDiagnostics.shared.log("NAV", "切走标签：取消排队中的自动重试 url=\(AppDiagnostics.safeURL(lastRequestedURL))")
        }
    }

    /// 多级重定向：不重新起算，也不另起一条计时——预算仍然是「本次导航 8 秒」，
    /// 否则一串 302 就能把超时无限推后。这里只把剩余预算打出来，方便对日志。
    func noteServerRedirect(_ view: WKWebView, navigation: WKNavigation?) {
        // 只认当前可信链的那个导航对象：旧导航迟到的重定向回调不许污染地址链。
        if let navigation, var chain = mainDocumentChain, chain.navigation === navigation,
           let url = view.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            let key = Self.navigationKey(url)
            if !chain.addressKeys.contains(key) {
                if chain.addressKeys.count >= 16 {
                    chain.addressKeys.removeFirst()
                }
                chain.addressKeys.append(key)
                mainDocumentChain = chain
            }
        }
        let remaining = stallDeadline.map { String(format: "%.1f", max(0, $0.timeIntervalSinceNow)) } ?? "无"
        AppDiagnostics.shared.log("NAV", "服务器重定向 url=\(AppDiagnostics.safeURL(view.url)) 看门狗剩余 \(remaining) 秒")
    }

    /// - Parameter deadline: 续用已有的截止时间（切回标签时传），nil 表示新开一次 8 秒预算。
    private func armStallWatchdog(for url: URL, token: UUID, deadline: Date? = nil) {
        cancelStallWatchdog()
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
        let key = Self.navigationKey(url)
        let work = DispatchWorkItem { [weak self] in
            guard let self, let webView = self.webView else { return }
            // 身份和地址都要对得上：上一条导航留下的延迟任务不能杀现在这一条。
            guard self.navigationToken == token, self.isLoading, self.requestedKey == key else { return }
            self.stallWatchdog = nil
            self.stallDeadline = nil
            if self.automaticRetryUsedToken == token {
                // 这条导航链的自动重试额度已经用掉（不管是看门狗还是网络错误用的）：不再重发。
                AppDiagnostics.shared.log("NAV", "看门狗：本条导航已用过自动重试，停止等待 url=\(AppDiagnostics.safeURL(url))")
                self.diagnostic = "阶段：连接超时（已自动重试一次）\n地址：\(url.absoluteString)"
                self.failure = BrowserNavigationFailure(
                    stage: "连接超时（已自动重试一次）",
                    elapsed: "8.0 秒",
                    code: NSURLErrorTimedOut,
                    domain: NSURLErrorDomain,
                    url: url.absoluteString
                )
                self.noteWatchdogAbort()
                webView.stopLoading()
                self.update(webView)
                self.isLoading = false
                self.finishProgress()
                self.requestedKey = nil
                return
            }
            self.automaticRetryUsedToken = token
            AppDiagnostics.shared.log("NAV", "看门狗：8 秒未收到响应，断开连接重试 url=\(AppDiagnostics.safeURL(url))")
            // 同时用 URLSession 对同一个地址探一次：它自己有独立的连接池，
            // 秒回说明网络是通的、卡的是 WebKit 那边；也卡说明这条路真的不通。
            self.probeReachability(for: url)
            // 重试目标就用武装时传进来的那次地址：webView.url 这时往往还是上一条已提交的页面
            // 甚至是 about:blank，拿它当目标会把用户送到错的页面。重定向后的目标另案处理。
            self.noteWatchdogAbort()
            webView.stopLoading()
            // 稍等一下让 WebKit 真的把连接拆掉，再按原地址重新发起，拿到的是一条新连接。
            // 排成可取消的任务：这 0.4 秒里用户切走标签就不会在后台重发。
            // load() 有「同 URL 加载中直接忽略」的去重，scheduleAutoRetry 里已先清掉 requestedKey。
            self.scheduleAutoRetry(after: 0.4, url: url, token: token)
        }
        stallWatchdog = work
        if let deadline {
            // 续用原截止时间：剩余多少就排多少，已经过期就立刻执行超时处理。
            stallDeadline = deadline
            let remaining = max(0, deadline.timeIntervalSinceNow)
            AppDiagnostics.shared.log("NAV", "看门狗：按原截止时间续排，剩余 \(String(format: "%.1f", remaining)) 秒 url=\(AppDiagnostics.safeURL(url))")
            DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)
        } else {
            stallDeadline = Date().addingTimeInterval(8)
            DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: work)
        }
    }

    /// 同址探针：只取响应头（Range: bytes=0-0），用来和 WebView 那次导航做对照。
    private func probeReachability(for url: URL) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        request.setValue("HLSDownloaderProbe/1.0", forHTTPHeaderField: "User-Agent")
        let started = Date()
        let session = URLSession(configuration: .ephemeral)
        session.dataTask(with: request) { _, response, error in
            let seconds = String(format: "%.2f", Date().timeIntervalSince(started))
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            let detail = error.map { " error=\(($0 as NSError).code)" } ?? ""
            DispatchQueue.main.async {
                AppDiagnostics.shared.log(
                    "PROBE",
                    "同址探针 \(seconds) 秒 status=\(status)\(detail) url=\(AppDiagnostics.safeURL(url))"
                )
            }
            session.finishTasksAndInvalidate()
        }.resume()
    }

    func markContentPresented() {
        guard !hasPresentedContent else { return }
        hasPresentedContent = true
        failure = nil
        automaticRetryUsedToken = nil
        processRecoveryKey = nil
        isColdStarting = false
    }

    func showStartPage() {
        isColdStarting = false
        hasPresentedContent = false
        isShowingStartPage = true
        guard let webView else {
            pendingStartPage = true
            webViewID = UUID()
            diagnostic = "阶段：正在恢复浏览器"
            AppDiagnostics.shared.log("NAV", "主页点击时 WebView 不在，触发重建并排队显示起始页")
            return
        }
        displayStartPage(in: webView)
    }

    func webViewDidAttach(_ view: WKWebView) {
        webView = view
        if pendingStartPage {
            pendingStartPage = false
            AppDiagnostics.shared.log("NAV", "WebView 已恢复，执行排队的主页请求")
            displayStartPage(in: view)
        } else if view.isLoading, let target = lastRequestedURL, let deadline = stallDeadline {
            // 切走的标签又切回来了，而且这条导航还在跑：沿用原截止时间续排，
            // 剩余多少给多少，不重新获得完整 8 秒。
            armStallWatchdog(for: target, token: navigationToken, deadline: deadline)
        }
    }

    private func displayStartPage(in view: WKWebView) {
        view.stopLoading()
        requestedKey = nil
        userInitiatedKey = nil
        navigationRequestRecord = nil
        // 回起始页：上一条导航的计时和重试额度一起作废。
        beginNavigationAttempt()
        retireCurrentNavigation(reason: "返回起始页")
        watchedNavigation = nil
        isShowingStartPage = true
        navigationStartedAt = Date()
        estimatedProgress = 0
        showsNavigationProgress = false
        diagnostic = "阶段：返回起始页"
        AppDiagnostics.shared.log("NAV", "返回应用起始页（显示原生起始页覆盖层）")
        // Keep a harmless blank document underneath. The visible start page is
        // the native SwiftUI overlay, not an empty HTML document.
        view.loadHTMLString("<!doctype html><html><head><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"></head><body></body></html>", baseURL: nil)
        update(view)
    }

    func goHome() {
        guard let url = URL(string: "https://www.google.com/") else { return }
        load(url)
    }

    func rebuildWebView() {
        AppDiagnostics.shared.log("WEBKIT", "用户请求重建 WKWebView")
        webView?.stopLoading()
        progressObservation?.invalidate()
        progressObservation = nil
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        webView = nil
        retainedCoordinator = nil
        requestedKey = nil
        userInitiatedKey = nil
        navigationRequestRecord = nil
        navigationStartedAt = nil
        beginNavigationAttempt()
        retireCurrentNavigation(reason: "重建 WebView")
        watchedNavigation = nil
        canGoBack = false
        canGoForward = false
        isLoading = false
        diagnostic = "阶段：浏览器已重置"
        webViewID = UUID()
    }

    func dispose() {
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        webView = nil
        retainedCoordinator = nil
        navigationRequestRecord = nil
        mainDocumentChain = nil
        currentNavigationObject = nil
        acceptedProgrammaticNavigation = nil
        pendingProgrammaticNavigation = nil
        cancelStallWatchdog()
        // 控制器销毁：排好的自动重试和取消记录一起放掉。
        cancelPendingAutoRetry()
        // 控制器销毁：这里的记录只用于给迟到的 -999 归类，随视图一起放掉。
        watchdogAbortedNavigations.removeAll()
    }

    static func navigationKey(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        components.fragment = nil
        if components.path.isEmpty { components.path = "/" }
        if (components.scheme == "https" && components.port == 443) ||
            (components.scheme == "http" && components.port == 80) {
            components.port = nil
        }
        return components.string ?? url.absoluteString
    }

    func recordStage(_ stage: String, view: WKWebView) {
        let address = view.url?.absoluteString ?? requestedKey ?? "未知"
        diagnostic = "阶段：\(stage)\n地址：\(address)\n加载状态：\(view.isLoading ? "加载中" : "已停止")"
        AppDiagnostics.shared.log("WEBKIT", "\(stage) url=\(AppDiagnostics.safeURL(view.url)) loading=\(view.isLoading)")
    }

    /// WebKit 真正开始发请求（didStartProvisionalNavigation）。
    /// 「用户点下去 → 这里」的空档就是 WebView / 内容进程的启动成本，单独记一条，
    /// 用来判断预热有没有效果；同时把计时基准挪到这里，后面的 elapsed 才是真实网络耗时。
    func markProvisionalStart(_ view: WKWebView, navigation: WKNavigation?) {
        // 身份核对必须排在所有状态写入之前：旧导航迟到的 didStart 完全可能在新导航之后到达，
        // 它一旦先写了计时和阶段诊断，就会把当前可信导航的状态顶掉。
        guard let accepted = acceptedProgrammaticNavigation else {
            // 网页自主导航、规则重载、起始页这类没经过 load() 的导航都走这里：本来就没有快照可核对。
            AppDiagnostics.shared.log(
                "WEBKIT",
                "didStart 无待核对导航快照（不覆盖当前导航状态）url=\(AppDiagnostics.safeURL(view.url))"
            )
            return
        }
        guard let started = navigation else {
            AppDiagnostics.shared.log(
                "WEBKIT",
                "didStart 回调没有导航对象（不覆盖当前导航状态）url=\(AppDiagnostics.safeURL(view.url))"
            )
            return
        }
        guard started === accepted.navigation, accepted.token == navigationToken else {
            AppDiagnostics.shared.log(
                "WEBKIT",
                "didStart 导航身份不匹配（不覆盖当前导航状态）对象一致=\(started === accepted.navigation) token一致=\(accepted.token == navigationToken) url=\(AppDiagnostics.safeURL(view.url))"
            )
            return
        }

        // 到这里才承认这条导航是「当前可信导航」。
        if let startedAt = navigationStartedAt {
            let gap = String(format: "%.2f", Date().timeIntervalSince(startedAt))
            AppDiagnostics.shared.log("WEBKIT", "请求已发出 导航启动耗时 \(gap) 秒 url=\(AppDiagnostics.safeURL(view.url))")
        }
        navigationStartedAt = Date()
        recordStage("开始加载", view: view)
        acceptedProgrammaticNavigation = nil
        currentNavigationObject = started
        var addressKeys: [String] = []
        if let target = lastRequestedURL { addressKeys.append(Self.navigationKey(target)) }
        mainDocumentChain = MainDocumentChain(
            navigation: started,
            token: navigationToken,
            addressKeys: addressKeys
        )
        // 只给自己发起的那条导航计时：预算覆盖「请求已发出 → 主文档响应头」，
        // 刷新、自动重试走的是同一条路径，不用另补计时。
        // 页面脚本点出去的导航没有可信的重试目标，不武装，免得救错页。
        guard let watched = watchedNavigation, started === watched,
              let target = lastRequestedURL else { return }
        armStallWatchdog(for: target, token: navigationToken)
    }

    /// 加载错误阶段：区分「连接阶段失败」与「页面加载失败」。
    /// 用它代替比较 UI 文案字符串，阶段只影响呈现措辞，不参与归属判断。
    enum NavigationFailurePhase {
        case provisional
        case committed
    }

    func recordError(
        _ error: Error,
        stage: String,
        phase: NavigationFailurePhase,
        view: WKWebView,
        navigation: WKNavigation? = nil
    ) {
        let value = error as NSError
        if value.domain == NSURLErrorDomain && value.code == NSURLErrorCancelled {
            // 先淘汰过期记录：超过存活时间的登记不再算「看门狗主动断开」。
            pruneWatchdogAbortedNavigations()
            if let navigation,
               let index = watchdogAbortedNavigations.firstIndex(where: { $0.navigation === navigation }) {
                // 只删掉这一条记录，别人的取消记录留着。
                watchdogAbortedNavigations.remove(at: index)
                // 这条取消是看门狗自己断的：不但不算故障，也不回写任何状态 ——
                // 这条导航可能已经结束，新导航正在跑，不能让旧回调动它。
                AppDiagnostics.shared.log("NAV", "导航取消 -999（看门狗主动断开，已按导航对象确认）url=\(AppDiagnostics.safeURL(view.url))")
                return
            }
            AppDiagnostics.shared.log("NAV", "导航取消 -999（新导航替代或用户停止），不视为连接故障 url=\(AppDiagnostics.safeURL(view.url))")
            update(view)
            return
        }
        // 102 帧框加载已中断：转下载自己 cancel 导航、或页面又发起新导航都会走到这里，不是连接故障。
        if value.domain == "WebKitErrorDomain" && value.code == 102 {
            AppDiagnostics.shared.log("NAV", "导航取消 102（帧框加载中断，多为转下载或新导航替代），不视为连接故障 url=\(AppDiagnostics.safeURL(view.url))")
            update(view)
            return
        }

        let failedURL = (value.userInfo[NSURLErrorFailingURLStringErrorKey] as? String) ?? lastRequestedURL?.absoluteString
        let network = NetworkStatusMonitor.shared.summary
        let phaseText = phase == .committed ? "页面加载失败" : "连接阶段失败"
        // 看门狗要等归属判定之后再撤：迟到的旧错误不许把新导航的计时掐掉。

        // ② 硬排除：明确不属于当前可信链的错误（旧导航迟到、已被替换的链）。
        //    身份与 token 任一不符都不改任何状态，只记日志。
        if let navigation, let chain = mainDocumentChain,
           chain.navigation !== navigation || chain.token != navigationToken {
            AppDiagnostics.shared.log(
                "ERROR",
                "旧导航迟到错误，已忽略 chain.token≠current=\(chain.token != navigationToken) url=\(failedURL ?? "未提供")"
            )
            update(view)
            return
        }
        if let navigation, let current = currentNavigationObject, current !== navigation {
            AppDiagnostics.shared.log("ERROR", "错误来自非当前导航对象，已忽略 url=\(failedURL ?? "未提供")")
            update(view)
            return
        }

        // ③ 归属成立：错误对象就是当前可信链那条导航。
        let isMainDocumentFailure: Bool
        if let navigation, let chain = mainDocumentChain,
           chain.navigation === navigation, chain.token == navigationToken {
            isMainDocumentFailure = true
        } else {
            isMainDocumentFailure = false
        }

        // ④ 身份不可确认（无可信链 / 无导航对象）：保守处理。
        //    不弹全屏错误、不自动重试、不改任何导航状态，只留下诊断与日志。
        guard isMainDocumentFailure else {
            // 只写日志与诊断，不动 diagnostic / failure / 看门狗 / 进度：
            // 这条错误可能来自一个我们无法确认身份的导航，不能影响正在跑的页面。
            AppDiagnostics.shared.log(
                "ERROR",
                "无法归因的加载错误（不覆盖页面、不自动重试）phase=\(phaseText) code=\(value.code) domain=\(value.domain) url=\(failedURL ?? "未提供") network=\(network)"
            )
            return
        }

        isColdStarting = false
        let elapsed = navigationStartedAt.map { String(format: "%.1f 秒", Date().timeIntervalSince($0)) } ?? "未知"
        cancelStallWatchdog()

        let canRetry = value.domain == NSURLErrorDomain
            && [NSURLErrorTimedOut, NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost,
                NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet].contains(value.code)
        // 主文档连接失败先自动重试一次：这类错误十有八九是那一下网络抖动，
        // 重试一次就能通，不用让用户自己去点刷新。
        if canRetry, let target = lastRequestedURL, automaticRetryUsedToken != navigationToken {
            automaticRetryUsedToken = navigationToken
            diagnostic = "阶段：连接失败，正在自动重试\n地址：\(target.absoluteString)"
            requestedKey = nil
            navigationStartedAt = nil
            finishProgress()
            AppDiagnostics.shared.log("NAV", "主文档连接失败 code=\(value.code)（\(network)），1.5 秒后自动重试 url=\(AppDiagnostics.safeURL(target))")
            // 沿用同一条导航链：beginNavigationAttempt() 不会执行，automaticRetryUsedToken 保持，
            // 所以看门狗和网络错误加起来，一条链最多就是一次自动重试。
            // 排成可取消的任务：这 1.5 秒里用户切走标签就不在后台重发。
            scheduleAutoRetry(after: 1.5, url: target, token: navigationToken, error: value)
            update(view)
            return
        }

        diagnostic = "阶段：\(stage)\n耗时：\(elapsed)\n失败地址：\(failedURL ?? "未提供")\n错误域：\(value.domain)\n错误码：\(value.code)\n描述：\(value.localizedDescription)\n网络：\(network)"
        failure = BrowserNavigationFailure(stage: stage, elapsed: elapsed, code: value.code, domain: value.domain, url: failedURL)
        requestedKey = nil
        navigationStartedAt = nil
        finishProgress()
        // failedURL 必须一起打：这次报错的是主文档本身还是子资源，全靠它区分。
        AppDiagnostics.shared.log("ERROR", "stage=\(stage) elapsed=\(elapsed) domain=\(value.domain) code=\(value.code) description=\(value.localizedDescription) url=\(AppDiagnostics.safeURL(view.url)) failedURL=\(failedURL ?? "未提供") network=\(network)")
        update(view)
    }

    /// 导航结束（完成或失败）的收尾。
    /// 只处理「可信导航状态」：身份、重试额度、目标地址、看门狗，一律要求导航对象就是当前可信对象。
    /// 网页自主导航与旧导航迟到的完成回调在这里被白名单拦下，交给 finishPageDisplay 只复位展示状态。
    func navigationFinished(_ view: WKWebView, navigation: WKNavigation?) {
        guard let current = currentNavigationObject, let navigation, navigation === current else {
            AppDiagnostics.shared.log(
                "NAV",
                "didFinish 非可信导航（不清理身份状态）nav=\(navigation == nil ? "nil" : "对象不匹配") url=\(AppDiagnostics.safeURL(view.url))"
            )
            finishPageDisplay(view)
            return
        }
        requestedKey = nil
        navigationStartedAt = nil
        failure = nil
        automaticRetryUsedToken = nil
        processRecoveryKey = nil
        mainDocumentChain = nil
        currentNavigationObject = nil
        acceptedProgrammaticNavigation = nil
        pendingProgrammaticNavigation = nil
        // 不清 watchdogAbortedNavigations：别的旧导航可能还没回 -999。
        cancelStallWatchdog()
        diagnostic = "阶段：加载完成\n地址：\(view.url?.absoluteString ?? "未知")"
        update(view)
        finishProgress()
    }

    /// 页面展示状态收尾：进度条、加载态、诊断文案。
    /// 不做身份判断，但它只读 view 的真实状态，并且绝不碰正在跑的其他导航：
    /// 只要 WebView 还在加载（旧导航迟到的 didFinish 就是这种情形），就什么都不改。
    func finishPageDisplay(_ view: WKWebView) {
        update(view)
        guard !view.isLoading else {
            AppDiagnostics.shared.log("NAV", "非可信 didFinish 时页面仍在加载，跳过展示状态收尾 url=\(AppDiagnostics.safeURL(view.url))")
            return
        }
        finishProgress()
    }

    func update(_ view: WKWebView) {
        canGoBack = view.canGoBack
        canGoForward = view.canGoForward
        isLoading = view.isLoading
    }
}

/// 主文档被判定成文件（zip / ipa 之类）而不是网页时，交给上层弹确认框，
/// 由用户确认（可改名）后才进下载队列。
struct BrowserFileDownload: Identifiable {
    let id = UUID()
    let url: URL
    let cookies: [HTTPCookie]
    let referrer: URL?
    /// 建议文件名：Content-Disposition → URL 的 fn 参数 → 路径末段，哈希名会被替换掉。
    let suggestedFileName: String
    let host: String
    /// 这次下载来自一个刚建出来、从未显示过任何页面的新标签：确认框弹出的同时可以把它关掉。
    let isBlankTab: Bool
    /// 触发下载的那个标签的控制器：上层据此判断该关哪一页，避免关掉用户正在看的标签。
    let controller: BrowserController
}

struct BrowserView: UIViewRepresentable {
    let address: String
    @ObservedObject var controller: BrowserController
    let onCapture: (URL, [HTTPCookie], Bool) -> Void
    let onAddressChange: (String) -> Void
    let onNewTab: (URL?) -> Void
    /// 元素点选：网页里回传的 action（ready / preview / save / cancel）与当前选择器。
    let onAdPicker: (String, String?, Int) -> Void
    /// 主文档是文件（zip/ipa 之类）而不是网页时，交给上层弹确认框，别在标签页里渲染成乱码。
    let onFileDownload: (BrowserFileDownload) -> Void
    let isSniffingEnabled: Bool
    let isVideoSniffingEnabled: Bool
    let isAdRedirectBlockingEnabled: Bool
    let isPopupBlockingEnabled: Bool
    /// 全 App 共享的规则引擎：解析/编译只在引擎里做一次，标签页只负责取结果。
    @ObservedObject var adRuleEngine: AdRuleEngine
    let isDesktopMode: Bool
    let stripMobilePrefix: Bool
    let zoomLevel: Double
    /// 网页控制台（eruda）：只在工具箱里手动打开的标签上注入，默认关。
    let showConsole: Bool
    /// 浏览器标识：auto / ios / android / windows / mac / custom。
    let userAgentMode: String
    /// custom 模式下用户填的 UA 串。
    let customUserAgent: String

    /// 桌面版的 UA：光靠它不够（很多站点按 viewport 排版），还要配合
    /// 导航回调里给的 preferredContentMode。写成常量避免三处各写一份。
    private static let desktopUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    /// 内置的其它浏览器标识：有些站点只认安卓 UA 才给完整播放器，或者按 PC 串
    /// 放全功能页面。都写成常量，工具箱里直接选。
    static let androidUserAgent = "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36"
    static let windowsUserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    /// 把标签上的浏览器标识解析成真正要设给 WebView 的 UA。
    /// auto 跟随桌面版：桌面版给 Mac 串，否则给标准 iOS Safari 串。
    static func resolvedUserAgent(mode: String, custom: String, desktopMode: Bool) -> String? {
        switch mode {
        case "ios": return mobileSafariUserAgent
        case "android": return androidUserAgent
        case "windows": return windowsUserAgent
        case "mac": return desktopUserAgent
        case "custom":
            let value = custom.trimmingCharacters(in: .whitespacesAndNewlines)
            // 自定义留空时退回标准 Safari 串：WKWebView 默认串缺 Safari 标识，
            // 站点会当成内置浏览器降级，不如给个完整的。
            return value.isEmpty ? mobileSafariUserAgent : value
        default:
            return desktopMode ? desktopUserAgent : mobileSafariUserAgent
        }
    }

    /// 选 Windows / macOS 串时也该按桌面视口排版，否则 PC 页面挤在移动宽度里。
    /// 自定义串按内容粗判，auto 完全跟随桌面版开关。
    static func effectiveDesktopLayout(mode: String, custom: String, desktopMode: Bool) -> Bool {
        switch mode {
        case "windows", "mac": return true
        case "ios", "android": return false
        case "custom":
            let value = custom.lowercased()
            return value.contains("windows") || value.contains("macintosh") || value.contains("x11")
        default:
            return desktopMode
        }
    }

    /// 日志与界面用的短名。
    static func userAgentLabel(mode: String, resolved: String?) -> String {
        switch mode {
        case "ios": return "iOS Safari"
        case "android": return "Android Chrome"
        case "windows": return "Windows Chrome"
        case "mac": return "macOS Safari"
        case "custom": return resolved == nil ? "自定义（空白，用默认）" : "自定义"
        default: return resolved == nil ? "默认" : "跟随桌面版"
        }
    }

    /// 移动版的 UA：WKWebView 默认串不带 Version/x.0 和 Safari/604.1，站点据此判定为
    /// 「App 内置浏览器」并降级播放器（简陋皮肤、画面点不动、弹幕框常驻抢点击）。
    /// 补成标准 iOS Safari 串，系统版本跟着设备走。
    static var mobileSafariUserAgent: String {
        let system = UIDevice.current.systemVersion.replacingOccurrences(of: ".", with: "_")
        let major = system.split(separator: "_").first.map(String.init) ?? "18"
        return "Mozilla/5.0 (iPhone; CPU iPhone OS \(system) like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(major).0 Mobile/15E148 Safari/604.1"
    }

    /// eruda 直接打进 App，不走 CDN：多数站点的 CSP 会拦掉外部脚本，而且控制台会在静默中不出现。
    private static let erudaSource: String = {
        guard let url = Bundle.main.url(forResource: "eruda", withExtension: "js"),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            AppDiagnostics.shared.log("CONSOLE", "eruda.js 未打进 App，网页控制台不可用")
            return ""
        }
        return text
    }()

    /// 源码 + 一次初始化。__erudaBooted 保证同一文档里只 init 一次；
    /// 关闭时那条销毁脚本会把它清掉，下次打开还能重新初始化。
    private static let erudaBootstrap: String = erudaSource + "\n;(function(){if(!window.eruda||window.__erudaBooted)return;window.__erudaBooted=true;window.eruda.init({useShadowDom:true,tool:['console','elements','network','resources','info','settings']});})();"

    /// 关闭控制台：移除悬浮球，并清掉幂等标记。
    private static let erudaTeardown = ";(function(){try{if(window.eruda&&window.eruda.destroy)window.eruda.destroy();}catch(e){}window.__erudaBooted=false;})();"


    /// 桌面模式只改写页面自己声明的 width=device-width viewport，不创建或删除 meta。
    /// 脚本仅注入主框架；模式切换时由 Coordinator 通过 __dsViewport.setEnabled 同步。
    private static func desktopViewportScript(enabled: Bool) -> String {
        let enabledLiteral = enabled ? "true" : "false"
        return """
        (() => {
          const ENABLED_AT_INSTALL = \(enabledLiteral);
          const DESKTOP_LAYOUT_WIDTH = 980;
          const MAX_REWRITES = 24;
          const DISPATCH_RESIZE = false;

          if (window.__dsViewport) {
            window.__dsViewport.setEnabled(ENABLED_AT_INSTALL);
            return;
          }

          const records = new Map();
          let enabled = false;
          let rewrites = 0;
          let gaveUp = false;
          let docWatcher = null;
          let rootWatcher = null;
          let headWatcher = null;
          let observedRoot = null;
          let observedHead = null;

          const stopObservers = () => {
            if (docWatcher) docWatcher.disconnect();
            if (rootWatcher) rootWatcher.disconnect();
            if (headWatcher) headWatcher.disconnect();
            docWatcher = null;
            rootWatcher = null;
            headWatcher = null;
            observedRoot = null;
            observedHead = null;
          };

          // 用 nodeType / nodeName 判断而不是 instanceof：注入的脚本在页面主世界里跑，
          // 但遇到跨 realm（别处创建的节点、XML 文档）时 instanceof 会误判成 false，
          // 一个真 viewport meta 就被跳过、桌面宽度不生效。
          const isViewportMeta = meta =>
            !!meta && meta.nodeType === 1 && meta.nodeName === 'META' &&
            (meta.getAttribute('name') || '').trim().toLowerCase() === 'viewport';

          // 放弃所有权前先撤销自己的写入：否则 name 改回来时页面的基准是 width=980，
          // 切回移动模式已无记录可恢复，会一直停在桌面宽度。
          // 只在「内容还是最后写入值」时还原，不覆盖站点在此期间自己的修改。
          // 不要求 meta.isConnected：节点只是被挪了位置（remove + insert 分两次）时，
          // 回调这一拍看到的可能是「已脱离」，此时照样写回原值，插回去才不会带着 980。
          const dropRecord = meta => {
            const record = records.get(meta);
            if (record && meta.getAttribute('content') === record.lastWritten) {
              // original 必然是字符串：processMeta 只登记 content 非 null 的 meta。
              meta.setAttribute('content', record.original);
            }
            records.delete(meta);
          };

          // 已脱离文档的节点不再影响渲染，记录直接回收。节点若只是被挪位置，
          // 回调这一拍 isConnected 仍为 true，不会被误删。
          const dropDetachedRecord = node => {
            if (!node || (node.nodeType !== 1 && node.nodeType !== 11)) return;
            if (node.nodeType === 1 && node.nodeName === 'META') {
              if (records.has(node) && !node.isConnected) dropRecord(node);
              return;
            }
            if (!node.querySelectorAll) return;
            for (const meta of node.querySelectorAll('meta')) {
              if (records.has(meta) && !meta.isConnected) dropRecord(meta);
            }
          };

          const restore = () => {
            stopObservers();
            for (const [meta, record] of records) {
              if (!meta.isConnected || !isViewportMeta(meta)) continue;
              if (meta.getAttribute('content') === record.lastWritten) {
                meta.setAttribute('content', record.original);
              }
            }
            records.clear();
            rewrites = 0;
            gaveUp = false;
          };

          const writeMeta = (meta, original, transformed) => {
            if (rewrites >= MAX_REWRITES) {
              gaveUp = true;
              stopObservers();
              return;
            }
            // 原始值以「本次写入前的站点值」为准：站点在桌面模式下更新过 viewport 时，
            // 切回移动模式要恢复到最后一次站点声明，而不是会话开始时的第一版。
            records.set(meta, { original, lastWritten: transformed });
            meta.setAttribute('content', transformed);
            rewrites += 1;
            if (DISPATCH_RESIZE) window.dispatchEvent(new Event('resize'));
            if (rewrites >= MAX_REWRITES) {
              gaveUp = true;
              stopObservers();
            }
          };

          const processMeta = meta => {
            if (!enabled || gaveUp || !isViewportMeta(meta)) return;
            const content = meta.getAttribute('content');
            if (content === null) return;
            const previous = records.get(meta);
            if (previous && content === previous.lastWritten) return;

            const next = [];
            let foundDeviceWidth = false;
            for (const raw of content.split(/[;,]/)) {
              const directive = raw.trim();
              if (!directive) continue;
              const pair = directive.split('=');
              const key = (pair.shift() || '').trim().toLowerCase();
              const value = pair.join('=').trim().toLowerCase();
              if (['initial-scale', 'minimum-scale', 'maximum-scale', 'user-scalable'].includes(key)) continue;
              if (key === 'width' && value === 'device-width') {
                next.push('width=' + DESKTOP_LAYOUT_WIDTH);
                foundDeviceWidth = true;
              } else {
                next.push(directive);
              }
            }
            if (!foundDeviceWidth) return;
            const transformed = next.join(', ');
            if (transformed === content) return;
            writeMeta(meta, content, transformed);
          };

          const processAll = () => {
            if (!enabled || gaveUp) return;
            document.querySelectorAll('meta[name="viewport" i]').forEach(processMeta);
          };

          const syncHeadWatcher = () => {
            const nextHead = document.head;
            if (nextHead === observedHead) return;
            if (headWatcher) headWatcher.disconnect();
            headWatcher = null;
            observedHead = nextHead;
            if (!nextHead || !enabled || gaveUp) return;
            headWatcher = new MutationObserver(mutations => {
              for (const mutation of mutations) {
                if (mutation.type === 'attributes' && mutation.attributeName === 'name') {
                  // name 被改走时丢弃旧记录，不把 viewport 内容写回非 viewport meta。
                  dropRecord(mutation.target);
                }
                if (mutation.type === 'childList') {
                  // 被移除的 meta 不再影响页面：记录跟着回收，别让 SPA 反复增删后
                  // 在 records 里留下一串已经脱离文档的节点。
                  for (const node of mutation.removedNodes) dropDetachedRecord(node);
                }
              }
              processAll();
            });
            // 只观察 head：viewport meta 按规范只在该位置生效，WebKit 同样只认 head 里的声明，
            // 放进 body 的 meta 不会被用于布局，所以不为它扩大观察范围（全文档 subtree 观察的代价更大）。
            headWatcher.observe(nextHead, {
              childList: true,
              subtree: true,
              attributes: true,
              attributeFilter: ['name', 'content']
            });
          };

          const syncRootWatcher = () => {
            const nextRoot = document.documentElement;
            if (nextRoot !== observedRoot) {
              if (rootWatcher) rootWatcher.disconnect();
              rootWatcher = null;
              observedRoot = nextRoot;
              if (nextRoot && enabled && !gaveUp) {
                rootWatcher = new MutationObserver(() => {
                  syncHeadWatcher();
                  processAll();
                });
                // 只观察 documentElement 的直接子节点，不监听整个页面内容树。
                rootWatcher.observe(nextRoot, { childList: true });
              }
            }
            syncHeadWatcher();
          };

          const start = () => {
            if (!enabled || gaveUp) return;
            if (!docWatcher) {
              docWatcher = new MutationObserver(() => {
                syncRootWatcher();
                processAll();
              });
              // document 只观察直接子节点，用于捕获 html 根节点被替换。
              docWatcher.observe(document, { childList: true });
            }
            syncRootWatcher();
            processAll();
          };

          const setEnabled = value => {
            const next = Boolean(value);
            if (!next) {
              enabled = false;
              restore();
              return;
            }
            if (enabled) return;
            enabled = true;
            start();
          };

          window.__dsViewport = { setEnabled };
          setEnabled(ENABLED_AT_INSTALL);
        })();
        """;
    }

    /// 网页播放器按下播放后，很多站点会给页面套一层半透明黑底再进沉浸模式，
    /// 尺寸算错时就成了「整页变暗、播放器控件不见」。这里在 playing / 全屏切换
    /// 这几个时机拍快照，把覆盖大半视口的固定定位图层、控制条自身状态、video 尺寸
    /// 和采样点命中元素一起报上来，用来判断究竟是哪一层在压着页面。
    private static let playingProbeScript = """
    (() => {
      if (window.__dsPlayingProbeInstalled) return;
      window.__dsPlayingProbeInstalled = true;

      const describe = el => {
        if (!el) return 'null';
        const cls = (typeof el.className === 'string' && el.className.trim())
          ? '.' + el.className.trim().split(/\\s+/).slice(0, 2).join('.')
          : '';
        return el.tagName.toLowerCase() + (el.id ? '#' + el.id : '') + cls;
      };

      const sample = reason => {
        try {
          const w = window.innerWidth || 0;
          const h = window.innerHeight || 0;
          const overlays = [];
          const nodes = document.querySelectorAll('body *');
          for (let i = 0; i < nodes.length && overlays.length < 8; i++) {
            const el = nodes[i];
            const cs = getComputedStyle(el);
            if (cs.position !== 'fixed' && cs.position !== 'absolute') continue;
            if (cs.display === 'none' || cs.visibility === 'hidden' || cs.opacity === '0') continue;
            const rect = el.getBoundingClientRect();
            if (rect.width < w * 0.8 || rect.height < h * 0.5) continue;
            overlays.push(describe(el) + ' ' + cs.position + ' z=' + cs.zIndex
              + ' bg=' + cs.backgroundColor + ' op=' + cs.opacity + ' pe=' + cs.pointerEvents);
          }
          let controller = null;
          const ctrl = document.querySelector('.dplayer-controller, .xgplayer-controls, [class*="controller"], [class*="controls"]');
          if (ctrl) {
            const cs2 = getComputedStyle(ctrl);
            const r2 = ctrl.getBoundingClientRect();
            controller = describe(ctrl) + ' ' + Math.round(r2.width) + 'x' + Math.round(r2.height)
              + ' top=' + Math.round(r2.top) + ' op=' + cs2.opacity
              + ' vis=' + cs2.visibility + ' disp=' + cs2.display + ' pe=' + cs2.pointerEvents
              + ' z=' + cs2.zIndex;
          }
          const video = document.querySelector('video');
          let box = null;
          const hits = [];
          if (video) {
            const r = video.getBoundingClientRect();
            box = Math.round(r.width) + 'x' + Math.round(r.height)
              + ' top=' + Math.round(r.top) + ' left=' + Math.round(r.left);
            [[0.5, 0.5], [0.5, 0.9]].forEach(p => {
              const x = r.left + r.width * p[0];
              const y = r.top + r.height * p[1];
              if (x < 0 || y < 0 || x > w || y > h) return;
              hits.push(describe(document.elementFromPoint(x, y)));
            });
          }
          const payload = JSON.stringify({
            reason: reason,
            w: w,
            h: h,
            scrollY: Math.round(window.scrollY),
            bodyOverflow: document.body ? getComputedStyle(document.body).overflow : null,
            video: box,
            controller: controller,
            hits: hits,
            overlays: overlays
          });
          window.webkit.messageHandlers.pageProbe.postMessage(payload);
        } catch (_) {}
      };

      document.addEventListener('playing', () => setTimeout(() => sample('playing'), 2000), true);
      document.addEventListener('fullscreenchange', () => setTimeout(() => sample('fullscreen'), 800), true);
      document.addEventListener('webkitfullscreenchange', () => setTimeout(() => sample('webkitfullscreen'), 800), true);
    })();
    """;

    private static let nativeMediaScript = """
    (() => {
      if (window.__nativePageMediaReady) return;
      window.__nativePageMediaReady = true;
      const prepare = () => document.querySelectorAll('video').forEach(video => {
        video.setAttribute('playsinline', '');
        video.setAttribute('webkit-playsinline', '');
        video.playsInline = true;
      });
      prepare();
      try {
        new MutationObserver(prepare).observe(document.documentElement || document, {
          childList: true, subtree: true
        });
      } catch (_) {}
    })();
    """

    private static let newTabScript = """
    (() => {
      if (window.__appWindowOpenPatched) return;
      window.__appWindowOpenPatched = true;
      const post = value => {
        try {
          const target = new URL(String(value), location.href);
          if (!/^https?:$/.test(target.protocol)) return;
          window.webkit.messageHandlers.newTab.postMessage(target.href);
        } catch (_) {}
      };
      window.open = function(url) {
        let current = "";
        const locationProxy = {};
        Object.defineProperty(locationProxy, "href", {
          get() { return current || "about:blank"; },
          set(value) { current = String(value); if (current !== "about:blank") post(current); }
        });
        locationProxy.assign = value => { current = String(value); post(current); };
        locationProxy.replace = value => { current = String(value); post(current); };
        const childDocument = {
          write() {},
          writeln() {},
          open() { return childDocument; },
          close() {},
          get body() { return null; },
          get documentElement() { return null; }
        };
        const child = {
          closed: false,
          focus() {},
          blur() {},
          close() { this.closed = true; },
          // 有些站点拿到 window.open 的返回值后会立刻 write 或访问 document，
          // 以前这里只有 location，脚本一抛错后面的跳转就整段不执行，表现是点了没反应。
          document: childDocument
        };
        Object.defineProperty(child, "location", {
          get() { return locationProxy; },
          set(value) { current = String(value); if (current !== "about:blank") post(current); }
        });
        if (url && String(url) !== "about:blank") {
          current = String(url);
          post(current);
        }
        return child;
      };
    })();
    """;

    private static let sniffingScript = """
    (() => {
      if (window.__hlsSnifferInstalled) return;
      window.__hlsSnifferInstalled = true;
      const seen = new Set();
      const notify = value => {
        try {
          const raw = value && value.url ? value.url : value;
          const absolute = new URL(String(raw), location.href).href;
          if (!/\\.m3u8(?:[/?#]|$)/i.test(absolute) || seen.has(absolute)) return;
          seen.add(absolute);
          if (seen.size > 300) seen.clear();
          window.webkit.messageHandlers.hls.postMessage(absolute);
        } catch (_) {}
      };
      const originalFetch = window.fetch;
      window.fetch = function(input, init) {
        const requestURL = input && input.url ? input.url : input;
        notify(requestURL);
        const promise = originalFetch.apply(this, arguments);
        promise.then(response => {
          const type = (response.headers.get('content-type') || '').toLowerCase();
          if (/mpegurl|vnd\\.apple\\.mpegurl/.test(type)) notify(response.url);
          else if (response.url && /\\.m3u8(?:[/?#]|$)/i.test(response.url)) notify(response.url);
          else response.clone().text().then(body => {
            if (body.trimStart().replace(/^\\uFEFF/, '').startsWith('#EXTM3U')) notify(response.url);
          }).catch(() => {});
        }).catch(() => {});
        return promise;
      };
      const originalOpen = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function(method, url) {
        this.__hlsURL = url;
        notify(url);
        return originalOpen.apply(this, arguments);
      };
      const originalSend = XMLHttpRequest.prototype.send;
      XMLHttpRequest.prototype.send = function() {
        this.addEventListener('load', function() {
          try {
            const type = (this.getResponseHeader('content-type') || '').toLowerCase();
            const body = typeof this.responseText === 'string' ? this.responseText : '';
            if (/mpegurl|vnd\\.apple\\.mpegurl/.test(type) ||
                body.trimStart().replace(/^\\uFEFF/, '').startsWith('#EXTM3U')) {
              notify(this.responseURL || this.__hlsURL);
            }
          } catch (_) {}
        });
        return originalSend.apply(this, arguments);
      };
      try {
        const mediaSrc = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'src');
        if (mediaSrc && mediaSrc.set && mediaSrc.get) {
          Object.defineProperty(HTMLMediaElement.prototype, 'src', {
            configurable: true,
            enumerable: mediaSrc.enumerable,
            get: mediaSrc.get,
            set(value) { notify(value); return mediaSrc.set.call(this, value); }
          });
        }
      } catch (_) {}
      const scan = () => {
        performance.getEntriesByType('resource').forEach(entry => {
          if (/\\.m3u8(?:[/?#]|$)/i.test(entry.name)) notify(entry.name);
        });
        document.querySelectorAll('video,source').forEach(node => {
          if (node.currentSrc) notify(node.currentSrc);
          if (node.src) notify(node.src);
        });
      };
      try {
        new PerformanceObserver(list => list.getEntries().forEach(entry => {
          if (/\\.m3u8(?:[/?#]|$)/i.test(entry.name)) notify(entry.name);
        })).observe({entryTypes:['resource']});
      } catch (_) {}
      try {
        new MutationObserver(scan).observe(document.documentElement,
          {childList:true,subtree:true,attributes:true,attributeFilter:['src']});
      } catch (_) {}
      scan();
    })();
    """

    private static let videoSniffingScript = #"""
    (() => {
      if (window.__videoSnifferInstalled) return;
      window.__videoSnifferInstalled = true;
      const seen = new Set();
      const extensions = /\.(?:mp4|m4v|mov|webm|mkv|avi)(?:[?#]|$)/i;
      const notify = (value, mime = "") => {
        try {
          const raw = value && value.url ? value.url : value;
          const url = new URL(String(raw), location.href);
          if (!/^https?:$/.test(url.protocol) || (!extensions.test(url.href) && !/^(?:video\/(?:mp4|quicktime|webm|x-m4v|x-msvideo|x-matroska))$/i.test(mime))) return;
          if (/\.(?:ts|m4s)(?:[?#]|$)/i.test(url.href)) return;
          if (seen.has(url.href)) return;
          seen.add(url.href);
          if (seen.size > 300) seen.clear();
          window.webkit.messageHandlers.video.postMessage(url.href);
        } catch (_) {}
      };
      const originalFetch = window.fetch;
      window.fetch = function(input, init) {
        const promise = originalFetch.apply(this, arguments);
        promise.then(response => notify(response.url || (input && input.url ? input.url : input),
          response.headers.get('content-type') || '')).catch(() => {});
        return promise;
      };
      const originalOpen = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function(method, url) {
        this.__videoURL = url;
        notify(url);
        return originalOpen.apply(this, arguments);
      };
      const originalSend = XMLHttpRequest.prototype.send;
      XMLHttpRequest.prototype.send = function() {
        this.addEventListener('load', function() {
          try { notify(this.responseURL || this.__videoURL, this.getResponseHeader('content-type') || ''); }
          catch (_) {}
        });
        return originalSend.apply(this, arguments);
      };
      try {
        const mediaSrc = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'src');
        if (mediaSrc && mediaSrc.set && mediaSrc.get) {
          Object.defineProperty(HTMLMediaElement.prototype, 'src', {
            configurable: true,
            enumerable: mediaSrc.enumerable,
            get: mediaSrc.get,
            set(value) { notify(value); return mediaSrc.set.call(this, value); }
          });
        }
      } catch (_) {}
      const scan = () => {
        performance.getEntriesByType('resource').forEach(entry => notify(entry.name));
        document.querySelectorAll('video,source').forEach(node => {
          if (node.currentSrc) notify(node.currentSrc);
          if (node.src) notify(node.src);
        });
      };
      try {
        new PerformanceObserver(list => list.getEntries().forEach(entry => notify(entry.name)))
          .observe({entryTypes:['resource']});
      } catch (_) {}
      try {
        new MutationObserver(scan).observe(document.documentElement,
          {childList:true,subtree:true,attributes:true,attributeFilter:['src']});
      } catch (_) {}
      scan();
    })();
    """#

    /// 统一重建用户脚本，确保 makeUIView 复用、新建与 updateUIView 使用同一清单。
    /// 消息处理器和 WKContentRuleList 不属于 user scripts，不在这里改动。
    private func installUserScripts(
        in contentController: WKUserContentController,
        coordinator: Coordinator,
        desktopMode: Bool,
        showConsole: Bool,
        cosmeticForce: Bool = false
    ) {
        contentController.removeAllUserScripts()
        contentController.addUserScript(WKUserScript(source: Self.nativeMediaScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        // window.open 补丁只服务于「弹窗拦截」：没开拦截时不碰页面的 window.open，
        // 否则站点拿到的是假窗口，播放器/跳转会被静默吞掉。
        if isPopupBlockingEnabled {
            contentController.addUserScript(WKUserScript(source: Self.newTabScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        }
        // dplayer 站点交给它自己的布局：强制改成底边通栏（column + order）会把控制条
        // 挤出视频区域，看起来就是「控件在、点不到」。这里只保留播放快照做验证。
        contentController.addUserScript(WKUserScript(source: Self.playingProbeScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        // 站点自己的选集网格上标出「上次看到哪集」，省得每次翻半天。
        contentController.addUserScript(WKUserScript(
            source: WatchedEpisodeMarker.script(),
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: false
        ))
        if isSniffingEnabled {
            contentController.addUserScript(WKUserScript(source: Self.sniffingScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        }
        if isVideoSniffingEnabled {
            contentController.addUserScript(WKUserScript(source: Self.videoSniffingScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        }
        contentController.addUserScript(WKUserScript(
            source: Self.desktopViewportScript(enabled: desktopMode),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        // 网页控制台只在开关打开的标签上注入；documentEnd 才拿得到完整的 DOM。
        // 只注主框架：eruda 在 iframe 里跑会把悬浮球塞进小窗，反而碍事。
        if showConsole {
            contentController.addUserScript(WKUserScript(
                source: Self.erudaBootstrap,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true
            ))
        }

        // 元素隐藏（含点选保存的规则）独立于「广告拦截」总开关：手动隐藏是用户的显式操作，
        // 不该因为总开关关着就静默失效（默认安装后总开关就是关的）。
        coordinator.appliedCosmeticVersion = -1
        installCosmeticRules(in: contentController, coordinator: coordinator, force: cosmeticForce)
    }

    private func installCosmeticRules(in contentController: WKUserContentController, coordinator: Coordinator, force: Bool = false) {
        guard force || coordinator.appliedCosmeticVersion != adRuleEngine.ruleVersion else { return }
        coordinator.appliedCosmeticVersion = adRuleEngine.ruleVersion
        guard let source = adRuleEngine.cosmeticScript() else { return }
        contentController.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false))
    }

    /// 安装内容拦截器，返回 true 表示这次真的换了规则组（调用方据此决定要不要重载页面）。
    @discardableResult
    private func installContentRules(in contentController: WKUserContentController, coordinator: Coordinator, force: Bool = false) -> Bool {
        guard isAdRedirectBlockingEnabled else {
            contentController.removeAllContentRuleLists()
            coordinator.appliedRuleVersion = -1
            return false
        }
        // 引擎还在解析/编译时先用导航层域名匹配兜底，编译完成后再补齐内容拦截器。
        let version = adRuleEngine.compiledVersion
        guard version >= 0 else { return false }
        guard force || coordinator.appliedRuleVersion != version else { return false }
        coordinator.appliedRuleVersion = version
        adRuleEngine.applyRules(to: contentController)
        return adRuleEngine.hasRuleLists
    }

    /// 规则组换过之后：规则已经装进 WebView，这里只决定要不要立刻重载当前页面。
    /// 页面正在播放媒体（视频/音频未暂停），或者焦点在输入框且已经打了字时不动它——
    /// 重载会把播放打断、把用户正在输的内容清掉；规则对后续导航有效，下次打开页面自然就带上了。
    /// 首次安装规则、空白页或起始页照旧立即生效。
    /// - Parameter expectedURL: 期望重载的地址。延迟执行时必须传发起时的地址，
    ///   这样期间用户换了页面就不会拿旧判断去重载新页面。
    private func reloadAfterRulesChangedIfIdle(_ webView: WKWebView, expectedURL: URL? = nil) {
        guard let target = expectedURL ?? webView.url else { return }
        guard webView.url == target else { return }
        // 只要有一个媒体元素没暂停就算「在播」：缓冲区 readyState 低也算，宁可少刷新一次，
        // 也不要把正在缓冲/播放的视频打断。输入框有内容说明用户正在打字，同样算忙。
        let script = """
        (function () {
          var nodes = document.querySelectorAll('video,audio');
          for (var i = 0; i < nodes.length; i++) {
            var media = nodes[i];
            if (!media.paused && !media.ended) return 'playing';
          }
          var active = document.activeElement;
          if (active) {
            var tag = (active.tagName || '').toLowerCase();
            if (tag === 'input' || tag === 'textarea' || active.isContentEditable) {
              var value = active.isContentEditable ? (active.textContent || '') : (active.value || '');
              if (value.length > 0) return 'typing';
            }
          }
          return '';
        })();
        """
        webView.evaluateJavaScript(script) { [weak webView] result, error in
            guard let webView else { return }
            // 这段时间里页面已经换了，就别再拿旧判断去重载新页面。
            guard webView.url == target else {
                AppDiagnostics.shared.log("ADBLOCK", "规则已更新，页面已变化，放弃本次刷新（规则下次导航生效）")
                return
            }
            // 页面正在加载时也不插一脚：这次加载完成后本来就带着新规则。
            guard !webView.isLoading else {
                AppDiagnostics.shared.log("ADBLOCK", "规则已更新，页面正在加载，放弃本次刷新（规则下次导航生效）")
                return
            }
            if let error {
                // 读不到播放状态就不知道会不会打断播放，宁可不刷新：规则已经装好，下次导航自然生效。
                AppDiagnostics.shared.log("ADBLOCK", "读取播放状态失败，跳过本次强制刷新，等下次导航生效：\(error.localizedDescription)")
                return
            }
            let reason = (result as? String) ?? ""
            if reason == "playing" {
                AppDiagnostics.shared.log("ADBLOCK", "规则已更新，页面正在播放媒体，跳过强制刷新，规则下次导航生效")
            } else if reason == "typing" {
                AppDiagnostics.shared.log("ADBLOCK", "规则已更新，用户正在输入，跳过强制刷新，规则下次导航生效")
            } else {
                // 冷启动首屏：元素规则装好的时间点落在首条导航之后，
                // 页面这时通常刚响应完，补重载等于把白屏翻倍再闪一下。留给下次导航生效。
                let sinceLaunch = Date().timeIntervalSince(controller.launchedAt)
                if sinceLaunch < 10 {
                    if !controller.loggedColdStartSkip {
                        controller.loggedColdStartSkip = true
                        AppDiagnostics.shared.log(
                            "ADBLOCK",
                            "冷启动首屏（启动后 \(String(format: "%.1f", sinceLaunch)) 秒），跳过补重载，规则下次导航生效 url=\(AppDiagnostics.safeURL(target))"
                        )
                    }
                    return
                }
                let key = target.absoluteString
                if controller.lastRuleReloadKey == key,
                   Date().timeIntervalSince(controller.lastRuleReloadAt) < 6 {
                    AppDiagnostics.shared.log("ADBLOCK", "规则已更新，6 秒内已刷新过同一地址，跳过本次（规则下次导航生效）")
                    return
                }
                controller.lastRuleReloadKey = key
                controller.lastRuleReloadAt = Date()
                // 走控制器正式入口：这样这条重载会登记导航身份，看门狗 / 自动重试 / 失败卡片才跟得上。
                // webView 已经不是当前在用的那个（切标签过程中）就不动，避免把别的页面刷掉。
                guard self.controller.webView === webView else {
                    AppDiagnostics.shared.log("ADBLOCK", "规则已更新，但页面已换绑，放弃本次刷新（规则下次导航生效）")
                    return
                }
                AppDiagnostics.shared.log("ADBLOCK", "规则已更新，重载当前页面让规则立即生效")
                self.controller.reload()
            }
        }
    }

    /// 元素规则变化后的重载：先合并同一轮规则更新里的连续多次变化，再交给 idle 判断。
    /// 订阅更新会连续调用好几次 rebuildMerged()，每次都重载一次会把正在看的页面刷成白板。
    /// 元素规则变化：直接在当前页面热更新样式，不再重载整页。
    /// 隐藏规则本质是一段 CSS，重载只会白屏一次、把滚动位置和正在看的内容丢掉；
    /// 脚本改成幂等更新以后，重跑一遍就能换掉旧规则，删规则也会让元素重新显示。
    private func scheduleCosmeticReload(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.pendingCosmeticReload?.cancel()
        // 发起时就把目标地址定死：延迟期间用户换了页面，这次更新直接作废。
        guard let target = webView.url else { return }
        let item = DispatchWorkItem { [weak webView, weak coordinator] in
            guard let webView = webView, let coordinator = coordinator else { return }
            guard webView.url == target else {
                AppDiagnostics.shared.log("ADBLOCK", "元素规则已更新，页面已变化，跳过本次热更新")
                return
            }
            guard coordinator.controller.webView === webView else {
                AppDiagnostics.shared.log("ADBLOCK", "元素规则已更新，但页面已换绑，跳过本次热更新")
                return
            }
            coordinator.applyCosmeticRulesNow(in: webView)
        }
        coordinator.pendingCosmeticReload = item
        // 0.5 秒窗口：同一轮更新里挨着来的几次版本变化合并成一次。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: item)
    }

    func makeCoordinator() -> Coordinator {
        if let existing = controller.retainedCoordinator as? Coordinator {
            existing.onCapture = onCapture
            existing.onAddressChange = onAddressChange
            existing.onNewTab = onNewTab
            existing.onAdPicker = onAdPicker
            existing.onFileDownload = onFileDownload
            existing.tabAddress = address
            return existing
        }
        let coordinator = Coordinator(
            controller: controller,
            adRuleEngine: adRuleEngine,
            onCapture: onCapture,
            onAddressChange: onAddressChange,
            onNewTab: onNewTab,
            onAdPicker: onAdPicker,
            onFileDownload: onFileDownload,
            isSniffingEnabled: isSniffingEnabled,
            isVideoSniffingEnabled: isVideoSniffingEnabled,
            isAdRedirectBlockingEnabled: isAdRedirectBlockingEnabled,
            isPopupBlockingEnabled: isPopupBlockingEnabled
        )
        coordinator.isDesktopMode = isDesktopMode
        coordinator.stripMobilePrefix = stripMobilePrefix
        coordinator.zoomLevel = zoomLevel
        coordinator.tabAddress = address
        controller.retainedCoordinator = coordinator
        return coordinator
    }

    func makeUIView(context: Context) -> WKWebView {
        if let existing = controller.webView {
            let settingsChanged =
                context.coordinator.isDesktopMode != isDesktopMode ||
                context.coordinator.stripMobilePrefix != stripMobilePrefix ||
                context.coordinator.isSniffingEnabled != isSniffingEnabled ||
                context.coordinator.isVideoSniffingEnabled != isVideoSniffingEnabled ||
                context.coordinator.isAdRedirectBlockingEnabled != isAdRedirectBlockingEnabled ||
                context.coordinator.appliedUserAgent != Self.resolvedUserAgent(mode: userAgentMode, custom: customUserAgent, desktopMode: isDesktopMode) ||
                context.coordinator.appliedRuleVersion != adRuleEngine.compiledVersion
            existing.navigationDelegate = context.coordinator
            existing.uiDelegate = context.coordinator
            controller.observeProgress(of: existing)
            existing.customUserAgent = Self.resolvedUserAgent(mode: userAgentMode, custom: customUserAgent, desktopMode: isDesktopMode)
            context.coordinator.appliedUserAgent = existing.customUserAgent
            context.coordinator.isDesktopMode = isDesktopMode
            context.coordinator.stripMobilePrefix = stripMobilePrefix
            context.coordinator.zoomLevel = zoomLevel
            existing.evaluateJavaScript("document.documentElement.style.zoom = '\(zoomLevel)'", completionHandler: nil)
            context.coordinator.isSniffingEnabled = isSniffingEnabled
            context.coordinator.isVideoSniffingEnabled = isVideoSniffingEnabled
            context.coordinator.isAdRedirectBlockingEnabled = isAdRedirectBlockingEnabled
            context.coordinator.isPopupBlockingEnabled = isPopupBlockingEnabled
            let contentController = existing.configuration.userContentController
            let effectiveDesktop = Self.effectiveDesktopLayout(mode: userAgentMode, custom: customUserAgent, desktopMode: isDesktopMode)
            context.coordinator.effectiveDesktopLayout = effectiveDesktop
            installUserScripts(
                in: contentController,
                coordinator: context.coordinator,
                desktopMode: effectiveDesktop,
                showConsole: showConsole
            )
            installContentRules(in: contentController, coordinator: context.coordinator)
            context.coordinator.webView = existing
            context.coordinator.attachFullscreenRecovery(to: existing)
            if settingsChanged, existing.url != nil { existing.reload() }
            return existing
        }
        let contentController = WKUserContentController()
        let effectiveDesktop = Self.effectiveDesktopLayout(mode: userAgentMode, custom: customUserAgent, desktopMode: isDesktopMode)
        context.coordinator.effectiveDesktopLayout = effectiveDesktop
        installUserScripts(
            in: contentController,
            coordinator: context.coordinator,
            desktopMode: effectiveDesktop,
            showConsole: showConsole,
            cosmeticForce: true
        )
        contentController.add(WeakScriptMessageHandler(context.coordinator), name: "hls")
        contentController.add(WeakScriptMessageHandler(context.coordinator), name: "video")
        contentController.add(WeakScriptMessageHandler(context.coordinator), name: "newTab")
        contentController.add(WeakScriptMessageHandler(context.coordinator), name: "adPicker")
        contentController.add(WeakScriptMessageHandler(context.coordinator), name: "pageProbe")
        installContentRules(in: contentController, coordinator: context.coordinator, force: true)

        let configuration = WKWebViewConfiguration()
        configuration.userContentController = contentController
        // 默认内容模式跟着标签的桌面版设置走：逐次导航的 preferences 只覆盖那一次导航，
        // 创建时先对齐，reload / 复用文档这类导航也不会退回移动布局。
        configuration.defaultWebpagePreferences.preferredContentMode =
            Self.effectiveDesktopLayout(mode: userAgentMode, custom: customUserAgent, desktopMode: isDesktopMode) ? .desktop : .recommended
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        // Keep media inside the page: website controls and player remain in charge.
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsAirPlayForMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = .all

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.customUserAgent = Self.resolvedUserAgent(mode: userAgentMode, custom: customUserAgent, desktopMode: isDesktopMode)
        context.coordinator.appliedUserAgent = webView.customUserAgent
        context.coordinator.isDesktopMode = isDesktopMode
        context.coordinator.stripMobilePrefix = stripMobilePrefix
        context.coordinator.zoomLevel = zoomLevel
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsLinkPreview = true
        let refreshControl = UIRefreshControl()
        refreshControl.addTarget(context.coordinator, action: #selector(Coordinator.refreshPage), for: .valueChanged)
        webView.scrollView.refreshControl = refreshControl

        context.coordinator.webView = webView
        controller.webViewDidAttach(webView)
        controller.observeProgress(of: webView)

        // Initial navigation occurs once: 优先用新标签排队的目标地址，
        // 否则回落到标签保存的地址（后台标签切回来时恢复页面）。
        if let pending = controller.takePendingNavigation() {
            controller.load(pending)
        } else if let url = URL(string: address), let scheme = url.scheme, ["http", "https"].contains(scheme), url.host != nil {
            controller.load(url)
        }
        context.coordinator.attachFullscreenRecovery(to: webView)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.onCapture = onCapture
        context.coordinator.onAddressChange = onAddressChange
        context.coordinator.onNewTab = onNewTab
        context.coordinator.onAdPicker = onAdPicker
        context.coordinator.tabAddress = address

        let adBlockToggled = context.coordinator.isAdRedirectBlockingEnabled != isAdRedirectBlockingEnabled
        context.coordinator.isAdRedirectBlockingEnabled = isAdRedirectBlockingEnabled
        context.coordinator.isPopupBlockingEnabled = isPopupBlockingEnabled

        let cosmeticRulesChanged =
            context.coordinator.appliedCosmeticVersion != adRuleEngine.ruleVersion
        let desktopModeChanged = context.coordinator.isDesktopMode != isDesktopMode
        let resolvedUserAgent = Self.resolvedUserAgent(mode: userAgentMode, custom: customUserAgent, desktopMode: isDesktopMode)
        let userAgentChanged = context.coordinator.appliedUserAgent != resolvedUserAgent
        let effectiveDesktop = Self.effectiveDesktopLayout(mode: userAgentMode, custom: customUserAgent, desktopMode: isDesktopMode)
        let effectiveDesktopChanged = context.coordinator.effectiveDesktopLayout != effectiveDesktop
        let stripPrefixChanged = context.coordinator.stripMobilePrefix != stripMobilePrefix
        let sniffingChanged = context.coordinator.isSniffingEnabled != isSniffingEnabled
        let videoSniffingChanged = context.coordinator.isVideoSniffingEnabled != isVideoSniffingEnabled

        // 先同步 Coordinator 状态：正式导航和导航回调都读取这个模式。
        if desktopModeChanged || userAgentChanged {
            context.coordinator.isDesktopMode = isDesktopMode
            context.coordinator.appliedUserAgent = resolvedUserAgent
            context.coordinator.effectiveDesktopLayout = effectiveDesktop
            webView.customUserAgent = resolvedUserAgent
            webView.configuration.defaultWebpagePreferences.preferredContentMode = effectiveDesktop ? .desktop : .recommended
            AppDiagnostics.shared.log(
                "DESKTOP",
                "浏览器标识切换 desktopMode=\(isDesktopMode) mode=\(userAgentMode) UA=\(Self.userAgentLabel(mode: userAgentMode, resolved: resolvedUserAgent)) url=\(AppDiagnostics.safeURL(webView.url))"
            )
        }
        if stripPrefixChanged {
            context.coordinator.stripMobilePrefix = stripMobilePrefix
        }
        if context.coordinator.zoomLevel != zoomLevel {
            context.coordinator.zoomLevel = zoomLevel
            webView.evaluateJavaScript("document.documentElement.style.zoom = '\(zoomLevel)'", completionHandler: nil)
        }
        let consoleChanged = context.coordinator.isConsoleEnabled != showConsole
        if consoleChanged {
            context.coordinator.isConsoleEnabled = showConsole
            // 不等下一次导航，当前页立刻生效：开→注入 eruda 并初始化，关→销毁悬浮球。
            // 幂等标记在脚本里，重复注入不会叠出第二个控制台。
            webView.evaluateJavaScript(showConsole ? Self.erudaBootstrap : Self.erudaTeardown, completionHandler: nil)
            AppDiagnostics.shared.log(
                "CONSOLE",
                "网页控制台 \(showConsole ? "开启" : "关闭") url=\(AppDiagnostics.safeURL(webView.url))"
            )
        }
        if controller.webView !== webView {
            controller.webViewDidAttach(webView)
            context.coordinator.webView = webView
        }

        let needsScriptRebuild = desktopModeChanged || userAgentChanged || effectiveDesktopChanged ||
            sniffingChanged || videoSniffingChanged ||
            cosmeticRulesChanged || adBlockToggled || consoleChanged
        if needsScriptRebuild {
            context.coordinator.isSniffingEnabled = isSniffingEnabled
            context.coordinator.isVideoSniffingEnabled = isVideoSniffingEnabled
            installUserScripts(
                in: webView.configuration.userContentController,
                coordinator: context.coordinator,
                desktopMode: effectiveDesktop,
                showConsole: showConsole
            )
            AppDiagnostics.shared.log(
                "SNIFF",
                "脚本更新 HLS=\(isSniffingEnabled) 普通视频=\(isVideoSniffingEnabled) 元素规则变化=\(cosmeticRulesChanged) 桌面视口=\(effectiveDesktop)"
            )
        }

        // 内容规则与用户脚本分开管理；这里只安装规则，不在此处单独触发重载。
        let contentRulesInstalled = installContentRules(
            in: webView.configuration.userContentController,
            coordinator: context.coordinator
        )

        // 每轮 updateUIView 只选一个重载动作。makeUIView 复用分支的 existing.reload()
        // 是另一个生命周期入口，保留原行为，不宣称全局只有一次重载。
        if desktopModeChanged || userAgentChanged,
           let url = webView.url,
           ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            let request = URLRequest(url: url, cachePolicy: .useProtocolCachePolicy, timeoutInterval: 20)
            DispatchQueue.main.async {
                // force：地址没变也要重发。页面可能还卡在上一条加载里（isLoading 为真），
                // 走普通入口会被「忽略重复导航」挡掉，桌面模式看起来像没生效。
                controller.load(request, force: true)
            }
        } else if contentRulesInstalled {
            reloadAfterRulesChangedIfIdle(webView)
        } else if cosmeticRulesChanged {
            scheduleCosmeticReload(webView, coordinator: context.coordinator)
        } else if sniffingChanged || videoSniffingChanged ||
                    (adBlockToggled && !isAdRedirectBlockingEnabled) {
            if webView.url != nil { webView.reload() }
        }
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        // Keep inactive tab WebViews and their navigation state alive.
        // 只撤掉这一页的看门狗：切走的标签不该在后台悄悄断开连接再重发请求。
        coordinator.controller.suspendNavigationTimers()
        coordinator.detachFullscreenRecovery()
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        let controller: BrowserController
        let adRuleEngine: AdRuleEngine
        weak var webView: WKWebView?
        var onCapture: (URL, [HTTPCookie], Bool) -> Void
        var onAddressChange: (String) -> Void
        var onNewTab: (URL?) -> Void
        var onAdPicker: (String, String?, Int) -> Void
        var onFileDownload: (BrowserFileDownload) -> Void
        var isSniffingEnabled: Bool
        var isVideoSniffingEnabled: Bool
        var isAdRedirectBlockingEnabled: Bool
        var isPopupBlockingEnabled: Bool
        var appliedRuleVersion = -1
        var appliedCosmeticVersion = -1
        var isDesktopMode = false
        /// 上一轮真正设到 WebView 上的 UA：用来判断浏览器标识是否变了，变了要重载。
        var appliedUserAgent: String?
        /// 导航回调里要用的内容模式：浏览器标识选了 PC 串时也算桌面布局。
        var effectiveDesktopLayout = false
        var stripMobilePrefix = false
        var zoomLevel: Double = 1
        /// 网页控制台是否已在这个标签上生效：只在值真正变化时注入 / 销毁，避免每轮刷新都跑一遍。
        var isConsoleEnabled = false
        /// 标签自己记的地址（地址栏 / 标签列表里那一份），只用于诊断日志：
        /// WKWebView.url 在起始页空白文档上就是 nil，靠它区分「空白页」和「有页面但地址丢了」。
        var tabAddress = ""
        /// 元素规则变化后待执行的那次重载，连续的版本变化只保留最后一个。
        var pendingCosmeticReload: DispatchWorkItem?
        /// 只重跑 cosmetic 脚本，不重新导航。放在 Coordinator 里是因为它要读
        /// 本协调器上的 appliedCosmeticVersion 和规则引擎。
        func applyCosmeticRulesNow(in webView: WKWebView) {
            guard let source = adRuleEngine.cosmeticScript() else { return }
            // 记成已应用，避免同一版本再走一遍 updateUIView 的补注入。
            appliedCosmeticVersion = adRuleEngine.ruleVersion
            webView.evaluateJavaScript(source) { _, error in
                if let error {
                    AppDiagnostics.shared.log("ADBLOCK", "元素规则热更新失败，将在下次导航生效：\(error.localizedDescription)")
                } else {
                    AppDiagnostics.shared.log("ADBLOCK", "元素规则已热更新，未重载页面")
                }
            }
        }
        /// 上一次因为元素规则变化真正重载页面时间，用来压住连刷。
        var lastCosmeticReloadAt: Date?
        /// 最近一次主框架导航的 Referer：响应阶段拿不到导航动作，转下载时用它当来源页。
        private var pendingMainFrameReferer: URL?

        init(
            controller: BrowserController,
            adRuleEngine: AdRuleEngine,
            onCapture: @escaping (URL, [HTTPCookie], Bool) -> Void,
            onAddressChange: @escaping (String) -> Void,
            onNewTab: @escaping (URL?) -> Void,
            onAdPicker: @escaping (String, String?, Int) -> Void,
            onFileDownload: @escaping (BrowserFileDownload) -> Void,
            isSniffingEnabled: Bool,
            isVideoSniffingEnabled: Bool,
            isAdRedirectBlockingEnabled: Bool,
            isPopupBlockingEnabled: Bool
        ) {
            self.controller = controller
            self.adRuleEngine = adRuleEngine
            self.onCapture = onCapture
            self.onAddressChange = onAddressChange
            self.onNewTab = onNewTab
            self.onAdPicker = onAdPicker
            self.onFileDownload = onFileDownload
            self.isSniffingEnabled = isSniffingEnabled
            self.isVideoSniffingEnabled = isVideoSniffingEnabled
            self.isAdRedirectBlockingEnabled = isAdRedirectBlockingEnabled
            self.isPopupBlockingEnabled = isPopupBlockingEnabled
        }

        /// 从 Android 风格的 intent: 链接里拆出真正的网页地址。
        /// 形如 intent:https://host/path#Intent;scheme=https;package=xxx;end，可能带百分号编码。
        private static func intentTarget(_ url: URL) -> URL? {
            var raw = url.absoluteString
            if let hash = raw.range(of: "#Intent;") {
                raw = String(raw[raw.startIndex..<hash.lowerBound])
            }
            if raw.lowercased().hasPrefix("intent:") {
                raw = String(raw.dropFirst("intent:".count))
            }
            if let decoded = raw.removingPercentEncoding {
                raw = decoded
            }
            guard let target = URL(string: raw),
                  let scheme = target.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else { return nil }
            return target
        }

        /// 粗粒度同站判断：末尾两段标签相同就算同一个站（a.b.com 与 b.com 算同站）。
        private static func sameSite(_ lhs: String, _ rhs: String) -> Bool {
            func base(_ host: String) -> String {
                let parts = host.lowercased().split(separator: ".")
                guard parts.count >= 2 else { return host.lowercased() }
                return parts.suffix(2).joined(separator: ".")
            }
            return base(lhs) == base(rhs)
        }

        private func isBlockedAdDomain(_ host: String) -> Bool {
            adRuleEngine.isBlocked(host: host)
        }

        private func isHLSPlaylistURL(_ url: URL) -> Bool {
            url.pathExtension.lowercased() == "m3u8"
        }

        private func isHLSPlaylistMIME(_ mime: String) -> Bool {
            let value = mime.lowercased().split(separator: ";", maxSplits: 1).first.map(String.init) ?? mime.lowercased()
            return ["application/vnd.apple.mpegurl", "application/x-mpegurl", "audio/mpegurl", "audio/x-mpegurl"].contains(value)
        }

        private func shouldBlock(
            _ url: URL,
            isNewWindow: Bool,
            isMainFrame: Bool,
            isUserInitiated: Bool,
            isLinkTap: Bool
        ) -> Bool {
            // 手指点在链接上（.linkActivated）是明确的用户意图，不该按弹窗处理。
            if isNewWindow && isPopupBlockingEnabled && !isLinkTap {
                AppDiagnostics.shared.log("ADBLOCK", "已拦截弹窗 url=\(AppDiagnostics.safeURL(url))")
                return true
            }
            // 主框架的广告域名拦截：地址栏输入、主页按钮、新标签、页面里手点的链接都算用户要去；
            // 只剩脚本自己跳转（跳转链、location 赋值）继续按规则拦。
            // 站内跳转（同一个站点，含不带 www 的写法）一律不拦：广告库里常有整站被收录的域名，
            // 一旦当前页本身就是那个域名，站内每次脚本跳转都会被拦，表现就是「点哪里都没反应」。
            if isMainFrame, let host = url.host, let current = controller.webView?.url?.host,
               Self.sameSite(current, host) {
                return false
            }
            if isMainFrame, isAdRedirectBlockingEnabled, let host = url.host,
               isBlockedAdDomain(host), !controller.isHostAllowed(host) {
                if isUserInitiated || isLinkTap {
                    AppDiagnostics.shared.log("ADBLOCK", "用户主动导航命中广告规则，放行 host=\(host)")
                    return false
                }
                // 拦了必须让用户知道，不然页面看起来就是「点了没反应」。
                controller.noteBlockedNavigation(url)
                AppDiagnostics.shared.log("ADBLOCK", "已拦截广告域名跳转 host=\(host) url=\(AppDiagnostics.safeURL(url))")
                return true
            }
            return false
        }

        private func capture(_ url: URL, isDirectVideo: Bool) {
            AppDiagnostics.shared.log("SNIFF", "捕获\(isDirectVideo ? "普通视频" : "HLS")候选 url=\(AppDiagnostics.safeURL(url))")
            guard let webView else {
                onCapture(url, [], isDirectVideo)
                return
            }
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
                DispatchQueue.main.async { self?.onCapture(url, cookies, isDirectVideo) }
            }
        }

        @objc func refreshPage() {
            controller.reload()
            webView?.scrollView.refreshControl?.endRefreshing()
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            if message.name == "adPicker",
               let body = message.body as? [String: Any],
               let action = body["action"] as? String {
                onAdPicker(action, body["selector"] as? String, body["count"] as? Int ?? 0)
                return
            }
            if message.name == "pageProbe" {
                AppDiagnostics.shared.log(
                    "PLAYING",
                    "网页播放快照 \(message.body as? String ?? "<nil>")",
                    deduplicateFor: 0
                )
                return
            }
            if message.name == "newTab" {
                // 只认主框架的请求：iframe 里的广告最容易靠 window.open 偷偷开标签。
                guard message.frameInfo.isMainFrame else { return }
                guard let value = message.body as? String, let url = URL(string: value),
                      ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { return }
                if isPopupBlockingEnabled {
                    AppDiagnostics.shared.log("ADBLOCK", "已拦截 window.open 弹窗 url=\(AppDiagnostics.safeURL(url))")
                    return
                }
                AppDiagnostics.shared.log("TAB", "window.open 已转入应用标签 url=\(AppDiagnostics.safeURL(url))")
                onNewTab(url)
                return
            }
            guard ["hls", "video"].contains(message.name),
                  let value = message.body as? String,
                  let url = URL(string: value) else { return }
            capture(url, isDirectVideo: message.name == "video")
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            preferences: WKWebpagePreferences,
            decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
        ) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel, preferences)
                return
            }
            // 有些站点（尤其 AList 的下载按钮）会给 Android 用的 intent: 链接，
            // WebKit 直接报 -1002 不支持的URL，整页还会被错误卡片盖住。
            // 这里把里面真正的 http(s) 地址拆出来直接打开，其它非网页协议静默忽略。
            if let scheme = url.scheme?.lowercased(), scheme == "intent" {
                if let target = Self.intentTarget(url) {
                    AppDiagnostics.shared.log("NAV", "intent 链接已转成网页地址 url=\(AppDiagnostics.safeURL(target))")
                    controller.load(target)
                } else {
                    AppDiagnostics.shared.log("NAV", "忽略无法解析的 intent 链接")
                }
                decisionHandler(.cancel, preferences)
                return
            }
            if let scheme = url.scheme?.lowercased(),
               !["http", "https", "file", "about", "data", "blob"].contains(scheme) {
                AppDiagnostics.shared.log("NAV", "忽略不支持的链接协议 \(scheme)")
                decisionHandler(.cancel, preferences)
                return
            }
            let isNewWindow = navigationAction.targetFrame == nil
            let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
            // 桌面版只换主文档的内容模式：iframe 一律保持默认，免得第三方卡片被撑成桌面布局。
            // 每次导航都要重新给一次，刷新 / 前进后退 / 地址栏输入才会都按当前标签的设置走。
            if isMainFrame {
                preferences.preferredContentMode = effectiveDesktopLayout ? .desktop : .recommended
            }
            if isMainFrame {
                // 记下发起这次主框架导航的页面，响应阶段转下载时当 Referer 用
                // （重定向链到 zip 时 webView.url 已经是 zip 了，不能拿它当来源）。
                pendingMainFrameReferer = navigationAction.request.value(forHTTPHeaderField: "Referer").flatMap { URL(string: $0) }
                    ?? controller.webView?.url
            }
            if isSniffingEnabled, isMainFrame, isHLSPlaylistURL(url) {
                // Sniffing is observational: never cancel a page's own HLS navigation.
                AppDiagnostics.shared.log("SNIFF", "捕获 HLS 主文档导航（保持网页原生播放） url=\(AppDiagnostics.safeURL(url))")
                capture(url, isDirectVideo: false)
            }
            if isVideoSniffingEnabled, isMainFrame,
               ["mp4", "m4v", "mov", "webm", "mkv", "avi"].contains(url.pathExtension.lowercased()) {
                capture(url, isDirectVideo: true)
            }
            // 只放行应用自己发起的那次导航（地址栏输入、主页按钮、新标签打开），且只放行一次。
            // 只在主框架、非新窗口时消费标记：子框架导航不该吃掉额度；新窗口会被弹窗规则先拦，
            // 让它先消费标记只会白白浪费这一次放行。
            // 页面内点广告链接、历史导航、刷新、脚本跳转一律照旧走广告规则。
            // 手指点在链接上（linkActivated）本身就是用户主动，不该被当成页面脚本跳转拦掉：
            // 以前只认应用自己发起的导航，结果点视频链接时只要目标域名在广告库里就被静默 cancel，
            // 页面上看起来就是「点了没反应」。
            // 决策阶段先确认这次主框架导航是不是 App 自己发起的那条：WebKit 在这里不给
            // WKNavigation，只能用「一次性标记 + 地址匹配」，而且无论匹配与否都当场消费，
            // 避免标记残留到后面某次同地址的网页导航上。
            let isProgrammatic = isMainFrame && !isNewWindow
                && controller.consumePendingProgrammaticNavigation(url)
            if isMainFrame, !isNewWindow, !isProgrammatic {
                // 网页自主的主框架导航已经发生：上一条导航排队中的自动重试没有意义了。
                // 只撤排队任务，不动身份 token、不动重试额度、不动看门狗（新导航还没起）。
                controller.cancelPendingAutoRetryForNewNavigation()
                controller.discardStaleUserInitiatedAllowance(decisionURL: url)
            }
            let isLinkTap = navigationAction.navigationType == .linkActivated
            let isUserInitiated = (!isNewWindow && isMainFrame && controller.consumeUserInitiated(url)) || isLinkTap
            if shouldBlock(
                url,
                isNewWindow: isNewWindow,
                isMainFrame: isMainFrame,
                isUserInitiated: isUserInitiated,
                isLinkTap: isLinkTap
            ) {
                decisionHandler(.cancel, preferences)
                return
            }
            // 地址改写只能换 host。方法 / 请求体能不能跟着走，决定这次能不能改写。
            let requestMethod = (navigationAction.request.httpMethod ?? "GET").uppercased()
            let isIdempotentRequest = requestMethod == "GET" || requestMethod == "HEAD"
            // 当前窗口是把整条请求重新发一次：非幂等请求只要 body 是现成的（不是流式），也能一起带过去。
            let canRewriteInCurrentTab = isIdempotentRequest
                || (navigationAction.request.httpBody != nil && navigationAction.request.httpBodyStream == nil)
            if isMainFrame, effectiveDesktopLayout, stripMobilePrefix,
               let host = url.host?.lowercased(), host.hasPrefix("m."),
               var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                components.host = String(host.dropFirst(2))
                // 新窗口路径只接收 URL（onNewTab 承载不了方法 / 头 / 体）：
                // 非 GET/HEAD 一律不改写，宁可留在 m. 地址，也不退化成一条 GET 发出去。
                let canRewrite = isNewWindow ? isIdempotentRequest : canRewriteInCurrentTab
                if let target = components.url, canRewrite {
                    AppDiagnostics.shared.log("NAV", "桌面版移除移动站前缀：\(host) → \(target.host ?? "")")
                    if isNewWindow {
                        onNewTab(target)
                    } else {
                        // 只改 host，其余请求语义照抄（方法 / body / 头 / 缓存策略都保留），
                        // 并且仍走控制器正式入口：lastRequestedURL / requestedKey /
                        // 用户主动标记 / 看门狗与重试额度都按新地址登记一次，
                        // 失败重试也不会再回到原来的 m. 地址，更不会退化成 GET。
                        var rewritten = navigationAction.request
                        rewritten.url = target
                        controller.load(rewritten)
                    }
                    decisionHandler(.cancel, preferences)
                    return
                }
                if !canRewrite {
                    AppDiagnostics.shared.log(
                        "NAV",
                        "桌面版：该请求的方法 / 请求体无法随地址改写保留，保留原地址 method=\(requestMethod)"
                    )
                }
            }
            if isNewWindow {
                AppDiagnostics.shared.log("TAB", "网页请求在新标签打开 url=\(AppDiagnostics.safeURL(url))")
                onNewTab(url)
                decisionHandler(.cancel, preferences)
                return
            }
            // 走到这里说明这条请求真的会交给 WebKit 加载：主框架登记下来，
            // 自动重试才拿得到「真正发出过的那条请求」，而不是上一条导航残留的。
            // 拦掉的（协议不支持 / 广告规则 / m. 改写 / 新窗口）都在上面返回，iframe 也不登记，
            // 免得把主文档的请求记录顶掉。
            if isMainFrame {
                controller.noteAllowedMainFrameNavigation(navigationAction.request, isProgrammatic: isProgrammatic)
            }
            decisionHandler(.allow, preferences)
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            guard navigationAction.targetFrame == nil else { return nil }
            // 页面的 window.open / target=_blank 只有这一个入口。以前这里记一条日志就
            // return nil，请求直接消失，表现为「点了卡片没反应」。
            guard let url = navigationAction.request.url,
                  ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  url.host != nil else { return nil }
            if isPopupBlockingEnabled {
                AppDiagnostics.shared.log("NAV", "弹窗拦截：丢弃新窗口请求 url=\(AppDiagnostics.safeURL(url))")
                return nil
            }
            AppDiagnostics.shared.log("TAB", "新窗口请求转新标签 url=\(AppDiagnostics.safeURL(url))")
            onNewTab(url)
            // 这里必须返回 nil：WebKit 只接受一个用传入配置新建的 view，或拒绝。
            return nil
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationResponse: WKNavigationResponse,
            decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
        ) {
            if navigationResponse.isForMainFrame {
                let mime = navigationResponse.response.mimeType ?? "未知"
                let responseURL = navigationResponse.response.url
                controller.noteMainResponseHead()
                AppDiagnostics.shared.log("RESPONSE", "主文档响应 mime=\(mime) url=\(AppDiagnostics.safeURL(responseURL))")
                // 主文档是 zip / ipa 这类 WebKit 根本没法展示的文件：别让它渲染成一屏乱码，
                // 取消导航、交给下载队列接管。子资源不在这里判断，图片脚本样式照常走。
                if let responseURL, let reason = downloadReason(for: navigationResponse) {
                    let disposition = (navigationResponse.response as? HTTPURLResponse)?
                        .value(forHTTPHeaderField: "Content-Disposition")
                    startDownload(responseURL, reason: reason, mime: mime, in: webView, contentDisposition: disposition)
                    decisionHandler(.cancel)
                    return
                }
                if isSniffingEnabled, isHLSPlaylistMIME(mime), let responseURL {
                    AppDiagnostics.shared.log("SNIFF", "主文档响应识别为 HLS mime=\(mime)（允许网页原生处理）")
                    capture(responseURL, isDirectVideo: false)
                }
                if isVideoSniffingEnabled, ["video/mp4", "video/quicktime", "video/webm", "video/x-m4v", "video/x-msvideo", "video/x-matroska"].contains(mime.lowercased()), let responseURL {
                    capture(responseURL, isDirectVideo: true)
                }
            }
            decisionHandler(.allow)
        }

        /// 主文档要不要转下载：附件头或 WebKit 明确展示不了的 MIME 都算。
        private func downloadReason(for navigationResponse: WKNavigationResponse) -> String? {
            guard let url = navigationResponse.response.url,
                  ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
            if let http = navigationResponse.response as? HTTPURLResponse,
               let disposition = http.value(forHTTPHeaderField: "Content-Disposition")?.lowercased(),
               disposition.contains("attachment") {
                return "附件响应"
            }
            // 可正常展示的 HTML / 图片 / 视频这里全是 true，不会被误判。
            if !navigationResponse.canShowMIMEType {
                return "无法展示的类型"
            }
            return nil
        }

        private func startDownload(
            _ url: URL,
            reason: String,
            mime: String,
            in webView: WKWebView,
            contentDisposition: String?
        ) {
            // 去重交给 downloadQueue.enqueueDirect（按 sourceURL + 活跃状态判断）：
            // 用户连点两次同一个链接、或者重定向链把同一地址送来两次，都不会重复建任务。
            // 这里不再自己加时间窗拦截，免得用户真想重下时被挡住。
            let referrer = usableReferrer(pendingMainFrameReferer ?? webView.url, for: url)
            let suggestedName = Self.suggestedFileName(for: url, contentDisposition: contentDisposition)
            let isBlankTab = !controller.hasPresentedContent
            AppDiagnostics.shared.log(
                "DOWNLOAD",
                "主文档无法展示，转下载（\(reason)）mime=\(mime) referer=\(AppDiagnostics.safeURL(referrer)) 文件名=\(suggestedName) 空标签=\(isBlankTab) url=\(AppDiagnostics.safeURL(url))"
            )
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
                // 代理回调已经 return 了，这里必须自己派回主线程再交给上层弹确认框，否则回调会丢。
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.onFileDownload(
                        BrowserFileDownload(
                            url: url,
                            cookies: cookies,
                            referrer: referrer,
                            suggestedFileName: suggestedName,
                            host: url.host ?? "",
                            isBlankTab: isBlankTab,
                            controller: self.controller
                        )
                    )
                }
            }
        }

        /// 来源页只在「和下载地址不同站」时才有意义：302 之后 webView.url 已经是 CDN 自己，
        /// 再把它当 Referer 传给对方就是错的。
        private func usableReferrer(_ referrer: URL?, for url: URL) -> URL? {
            guard let referrer else { return nil }
            if referrer.host?.lowercased() == url.host?.lowercased() { return nil }
            return referrer
        }

        /// 建议文件名：Content-Disposition 的 filename* → filename → URL 的 fn 等参数 → 路径末段。
        /// 路径末段是 32 位哈希（网盘直链常见）时不拿来当名字，回落到主机名 + 扩展名。
        static func suggestedFileName(for url: URL, contentDisposition: String?) -> String {
            if let header = contentDisposition, let name = fileName(fromContentDisposition: header) {
                return name
            }
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let value = components.queryItems?.first(where: {
                   ["fn", "filename", "file", "name"].contains($0.name.lowercased())
               })?.value {
                let decoded = value.removingPercentEncoding ?? value
                if !decoded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return sanitizeFileName(decoded)
                }
            }
            let last = url.lastPathComponent
            if !last.isEmpty, !looksLikeHash(last) {
                return sanitizeFileName(last)
            }
            let ext = url.pathExtension
            let base = url.host ?? "文件下载"
            return ext.isEmpty ? base : "\(base).\(ext)"
        }

        private static func fileName(fromContentDisposition header: String) -> String? {
            // 用 header 自身做大小写不敏感查找，别拿 lowercased 的索引去切原串。
            if let range = header.range(of: "filename*=", options: .caseInsensitive) {
                let value = header[range.upperBound...].split(separator: ";", maxSplits: 1).first.map(String.init) ?? ""
                // RFC 5987：UTF-8''%E4%B8%AD.zip
                let parts = value.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
                let encoded = parts.count == 3 ? String(parts[2]) : value
                let trimmed = encoded.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
                if let decoded = trimmed.removingPercentEncoding, !decoded.isEmpty {
                    return sanitizeFileName(decoded)
                }
            }
            if let range = header.range(of: "filename=", options: .caseInsensitive) {
                let raw = header[range.upperBound...].split(separator: ";", maxSplits: 1).first.map(String.init) ?? ""
                let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
                if trimmed.isEmpty { return nil }
                let decoded = trimmed.removingPercentEncoding ?? trimmed
                return sanitizeFileName(decoded)
            }
            return nil
        }

        private static func sanitizeFileName(_ name: String) -> String {
            let cleaned = name
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: ":", with: "_")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.isEmpty ? "文件下载" : cleaned
        }

        private static func looksLikeHash(_ name: String) -> Bool {
            let base = (name as NSString).deletingPathExtension
            guard base.count >= 16 else { return false }
            return base.allSatisfy { $0.isHexDigit }
        }

        /// 导航提交/完成后补同步当前文档模式，主要覆盖 bfcache 恢复；不保证早于页面内联脚本。
        func syncViewportScriptMode(_ webView: WKWebView) {
            guard controller.webView === webView else { return }
            let enabled = effectiveDesktopLayout ? "true" : "false"
            webView.evaluateJavaScript(
                "window.__dsViewport && window.__dsViewport.setEnabled(\(enabled));",
                completionHandler: nil
            )
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            viewportDiagnosticGeneration += 1
            controller.markProvisionalStart(webView, navigation: navigation)
            controller.update(webView)
        }

        func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
            controller.noteServerRedirect(webView, navigation: navigation)
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            controller.recordStage("页面开始呈现", view: webView)
            controller.markContentPresented()
            controller.update(webView)
            syncViewportScriptMode(webView)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            controller.navigationFinished(webView, navigation: navigation)
            syncViewportScriptMode(webView)
            logViewportDiagnostics(webView, url: webView.url)
            webView.evaluateJavaScript("document.documentElement.style.zoom = '\(zoomLevel)'", completionHandler: nil)
            scheduleOverflowInspection(webView)
            if let url = webView.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                onAddressChange(url.absoluteString)
                // 回到页面时用最新播放历史重画一次「上次看到哪集」，
                // 站点是单页应用、返回时不一定重新加载，只在注入时跑一次会显示旧状态。
                webView.evaluateJavaScript(WatchedEpisodeMarker.script(), completionHandler: nil)
            }
        }

        /// iOS 上 <video> 走的是原生全屏播放器，退出后页面并不一定收到尺寸变化：
        /// xgplayer / dplayer 这类自定义控件层常把全屏时的尺寸或 pointer-events 留着，
        /// 表现出来就是「画面还在，按钮点不动」。这里在主窗口重新成为 key 时补一次
        /// resize 与缩放重置，让播放器自己重算布局，并把页面当时的状态写进日志。
        private var mainWindowObserver: NSObjectProtocol?

        func attachFullscreenRecovery(to webView: WKWebView) {
            guard mainWindowObserver == nil else { return }
            mainWindowObserver = NotificationCenter.default.addObserver(
                forName: UIWindow.didBecomeKeyNotification,
                object: nil,
                queue: .main
            ) { [weak self, weak webView] _ in
                guard let self, let webView else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self, weak webView] in
                    guard let self, let webView, self.controller.webView === webView else { return }
                    self.recoverFromFullscreen(webView)
                }
            }
        }

        func detachFullscreenRecovery() {
            if let observer = mainWindowObserver {
                NotificationCenter.default.removeObserver(observer)
            }
            mainWindowObserver = nil
        }

        private func recoverFromFullscreen(_ webView: WKWebView) {
            let base = zoomLevel
            let js = """
            (function () {
              try {
                var doc = document.documentElement;
                var state = {
                  fullscreen: document.fullscreenElement ? 'element'
                    : (document.webkitFullscreenElement ? 'webkit' : 'none'),
                  scrollHeight: doc.scrollHeight,
                  innerHeight: window.innerHeight,
                  bodyOverflow: document.body ? getComputedStyle(document.body).overflow : null
                };
                window.dispatchEvent(new Event('resize'));
                doc.style.zoom = 'ZOOM_VALUE';
                return JSON.stringify(state);
              } catch (e) {
                return 'error:' + String(e);
              }
            })()
            """
            .replacingOccurrences(of: "ZOOM_VALUE", with: String(format: "%.3f", base))
            webView.evaluateJavaScript(js) { [weak webView] result, error in
                let text = (result as? String) ?? "<nil>"
                let detail = error.map { $0.localizedDescription } ?? "-"
                AppDiagnostics.shared.log(
                    "FULLSCREEN",
                    "主窗口重新获得焦点，已补发 resize url=\(AppDiagnostics.safeURL(webView?.url)) state=\(text) error=\(detail)",
                    deduplicateFor: 0
                )
            }
        }

        /// 播放器"黑屏、控件点不到"：站点普遍把播放器塞进同源 iframe（static/player/dplayer.html），
        /// 主文档既看不到 video，也管不到 iframe 内的布局。这里对主文档和每个同源 iframe 各做一次体检：
        /// 回读宽高与 scroll 尺寸、按比例收束超出的框架、并在 video 矩形内采样 elementFromPoint，
        /// 看点击究竟砸在哪个元素上。跨域框架只记 src 与尺寸。
        private func scheduleOverflowInspection(_ webView: WKWebView) {
            guard !effectiveDesktopLayout else { return }
            let baseZoom = zoomLevel
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self, weak webView] in
                guard let self, let webView, self.controller.webView === webView else { return }
                self.inspectPlayerHitTest(webView, baseZoom: baseZoom)
            }
        }

        private func inspectPlayerHitTest(_ webView: WKWebView, baseZoom: Double) {
            guard let url = webView.url,
                  ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
            let expectedURL = url
            let expectedWebViewID = controller.webViewID
            let js = """
            (function () {
              try {
                function describe(el) {
                  if (!el) return 'null';
                  var cls = (typeof el.className === 'string' && el.className.trim())
                    ? '.' + el.className.trim().split(/\\s+/).slice(0, 2).join('.')
                    : '';
                  return el.tagName.toLowerCase() + (el.id ? '#' + el.id : '') + cls;
                }

                function probe(win, doc, label, base) {
                  if (!doc || !doc.documentElement) return { label: label, error: 'no-doc' };
                  var width = win.innerWidth || doc.documentElement.clientWidth || 0;
                  var height = win.innerHeight || 0;
                  var body = doc.body;
                  var scrollWidth = Math.max(doc.documentElement.scrollWidth || 0, body ? body.scrollWidth || 0 : 0);
                  var scrollHeight = Math.max(doc.documentElement.scrollHeight || 0, body ? body.scrollHeight || 0 : 0);
                  var ratioW = (width > 0 && scrollWidth > width + 2) ? width / scrollWidth : 1;
                  var applied = null;
                  if (ratioW > 0 && ratioW < 1 && ratioW >= 0.6) {
                    applied = Math.round(base * ratioW * 1000) / 1000;
                    doc.documentElement.style.zoom = String(applied);
                  }
                  var videos = doc.querySelectorAll('video');
                  var picked = null;
                  var bestArea = 0;
                  for (var i = 0; i < videos.length; i++) {
                    var r = videos[i].getBoundingClientRect();
                    if (r.width * r.height > bestArea) { bestArea = r.width * r.height; picked = videos[i]; }
                  }
                  var box = null;
                  var hits = [];
                  if (picked) {
                    var rect = picked.getBoundingClientRect();
                    box = Math.round(rect.width) + 'x' + Math.round(rect.height)
                      + ' right=' + Math.round(rect.right) + ' bottom=' + Math.round(rect.bottom);
                    var pts = [[0.5, 0.5], [0.25, 0.8], [0.5, 0.9], [0.8, 0.8], [0.5, 0.2]];
                    for (var k = 0; k < pts.length; k++) {
                      var x = rect.left + rect.width * pts[k][0];
                      var y = rect.top + rect.height * pts[k][1];
                      if (x < 0 || y < 0 || x > width || y > height) continue;
                      hits.push(Math.round(x) + ',' + Math.round(y) + '=' + describe(doc.elementFromPoint(x, y)));
                    }
                  }
                  return {
                    label: label,
                    innerWidth: width,
                    innerHeight: height,
                    scrollWidth: scrollWidth,
                    scrollHeight: scrollHeight,
                    ratioW: Math.round(ratioW * 1000) / 1000,
                    appliedZoom: applied,
                    videoCount: videos.length,
                    videoBox: box,
                    hits: hits
                  };
                }

                var out = { main: probe(window, document, 'main', BASE_ZOOM), frames: [] };
                var list = document.querySelectorAll('iframe');
                for (var f = 0; f < list.length && f < 4; f++) {
                  var fr = list[f];
                  var rr = fr.getBoundingClientRect();
                  var entry = {
                    src: String(fr.src || '').slice(0, 100),
                    size: Math.round(rr.width) + 'x' + Math.round(rr.height)
                  };
                  try {
                    if (fr.contentWindow && fr.contentDocument) {
                      entry.probe = probe(fr.contentWindow, fr.contentDocument, 'iframe' + f, 1);
                    }
                  } catch (e) {
                    entry.crossOrigin = true;
                  }
                  out.frames.push(entry);
                }
                return JSON.stringify(out);
              } catch (e) {
                return 'error:' + String(e);
              }
            })()
            """
            .replacingOccurrences(of: "BASE_ZOOM", with: String(format: "%.3f", baseZoom))
            webView.evaluateJavaScript(js) { [weak self, weak webView] result, error in
                guard let self, let webView else { return }
                guard self.controller.webView === webView,
                      self.controller.webViewID == expectedWebViewID,
                      webView.url == expectedURL else { return }
                if let error {
                    AppDiagnostics.shared.log(
                        "HITTEST",
                        "读取失败 url=\(AppDiagnostics.safeURL(expectedURL)) error=\(error.localizedDescription)",
                        deduplicateFor: 0
                    )
                    return
                }
                let payload = (result as? String) ?? "<无法序列化>"
                AppDiagnostics.shared.log(
                    "HITTEST",
                    "url=\(AppDiagnostics.safeURL(expectedURL)) payload=\(payload)",
                    deduplicateFor: 0
                )
            }
        }

        /// 仅供 [VIEWPORT] 诊断使用：每次主框架开始新导航就 +1，
        /// 用来丢弃同一 WebView、同一 URL 连续刷新时残留的过期 JS 回调。
        /// 不接入导航身份判断、重试、看门狗或任何业务逻辑。
        private var viewportDiagnosticGeneration = 0

        /// 只读诊断：主文档加载完成后回读网页运行环境，原始数据交给人看，不在代码里下结论。
        /// 不改任何导航状态；异步回调里用「实例 + webViewID + URL」三重校验，防止串到别的标签页或新页面。
        private func logViewportDiagnostics(_ webView: WKWebView, url: URL?) {
            guard let url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
            let expectedURL = url
            let expectedWebViewID = controller.webViewID
            let expectedGeneration = viewportDiagnosticGeneration
            let desktopMode = effectiveDesktopLayout
            let defaultConfigMode = webView.configuration.defaultWebpagePreferences.preferredContentMode
            let defaultConfigModeText = (defaultConfigMode == .desktop) ? "desktop" : "recommended"
            let js = """
            JSON.stringify({
              userAgent: navigator.userAgent,
              innerWidth: window.innerWidth,
              clientWidth: document.documentElement.clientWidth,
              screenWidth: screen.width,
              visualViewportWidth: window.visualViewport ? window.visualViewport.width : null,
              devicePixelRatio: window.devicePixelRatio,
              viewportMeta: (document.querySelector('meta[name="viewport"]') || {}).content || null
            })
            """
            webView.evaluateJavaScript(js) { [weak self, weak webView] result, error in
                guard let self, let webView else { return }
                // 回调到达时页面可能已经换标签、换 WebView 或跳走：任一不符就丢弃，不写正文。
                guard self.controller.webView === webView,
                      self.controller.webViewID == expectedWebViewID,
                      webView.url == expectedURL else {
                    AppDiagnostics.shared.log(
                        "VIEWPORT",
                        "结果作废：页面已换绑或已跳转 url=\(AppDiagnostics.safeURL(expectedURL))",
                        deduplicateFor: 0
                    )
                    return
                }
                guard self.viewportDiagnosticGeneration == expectedGeneration else {
                    AppDiagnostics.shared.log(
                        "VIEWPORT",
                        "结果作废：同一页面已开始新的导航 url=\(AppDiagnostics.safeURL(expectedURL))",
                        deduplicateFor: 0
                    )
                    return
                }
                if let error {
                    AppDiagnostics.shared.log(
                        "VIEWPORT",
                        "读取失败 url=\(AppDiagnostics.safeURL(expectedURL)) desktopMode=\(desktopMode) error=\(error.localizedDescription)",
                        deduplicateFor: 0
                    )
                    return
                }
                let payload = (result as? String) ?? "<无法序列化>"
                AppDiagnostics.shared.log(
                    "VIEWPORT",
                    "url=\(AppDiagnostics.safeURL(expectedURL)) desktopMode=\(desktopMode) defaultConfigMode=\(defaultConfigModeText) payload=\(payload)",
                    deduplicateFor: 0
                )
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            controller.recordError(error, stage: "页面加载失败", phase: .committed, view: webView, navigation: navigation)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            controller.recordError(error, stage: "连接阶段失败", phase: .provisional, view: webView, navigation: navigation)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            AppDiagnostics.shared.log("WEBKIT", "网页内容进程终止 url=\(AppDiagnostics.safeURL(webView.url))")
            controller.handleContentProcessTermination(view: webView, tabURL: tabAddress)
        }
    }
}

private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?

    init(_ delegate: WKScriptMessageHandler) {
        self.delegate = delegate
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}

/// 一次主文档加载失败，用来在页面上给用户一张可重试的卡片。
struct BrowserNavigationFailure: Identifiable, Equatable {
    let id = UUID()
    let stage: String
    let elapsed: String
    let code: Int
    let domain: String
    let url: String?
}
