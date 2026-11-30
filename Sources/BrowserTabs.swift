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

    init(id: UUID = UUID(), url: String = "", title: String = "起始页",
         controller: BrowserController, openedAsLinkTarget: Bool = false) {
        self.id = id
        self.url = url
        self.title = title
        self.controller = controller
        self.openedAsLinkTarget = openedAsLinkTarget
    }
}

private struct SavedBrowserTab: Codable {
    var id: UUID
    var url: String
    var title: String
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
                return BrowserTab(id: item.id, url: item.url, title: item.title, controller: controller)
            }
            tabs = restoredTabs
            let requested = (UserDefaults.standard.string(forKey: activeKey)).flatMap(UUID.init(uuidString:))
            activeTabID = restoredTabs.first(where: { $0.id == requested })?.id ?? restoredTabs[0].id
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
        let values = tabs.map { SavedBrowserTab(id: $0.id, url: $0.url, title: $0.title) }
        if let data = try? JSONEncoder().encode(values) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
        UserDefaults.standard.set(activeTabID.uuidString, forKey: activeKey)
    }
}
