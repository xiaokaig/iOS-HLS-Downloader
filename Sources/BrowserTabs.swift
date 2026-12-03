import Foundation
import Combine

struct BrowserTab: Identifiable {
    let id: UUID
    let controller: BrowserController
    var url: String
    var title: String
    /// 这个标签是点网页里的 target=_blank 链接临时开出来的：
    /// 如果那次导航结果是文件（zip/ipa），确认下载后可以把这个「载着下载的标签」直接关掉。
    var openedAsLinkTarget: Bool
    /// 这个标签的显示状态：只影响自己，切换 / 新建标签互不干扰。
    /// 入口在地址栏左侧的网站工具面板，不再从全局设置里读。
    var desktopMode: Bool
    var stripMobilePrefix: Bool
    /// 网页缩放同样按标签保存：面板是「本页」的，缩放跟着本页走才说得通。
    var zoomLevel: Double
    /// 网页控制台（eruda）：手动打开才注入，按标签记住，站内跳转后依然生效。
    var showConsole: Bool
    /// 浏览器标识：ios 标准 Safari 串（默认），auto 跟随桌面版开关，
    /// 其余为内置 UA，custom 用用户填的串。
    /// 按标签保存，专门对付那些按 UA 分流播放器 / 降级页面的站点。
    var userAgentMode: String
    var customUserAgent: String

    init(id: UUID = UUID(), url: String = "", title: String = "起始页",
         controller: BrowserController, openedAsLinkTarget: Bool = false,
         desktopMode: Bool = false, stripMobilePrefix: Bool = false,
         zoomLevel: Double = 1.0, showConsole: Bool = false,
         userAgentMode: String = "ios", customUserAgent: String = "") {
        self.id = id
        self.url = url
        self.title = title
        self.controller = controller
        self.openedAsLinkTarget = openedAsLinkTarget
        self.desktopMode = desktopMode
        self.stripMobilePrefix = stripMobilePrefix
        self.zoomLevel = zoomLevel
        self.showConsole = showConsole
        self.userAgentMode = userAgentMode
        self.customUserAgent = customUserAgent
    }
}

private struct SavedBrowserTab: Codable {
    var id: UUID
    var url: String
    var title: String
    var desktopMode: Bool
    var stripMobilePrefix: Bool
    var zoomLevel: Double
    var showConsole: Bool
    var userAgentMode: String
    var customUserAgent: String

    private enum CodingKeys: String, CodingKey {
        case id, url, title, desktopMode, stripMobilePrefix, zoomLevel, showConsole,
             userAgentMode, customUserAgent
    }

    /// 自定义解码：老版本存下来的 browserTabs.v1 没有这些键，
    /// 缺键时按默认值补齐，别让整份标签列表因为解码失败被丢掉。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        url = try container.decode(String.self, forKey: .url)
        title = try container.decode(String.self, forKey: .title)
        desktopMode = try container.decodeIfPresent(Bool.self, forKey: .desktopMode) ?? false
        stripMobilePrefix = try container.decodeIfPresent(Bool.self, forKey: .stripMobilePrefix) ?? false
        // 老存档没有 zoomLevel：用旧全局键的值兜底，升级后页面不会突然跳回 100%。
        zoomLevel = try container.decodeIfPresent(Double.self, forKey: .zoomLevel)
            ?? (UserDefaults.standard.object(forKey: "browserZoomLevel") as? Double)
            ?? 1.0
        showConsole = try container.decodeIfPresent(Bool.self, forKey: .showConsole) ?? false
        userAgentMode = try container.decodeIfPresent(String.self, forKey: .userAgentMode) ?? "ios"
        customUserAgent = try container.decodeIfPresent(String.self, forKey: .customUserAgent) ?? ""
    }

    /// 编码保持常规写法：字段都写进去，新数据才能原样读回。
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(url, forKey: .url)
        try container.encode(title, forKey: .title)
        try container.encode(desktopMode, forKey: .desktopMode)
        try container.encode(stripMobilePrefix, forKey: .stripMobilePrefix)
        try container.encode(zoomLevel, forKey: .zoomLevel)
        try container.encode(showConsole, forKey: .showConsole)
        try container.encode(userAgentMode, forKey: .userAgentMode)
        try container.encode(customUserAgent, forKey: .customUserAgent)
    }

    init(id: UUID, url: String, title: String, desktopMode: Bool, stripMobilePrefix: Bool, zoomLevel: Double, showConsole: Bool,
         userAgentMode: String, customUserAgent: String) {
        self.id = id
        self.url = url
        self.title = title
        self.desktopMode = desktopMode
        self.stripMobilePrefix = stripMobilePrefix
        self.zoomLevel = zoomLevel
        self.showConsole = showConsole
        self.userAgentMode = userAgentMode
        self.customUserAgent = customUserAgent
    }
}

@MainActor
final class BrowserTabManager: ObservableObject {
    @Published private(set) var tabs: [BrowserTab] = []
    @Published private(set) var activeTabID: UUID

    private let storageKey = "browserTabs.v1"
    private let activeKey = "browserActiveTab.v1"
    private let restoreKey = "restoreTabsOnLaunch"

    init() {
        // 设置里关掉「恢复上次标签」时，启动只给一个起始页。
        let shouldRestore = (UserDefaults.standard.object(forKey: restoreKey) as? Bool) ?? true
        let saved = shouldRestore
            ? ((UserDefaults.standard.data(forKey: storageKey))
                .flatMap { try? JSONDecoder().decode([SavedBrowserTab].self, from: $0) } ?? [])
            : []
        // 只恢复真正有 http(s) 地址的标签：空标签恢复出来是一张白纸，没有意义。
        let restorable = saved.filter { item in
            guard let url = URL(string: item.url), let scheme = url.scheme?.lowercased() else { return false }
            return ["http", "https"].contains(scheme) && url.host != nil
        }
        // 老存档的 auto 是旧默认值，不是用户主动选的：一次性搬成标准 iOS Safari，
        // 免得升级后每个标签仍显示「跟随桌面版」。搬完打标记，之后用户自己选回 auto 不会被再次覆盖。
        let migratedKey = "browserUA.defaultedToSafari.v1"
        let migrated = (UserDefaults.standard.object(forKey: migratedKey) as? Bool) ?? false
        if restorable.isEmpty {
            let first = BrowserTab(controller: BrowserController())
            tabs = [first]
            activeTabID = first.id
        } else {
            // 先用局部变量装好再赋值：init 里在 activeTabID 初始化前不能通过 self 读 tabs。
            let restoredTabs = restorable.map { item in
                let controller = BrowserController()
                // 恢复的标签在首次显示时重新加载：WebView 是新的，没有保留的会话历史。
                if let url = URL(string: item.url) {
                    controller.beginColdNavigation(to: url)
                }
                let mode = (!migrated && item.userAgentMode == "auto") ? "ios" : item.userAgentMode
                return BrowserTab(id: item.id, url: item.url, title: item.title, controller: controller,
                                  desktopMode: item.desktopMode, stripMobilePrefix: item.stripMobilePrefix,
                                  zoomLevel: item.zoomLevel, showConsole: item.showConsole,
                                  userAgentMode: mode, customUserAgent: item.customUserAgent)
            }
            tabs = restoredTabs
            let requested = (UserDefaults.standard.string(forKey: activeKey)).flatMap(UUID.init(uuidString:))
            activeTabID = restoredTabs.first(where: { $0.id == requested })?.id ?? restoredTabs[0].id
        }
        if !migrated {
            UserDefaults.standard.set(true, forKey: migratedKey)
        }
        persist()
    }

    var activeTab: BrowserTab {
        tabs.first(where: { $0.id == activeTabID }) ?? tabs[0]
    }

    var activeController: BrowserController { activeTab.controller }

    @discardableResult
    func addTab(url: URL? = nil, activate: Bool = true, fromLink: Bool = false) -> UUID {
        let value = url?.absoluteString ?? ""
        let tab = BrowserTab(url: value, title: url?.host ?? "起始页", controller: BrowserController(),
                             openedAsLinkTarget: fromLink)
        // 带地址的新标签：立刻进入加载态，界面不会先显示一帧起始页。
        if let url { tab.controller.beginColdNavigation(to: url) }
        tabs.append(tab)
        if activate {
            tabs.dropLast().first(where: { $0.id == activeTabID })?.controller.suspendMediaPlayback()
            activeTabID = tab.id
            releaseOldInactiveWebViews()
        }
        persist()
        return tab.id
    }

    func activate(_ id: UUID) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        guard id != activeTabID else { return }
        // 切走前先把原标签的媒体停掉，否则切过去还能听到声音。
        tabs.first(where: { $0.id == activeTabID })?.controller.suspendMediaPlayback()
        activeTabID = id
        releaseOldInactiveWebViews()
        persist()
        // 新标签的 WebView 是重新挂回视图层级的，等它落位后再修一次视频画面。
        resumeMediaLater(for: id)
    }

    /// 内联视频在 WebView 重新挂回窗口后容易黑屏，稍等一下让 video 重新出一帧。
    private func resumeMediaLater(for id: UUID) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard let self, let tab = self.tabs.first(where: { $0.id == id }) else { return }
            tab.controller.resumeMediaSurface()
        }
    }

    func update(_ id: UUID, url: String, title: String) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs[index].url = url
        if !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            tabs[index].title = title
        }
        persist()
    }

    /// 改某个标签的显示状态（桌面版 / 去 m. 前缀）：只动这一个标签，其它标签不受影响。
    /// 桌面版关掉时「去 m. 前缀」跟着归零：没有桌面版，这个开关本来也不该留住。
    func setSiteDisplay(tabID id: UUID, desktopMode: Bool, stripMobilePrefix: Bool) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let normalizedStrip = desktopMode ? stripMobilePrefix : false
        guard tabs[index].desktopMode != desktopMode
            || tabs[index].stripMobilePrefix != normalizedStrip else { return }
        tabs[index].desktopMode = desktopMode
        tabs[index].stripMobilePrefix = normalizedStrip
        persist()
    }

    /// 改某个标签的网页缩放：范围与设置页原来的 50%–200% 保持一致，按 10% 一档。
    func setZoom(tabID id: UUID, zoomLevel: Double) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let clamped = min(2.0, max(0.5, zoomLevel))
        guard tabs[index].zoomLevel != clamped else { return }
        tabs[index].zoomLevel = clamped
        persist()
    }

    /// 改某个标签的浏览器标识：auto 跟随桌面版开关，其它值覆盖 UA。
    func setUserAgent(tabID id: UUID, mode: String, custom: String?) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = (custom ?? tabs[index].customUserAgent).trimmingCharacters(in: .whitespacesAndNewlines)
        guard tabs[index].userAgentMode != mode || tabs[index].customUserAgent != trimmed else { return }
        tabs[index].userAgentMode = mode
        tabs[index].customUserAgent = trimmed
        persist()
    }

    /// 开关某个标签的网页控制台（eruda）。关掉时页面里的悬浮球由 BrowserView 负责销毁。
    func setConsole(tabID id: UUID, enabled: Bool) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        guard tabs[index].showConsole != enabled else { return }
        tabs[index].showConsole = enabled
        persist()
    }

    func close(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs[index].controller.dispose()
        tabs.remove(at: index)
        if tabs.isEmpty {
            let replacement = BrowserTab(controller: BrowserController())
            tabs = [replacement]
            activeTabID = replacement.id
        } else if activeTabID == id {
            activeTabID = tabs[min(index, tabs.count - 1)].id
        }
        persist()
    }

    /// 一键关掉所有标签：全部释放，只留一个新的空白标签，落到起始页。
    func closeAll() {
        guard !tabs.isEmpty else { return }
        for tab in tabs { tab.controller.dispose() }
        let replacement = BrowserTab(controller: BrowserController())
        tabs = [replacement]
        activeTabID = replacement.id
        persist()
    }

    func closeOthers(keeping id: UUID) {
        for tab in tabs where tab.id != id { tab.controller.dispose() }
        tabs = tabs.filter { $0.id == id }
        activeTabID = id
        persist()
    }

    private func releaseOldInactiveWebViews() {
        let retained = Set(tabs.suffix(5).map(\.id) + [activeTabID])
        for tab in tabs where !retained.contains(tab.id) {
            tab.controller.dispose()
        }
    }

    private func persist() {
        let values = tabs.map {
            SavedBrowserTab(id: $0.id, url: $0.url, title: $0.title,
                            desktopMode: $0.desktopMode, stripMobilePrefix: $0.stripMobilePrefix,
                            zoomLevel: $0.zoomLevel, showConsole: $0.showConsole,
                            userAgentMode: $0.userAgentMode, customUserAgent: $0.customUserAgent)
        }
        if let data = try? JSONEncoder().encode(values) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
        UserDefaults.standard.set(activeTabID.uuidString, forKey: activeKey)
    }
}
