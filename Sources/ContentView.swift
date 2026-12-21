import SwiftUI
import AVKit
import AVFoundation
import WebKit
import UIKit
import UniformTypeIdentifiers
import Combine

struct LocalVideoThumbnail: View {
    let url: URL
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                RoundedRectangle(cornerRadius: 9)
                    .fill(Color.blue.opacity(0.10))
                    .overlay {
                        Image(systemName: "film")
                            .font(.title2)
                            .foregroundStyle(.blue)
                    }
            }
        }
        .task(id: url) {
            guard image == nil else { return }
            let asset = AVURLAsset(url: url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 240, height: 180)
            do {
                let frame = try await generator.image(at: CMTime(seconds: 1, preferredTimescale: 600))
                image = UIImage(cgImage: frame.image)
            } catch {
                image = nil
            }
        }
    }
}

/// 「按类型记忆的目录」页要用的一行数据。
private struct RememberedAListDirectory: Identifiable {
    let category: DownloadFileCategory
    let path: String
    var id: String { category.rawValue }
}

private struct BrowserShortcut: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var title: String
    var icon: String
    var url: String
    var isTVBox: Bool
    /// 内置阅读入口。用可选类型是为了让旧版本存下来的 JSON 还能解码。
    var isReader: Bool?

    var isBuiltin: Bool { isTVBox || isReader == true }

    static let defaults: [BrowserShortcut] = [
        BrowserShortcut(title: "TVBox", icon: "play.tv", url: "", isTVBox: true),
        BrowserShortcut(title: "阅读", icon: "book", url: "app://reader", isTVBox: false, isReader: true),
        BrowserShortcut(title: "百度", icon: "magnifyingglass", url: "https://www.baidu.com", isTVBox: false),
        BrowserShortcut(title: "必应", icon: "sparkle.magnifyingglass", url: "https://www.bing.com", isTVBox: false),
        BrowserShortcut(title: "GitHub", icon: "chevron.left.forwardslash.chevron.right", url: "https://github.com", isTVBox: false),
        BrowserShortcut(title: "YouTube", icon: "play.rectangle", url: "https://www.youtube.com", isTVBox: false)
    ]
}

private struct BrowserShortcutEditor: View {
    @Environment(\.dismiss) private var dismiss
    let shortcut: BrowserShortcut
    let onSave: (BrowserShortcut) -> Void
    let onDelete: (UUID) -> Void
    let suggestions: [BrowserShortcut]
    @State private var title: String
    @State private var url: String
    @State private var icon: String
    @State private var shortcutType: String

    init(shortcut: BrowserShortcut, suggestions: [BrowserShortcut] = [], onSave: @escaping (BrowserShortcut) -> Void, onDelete: @escaping (UUID) -> Void) {
        self.shortcut = shortcut
        self.onSave = onSave
        self.onDelete = onDelete
        self.suggestions = suggestions
        _title = State(initialValue: shortcut.title)
        _url = State(initialValue: shortcut.url)
        _icon = State(initialValue: shortcut.icon)
        let initialType: String
        if shortcut.isTVBox {
            initialType = "tvbox"
        } else if shortcut.isReader == true {
            initialType = "reader"
        } else {
            initialType = shortcut.url.hasPrefix("app://") ? String(shortcut.url.dropFirst(6)) : "web"
        }
        _shortcutType = State(initialValue: initialType)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("名称", text: $title)
                if !suggestions.isEmpty {
                    Section("从现有页面或收藏添加") {
                        Menu("选择已有页面 / 收藏") {
                            ForEach(suggestions) { suggestion in
                                Button(suggestion.title) {
                                    title = suggestion.title
                                    url = suggestion.url
                                    icon = suggestion.icon
                                    shortcutType = suggestion.isTVBox ? "tvbox" : (suggestion.isReader == true ? "reader" : (suggestion.url.hasPrefix("app://") ? String(suggestion.url.dropFirst(6)) : "web"))
                                }
                            }
                        }
                    }
                }
                Picker("入口类型", selection: $shortcutType) {
                    Text("网页").tag("web")
                    Text("TVBox").tag("tvbox")
                    Text("阅读").tag("reader")
                    Text("下载管理").tag("downloads")
                    Text("已下载文件").tag("files")
                    Text("书签").tag("bookmarks")
                }
                .disabled(shortcut.isBuiltin)
                if shortcut.isBuiltin {
                    Text("\(shortcut.isTVBox ? "TVBox" : "阅读") 是内置入口：可以改名、可以拖动排序，但类型不能改，也不能删除。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if shortcutType == "web" {
                    TextField("网址", text: $url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("SF Symbols 图标名称", text: $icon)
                        .textInputAutocapitalization(.never)
                    Text("例如 globe、play.rectangle、star、house.fill")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("编辑快捷入口")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") {
                        let raw = url.trimmingCharacters(in: .whitespacesAndNewlines)
                        let normalized = raw.contains("://") ? raw : "https://" + raw
                        let validURL = shortcutType != "web" || (URL(string: normalized).map {
                            ["https", "http"].contains($0.scheme?.lowercased() ?? "") && $0.host != nil
                        } ?? false)
                        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, validURL else { return }
                        var updated = shortcut
                        updated.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
                        let specialIcons = ["downloads": "arrow.down.circle", "files": "folder", "bookmarks": "bookmark", "reader": "book"]
                        updated.icon = shortcutType == "tvbox" ? "play.tv" : (shortcutType == "web" ? (icon.isEmpty ? "globe" : icon) : (specialIcons[shortcutType] ?? "square.grid.2x2"))
                        updated.url = shortcutType == "tvbox" ? "" : (shortcutType == "web" ? normalized : "app://\(shortcutType)")
                        updated.isTVBox = shortcutType == "tvbox"
                        updated.isReader = shortcutType == "reader"
                        onSave(updated)
                        dismiss()
                    }
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (shortcutType == "web" && url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                }
                ToolbarItem(placement: .bottomBar) {
                    if !shortcut.isBuiltin {
                        Button("删除此入口", role: .destructive) {
                            onDelete(shortcut.id)
                            dismiss()
                        }
                    }
                }
            }
        }
    }
}

/// 下载入队后的轻提示内容；身份用它来判断「这条提示是否已经被新提示替换」。
struct DownloadToastMessage: Identifiable, Equatable {
    let id = UUID()
    let text: String
}

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var addressBarFocused: Bool
    @State private var refreshSpin = false
    @State private var addressCopyFeedback: String?
    @StateObject private var downloader = HLSDownloadManager()
    @StateObject private var library = BrowserLibraryStore()
    @StateObject private var tabManager = BrowserTabManager()
    @StateObject private var downloadQueue = DownloadQueueManager()
    @StateObject private var alistUploader = AListUploadManager()
    @StateObject private var appUpdateService = AppUpdateService()
    /// 更新包下载完要交给系统分享面板，装了什么签名工具就出现什么。
    @State private var updateShare: ShareRequest?
    private var browserController: BrowserController { tabManager.activeController }
    @State private var showingBrowserMenu = false
    /// 元素点选模式：网页里高亮方块，底部工具条做扩大/缩小/保存/取消。
    @State private var adPicking = false
    /// 点选浮条停靠位置：贴底会挡住页面最下面的元素，可以一键挪到顶部再点。
    @State private var adPickerBarAtBottom = true
    @State private var adPickSelector = ""
    @State private var adPickHost = ""
    /// 预览态：临时按当前选择器隐藏命中元素，确认会不会误伤。
    @State private var adPickPreviewing = false
    @State private var adPickMatchCount = 0
    /// 保存前发现命中多个元素时，先让用户确认，避免一条规则把同结构组件一起隐藏。
    @State private var pendingAdSaveSelector = ""
    @State private var pendingAdSaveCount = 0
    @State private var showingAdSaveConfirm = false
    /// 地址栏左侧的站点工具箱：桌面版、去 m. 前缀、网页缩放都收在这里，只作用于当前标签。
    @State private var showingSiteToolbox = false
    /// 工具箱里本站 Cookie 的快照，打开面板时异步取一次；长按整行复制成请求头格式。
    @State private var siteCookies: [HTTPCookie] = []
    @State private var siteCookieCopyHint: String?
    /// 工具箱里自定义 UA 的草稿：编辑时不逐字写进标签，避免每敲一个字就触发一次重载。
    @State private var userAgentDraft = ""
    /// 本站已保存的元素隐藏规则条数：打开工具箱时取一次，子页删完回写。
    /// ContentView 刻意不订阅 AdBlockStore，这里用快照而不是直接读 @Published。
    @State private var siteHiddenRuleCount = 0
    @State private var showingDownloads = false
    /// 转下载待确认：主文档是文件时先弹改名框，点「下载」才入队。
    @State private var pendingFileDownload: BrowserFileDownload?
    @State private var fileDownloadName = ""
    /// 预填的名字是不是因为重名被自动改过，决定确认框里那行说明怎么写。
    @State private var fileDownloadRenamed = false
    /// 入队后的轻提示，带「查看」直接跳到下载列表。
    @State private var downloadToast: DownloadToastMessage?
    @State private var showingFiles = false
    @State private var showingTabOverview = false
    @State private var showingCloseAllTabsConfirm = false
    @State private var tabPreviews: [UUID: UIImage] = [:]
    // 桌面版 / 去 m. 前缀 / 网页缩放都按标签页保存（BrowserTab），不再读全局 @AppStorage。
    // 旧的 browserDesktopMode / browserStripMobilePrefix / browserZoomLevel 键留在 UserDefaults 里不动，也不再读。
    @AppStorage("hlsSniffingEnabled") private var hlsSniffingEnabled = true
    @AppStorage("hlsDownloadStripMarkedAds") private var hlsDownloadStripMarkedAds = true
    @State private var pendingDeleteSourceURL: URL?
    @State private var showingDeleteSourcePrompt = false
    @AppStorage("videoSniffingEnabled") private var videoSniffingEnabled = true
    /// 不嗅探的站点（逗号分隔的小写 host）。用字符串存是为了能被 @AppStorage 直接观察。
    @AppStorage("videoSniffBlacklistedHosts") private var videoSniffBlacklistedHosts = ""
    @AppStorage("adRedirectBlockingEnabled") private var adRedirectBlockingEnabled = false
    @AppStorage("popupBlockingEnabled") private var popupBlockingEnabled = false
    @AppStorage("adBlockBuiltinEnabled") private var adBlockBuiltinEnabled = true
    @AppStorage("adBlockFullRules") private var adBlockFullRules = false
    /// 是否额外编译 WebKit 内容拦截器（挡图片/脚本）。默认关：真机上万条规则要编几十秒到十几分钟。
    @AppStorage("adBlockResourceRulesEnabled") private var adBlockResourceRulesEnabled = false
    @AppStorage("adRulesAutoUpdate") private var adRulesAutoUpdate = "never"
    @AppStorage("adBlockSummary") private var adBlockSummary = ""
    @State private var showingAddAdRule = false
    @State private var newAdRule = ""
    @AppStorage("defaultSearchEngine") private var defaultSearchEngine = "bing"
    @AppStorage("browserHomePage") private var browserHomePage = "start"
    @AppStorage("restoreTabsOnLaunch") private var restoreTabsOnLaunch = true
    @AppStorage("browserCustomHomeURL") private var browserCustomHomeURL = ""
    // 菜单分组内部的顺序可以自己拖（「开始排序」按钮），组与组之间固定。
    @AppStorage("browserMenuDownloadOrder") private var browserMenuDownloadOrder = "downloads,files"
    @AppStorage("browserMenuRecordOrder") private var browserMenuRecordOrder = "history,bookmarks,sniff"
    @AppStorage("alistBaseURL") private var alistBaseURL = ""
    @AppStorage("alistUsername") private var alistUsername = ""
    @AppStorage("alistTargetDirectory") private var alistTargetDirectory = "/"
    /// 按文件类型记住上次选过的上传目录。存成一个 JSON 字典，清除和备份都只当一个键处理，
    /// 不用为每种类型各维护一个 AppStorage 键。
    @AppStorage("alistTargetDirectoryByCategory") private var alistTargetDirectoryByCategoryJSON = ""
    @AppStorage("alistChooseDirectoryOnUpload") private var alistChooseDirectoryOnUpload = false
    @AppStorage("hlsStreamCacheEnabled") private var hlsStreamCacheEnabled = true
    @AppStorage("hlsStreamCacheLimitMB") private var hlsStreamCacheLimitMB = 2048
    @State private var streamCacheBytes: Int64 = 0
    @State private var showingAListDirectoryPicker = false
    @State private var returnToFilesAfterAListPicker = false
    @State private var alistDirectoryPath = "/"
    @State private var alistDirectories: [AListDirectory] = []
    @State private var isLoadingAListDirectories = false
    @State private var pendingAListUploadURL: URL?
    /// 上传流程里打开目录选择器时记下文件类型，选完只记到该类型名下。
    @State private var pendingAListUploadCategory: DownloadFileCategory?
    @State private var menuEditMode: EditMode = .inactive
    /// 新标签打开时的动作：链接新窗口=由内到外放大（Edge 式），+ 号=从底部升起（Safari/Edge 式），普通切标签=淡入。
    @State private var tabTransitionStyle: TabTransitionStyle = .fade
    @State private var showingBrowserCandidates = false
    @State private var showingBrowsingHistory = false
    @State private var showingBookmarks = false
    @AppStorage("browserHomeShortcuts") private var browserHomeShortcutsData = ""
    /// 和 TVBoxSourceView 共用同一个键，设置页这里只读，用来显示当前源。
    @AppStorage("tvboxCurrentSourceAddress") private var tvboxCurrentSourceAddress = ""
    @State private var isEditingHomeShortcuts = false
    @State private var editingHomeShortcut: BrowserShortcut?
    @State private var showingTVBox = false
    @State private var showingReader = false

    // Browser
    @State private var browserAddress = ""
    // 冷启动占位：优先铺上一次的快照。三个状态把「还没读完 / 读完了但没有 / 有图」分开，
    // 不然首帧会先闪一下域名再变图。
    @State private var coldStartSnapshot: UIImage?
    @State private var coldStartSnapshotTabID: UUID?
    @State private var coldStartSnapshotLoaded = false
    @State private var candidates: [URL] = []
    @State private var candidateCookies: [String: [HTTPCookie]] = [:]
    @State private var candidateMetadata: [String: String] = [:]
    @State private var candidateSizes: [String: Int64] = [:]
    // 嗅探当下的页面标题与页面地址：下载时用它命名/当 Referer，
    // 避免用户换页后再下载，文件名被当前页标题覆盖。
    @State private var candidateTitles: [String: String] = [:]
    @State private var candidatePages: [String: URL] = [:]

    // Direct download / quality picker
    @State private var directURL = ""
    @State private var directFileURL = ""
    @State private var selectedFileCategory: DownloadFileCategory = .all
    @State private var selectedQueueCategory: DownloadFileCategory = .all
    @State private var didCheckAppUpdateThisLaunch = false
    @State private var showingAppUpdatePrompt = false
    @State private var pendingURL: URL?
    @State private var pendingCookies: [HTTPCookie] = []
    @State private var variants: [HLSVariant] = []
    @State private var selectedVariantURL: URL?
    @State private var parsedSegmentCount = 0
    @State private var parsedDuration = 0.0
    @State private var parsedIsEndList = false
    @State private var isInspecting = false
    @State private var showingVariants = false
    @State private var errorMessage: String?
    @State private var alistPassword = ""
    @State private var alistOTPCode = ""
    @State private var alistSettingsStatus = "尚未测试连接"
    @State private var isBackingUp = false
    @State private var isRestoringBackup = false
    @State private var backupStatus = "备份会打包快捷入口、书签、阅读进度、视频源等配置"
    @State private var pendingRestoreFile: AListFile?
    @State private var showingRestoreConfirm = false
    @State private var showingNewBookmarkFolder = false
    @State private var newBookmarkFolderName = ""
    @State private var showingBookmarkImporter = false
    @State private var showingBookmarkExporter = false
    @State private var bookmarkExportText = ""
    @State private var bookmarkTransferNote: String?
    @State private var movingBookmarkID: UUID?
    @AppStorage("autoBackupConfig") private var autoBackupConfig = true
    @AppStorage("autoBackupLastAt") private var autoBackupLastAt: Double = 0
    @AppStorage("autoBackupLastHash") private var autoBackupLastHash = ""
    @State private var editingFolderID: UUID?
    @State private var editingFolderName = ""
    @State private var isTestingAList = false
    @AppStorage("uploadedFileURLs.v1") private var uploadedFileURLsJSON = ""
    @State private var renameTarget: URL?
    @State private var renameText = ""
    @State private var showingRename = false
    @State private var fileSortOrder: FileSortOrder = .time
    @State private var sharingFile: ShareRequest?

    // Local files
    @State private var localFiles: [URL] = []
    @State private var packagingFiles: Set<String> = []
    /// 手动封装 TS 的实时状态：以前只有一个转圈图标，长片封装几分钟看不到任何进展。
    @State private var packageStatus: [String: String] = [:]
    @State private var packageCancellables: [String: AnyCancellable] = [:]
    /// 文件列表刷新的合并句柄：下载完成、上传完成、封装完成会在同一轮里各刷一次，
    /// 同一帧连着改两次数据源，UICollectionView 的 diff 就会对不上。
    @State private var pendingFileRefresh: DispatchWorkItem?
    @State private var playingURL: URL?
    @State private var localPlayingURL: URL?
    @State private var playingHeaders: [String: String] = [:]
    @State private var playingTitle: String?
    @State private var playingSubtitle: String?
    @State private var playingPreloadedAsset: AVURLAsset?
    @State private var playingDownloadAction: (() -> Void)?

    var body: some View {
        browserTab
            .onAppear {
            refreshFiles(immediate: true)
            if alistPassword.isEmpty { alistPassword = AListCredentialStore.loadPassword() ?? "" }
            checkAdRulesAutoUpdate()
            configureAdRules()
            downloadQueue.onCompleted = { url, sourceURL in
                library.recordDownload(fileURL: url, sourceURL: sourceURL)
                refreshFiles()
            }
            // 冷启动时 scenePhase 初始就是 active，onChange 不会触发，
            // 这里补一次：认领后台下完的文件、接管系统会话里还在跑的任务。
            downloadQueue.applicationDidBecomeActive()
            browserAddress = tabManager.activeTab.url
            // 先把上次的缩略图铺上，标签页里不会是一排空白；点进去照旧重新加载。
            tabPreviews = TabPreviewStore.loadAll(for: tabManager.tabs.map(\.id))
            TabPreviewStore.prune(keeping: Set(tabManager.tabs.map(\.id)))
            AppDiagnostics.shared.log("APP", "ContentView appeared")
            if !didCheckAppUpdateThisLaunch {
                didCheckAppUpdateThisLaunch = true
                Task {
                    await appUpdateService.checkForUpdates()
                    if appUpdateService.hasUpdate {
                        showingAppUpdatePrompt = true
                    }
                }
            }
        }
        .onChange(of: tabManager.activeTabID) { _ in
            browserAddress = tabManager.activeTab.url
        }
        .onChange(of: adBlockBuiltinEnabled) { _ in configureAdRules() }
        .onChange(of: adBlockFullRules) { _ in configureAdRules() }
        .onChange(of: adBlockResourceRulesEnabled) { _ in configureAdRules() }
        .onChange(of: scenePhase) { phase in
            AppDiagnostics.shared.log("APP", "scenePhase=\(String(describing: phase))")
            if phase == .active {
                downloadQueue.applicationDidBecomeActive()
            } else if phase == .background {
                // 切后台先存一份缩略图：下次冷启动时标签页里还能看到上次的画面。
                captureTabPreviews()
                autoBackupConfigIfNeeded()
            }
        }
        .sheet(isPresented: $showingVariants) {
            variantPicker
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(item: $updateShare) { request in
            FileShareSheet(url: request.url)
        }
        .overlay {
            if showingAppUpdatePrompt, let latest = appUpdateService.latest {
                AppUpdatePromptCard(
                    version: latest.version,
                    build: latest.build,
                    releaseNotes: latest.releaseNotes,
                    publishedAt: appUpdateService.publishedAtText,
                    primaryTitle: appUpdateService.canInstallViaOTA ? "立即更新" : "下载更新包",
                    onUpdate: {
                        showingAppUpdatePrompt = false
                        // 自己的签名包照旧一步 OTA；被重签过的设备 OTA 装不上，改成下载。
                        if appUpdateService.canInstallViaOTA {
                            appUpdateService.openOTA()
                        } else {
                            Task {
                                if let url = await appUpdateService.downloadPackage(unsigned: false) {
                                    updateShare = ShareRequest(url: url)
                                } else {
                                    appUpdateService.openOTA()
                                }
                            }
                        }
                    },
                    onLater: { showingAppUpdatePrompt = false }
                )
                .transition(.opacity)
                .zIndex(10)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: showingAppUpdatePrompt)
        .overlay(alignment: .top) {
            if let addressCopyFeedback {
                Text(addressCopyFeedback)
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.top, 8)
            }
        }
        .alert("操作未完成", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("复制错误信息") {
                UIPasteboard.general.string = errorMessage ?? ""
                errorMessage = nil
            }
            Button("好", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
        .fullScreenCover(isPresented: Binding(
            get: { playingURL != nil },
            set: { if !$0 {
                playingURL = nil
                playingHeaders = [:]
                playingTitle = nil
                playingSubtitle = nil
                playingPreloadedAsset = nil
                playingDownloadAction = nil
            } }
        )) {
            if let url = playingURL {
                HLSPlayerScreen(url: url, headers: playingHeaders, title: playingTitle, subtitle: playingSubtitle, preloadedAsset: playingPreloadedAsset, onDownload: playingDownloadAction, onClose: {
                    playingURL = nil
                    playingHeaders = [:]
                    playingTitle = nil
                    playingSubtitle = nil
                    playingPreloadedAsset = nil
                    playingDownloadAction = nil
                })
                    .background(.black)
            }
        }
    }

    /// 地址栏左侧图标：编辑中或没有页面时是搜索；有页面时按协议显示锁 / 不安全。
    private var addressBarLeadingSymbol: String {
        guard !addressBarFocused, let url = currentPageURL else { return "magnifyingglass" }
        return url.scheme?.lowercased() == "https" ? "lock.fill" : "lock.open"
    }

    private var addressBarLeadingTint: Color {
        guard !addressBarFocused, let url = currentPageURL else { return .secondary }
        return url.scheme?.lowercased() == "https" ? .secondary : .orange
    }

    private var browserTab: some View {
        NavigationStack {
            VStack(spacing: 0) {
                browserAddressBar
                browserProgressBar
                browserContentArea
                browserBottomBar
            }
            .background(Color(uiColor: .systemBackground))
            .navigationBarHidden(true)
            .sheet(isPresented: $showingBrowserCandidates) { browserCandidatesSheet }
            .sheet(isPresented: $showingBrowsingHistory) { browsingHistorySheet }
            .sheet(isPresented: $showingBookmarks) { browserBookmarksSheet }
            .sheet(isPresented: $showingDownloads) {
                downloadsTab
                    // 打开先落在刚好能看见两张卡的高度，想看队列再往上拉。
                    .presentationDetents([.fraction(0.72), .large])
                    .presentationDragIndicator(.visible)
            }
            .alert("下载文件", isPresented: Binding(
                get: { pendingFileDownload != nil },
                set: { if !$0 { pendingFileDownload = nil } }
            )) {
                TextField("文件名", text: $fileDownloadName)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("下载") { confirmPendingFileDownload() }
                Button("取消", role: .cancel) { pendingFileDownload = nil }
            } message: {
                if let request = pendingFileDownload {
                    Text(fileDownloadRenamed
                         ? "已有同名文件，名字里自动加了序号。来自 \(request.host)。"
                         : "来自 \(request.host)，可以改个名字再下载。")
                }
            }
            .sheet(isPresented: $showingFiles) { filesTab }
            .sheet(isPresented: $showingAListDirectoryPicker) { alistDirectoryPicker }
            .sheet(isPresented: $showingBrowserMenu) {
                browserMenuSheet
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
            .sheet(isPresented: $showingSiteToolbox) {
                siteToolboxSheet
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
            // 用 alert 而不是 confirmationDialog：后者会以气泡锚到长按的手势上，
            // 在底部工具条触发时箭头会飘到屏幕中间，位置对不上。
            .alert(
                tabManager.tabs.count > 1
                    ? "关闭全部 \(tabManager.tabs.count) 个标签页？"
                    : "关闭当前标签页？",
                isPresented: $showingCloseAllTabsConfirm
            ) {
                Button(tabManager.tabs.count > 1 ? "关闭全部" : "关闭", role: .destructive) {
                    tabManager.closeAll()
                    tabPreviews.removeAll()
                    TabPreviewStore.prune(keeping: [tabManager.activeTabID] as Set<UUID>)
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("会保留一个新的空白标签页，已缓存的网页快照一并清空。")
            }
            .sheet(isPresented: $showingTabOverview) {
                tabOverviewSheet
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
            .navigationDestination(isPresented: $showingTVBox) {
                TVBoxSourceView(downloadQueue: downloadQueue, onOpenDownloads: { showingDownloads = true }, onOpenFiles: { showingFiles = true })
            }
            .fullScreenCover(isPresented: $showingReader) {
                ReaderHomeView()
            }
            .sheet(item: $editingHomeShortcut) { shortcut in
                BrowserShortcutEditor(shortcut: shortcut, suggestions: shortcutSuggestions) { updated in
                    var items = homeShortcuts
                    if let index = items.firstIndex(where: { $0.id == updated.id }) {
                        items[index] = updated
                    } else {
                        items.append(updated)
                    }
                    saveHomeShortcuts(items)
                } onDelete: { id in
                    // 内置入口不给删：TVBox 和阅读删掉后 App 里就再没有别的路进去了。
                    let remaining = homeShortcuts.filter { $0.id != id }
                    guard remaining.contains(where: { $0.isTVBox }),
                          remaining.contains(where: { $0.isReader == true }) else { return }
                    saveHomeShortcuts(remaining)
                }
            }
        }
    }

    private var browserAddressBar: some View {
        HStack(spacing: 10) {
            // 小锁既是连接状态，也是站点工具箱的入口：桌面版、去 m. 前缀、缩放都在里面，
            // 不用再走「菜单 → 设置 → 页面显示」三层。编辑地址或无页面时不响应。
            Button {
                tapFeedback()
                showingSiteToolbox = true
            } label: {
                Image(systemName: addressBarLeadingSymbol)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(addressBarLeadingTint)
                    .frame(width: 28, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(addressBarFocused || currentPageURL == nil)
            .accessibilityLabel("站点设置")
            ZStack(alignment: .leading) {
                TextField("搜索或输入网址", text: Binding(
                    get: { addressBarDisplayValue },
                    set: { browserAddress = $0 }
                ))
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .focused($addressBarFocused)
                    .onChange(of: addressBarFocused) { focused in
                        // 进入编辑时也按同一套格式回填，避免出现 https://host/ 这种多余斜杠。
                        if focused, let url = currentPageURL {
                            browserAddress = Self.addressText(url.absoluteString)
                        }
                    }
                    .onSubmit {
                        // Submitting ends the edit session, so subsequent navigation
                        // callbacks may update the field again.
                        addressBarFocused = false
                        loadBrowserAddress()
                    }
                // TextField 自己会吃掉长按（弹放大镜和选择菜单），未编辑时盖一层透明层接管：
                // 轻点进入编辑，长按直接复制当前网页地址。
                if !addressBarFocused {
                    Color.clear
                        .frame(maxWidth: .infinity, minHeight: 24)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            browserAddress = currentPageURL?.absoluteString ?? browserAddress
                            addressBarFocused = true
                        }
                        .onLongPressGesture(minimumDuration: 0.55) {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            copyCurrentPageURL()
                        }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if browserController.isLoading {
                Button {
                    tapFeedback()
                    browserController.stopLoading()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 34, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleStyle())
            } else {
                Button {
                    tapFeedback()
                    refreshSpin.toggle()
                    browserController.reload()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { refreshSpin = false }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(refreshSpin ? 360 : 0))
                        .animation(refreshSpin ? .linear(duration: 0.55) : nil, value: refreshSpin)
                        .frame(width: 34, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleStyle())
                .disabled(currentPageURL == nil)
            }
            // 书签图标：点按看书签列表（起始页也要能进），长按收藏/取消收藏当前页。
            // 起始页 currentPageURL 为 nil，之前这里把点按一起 guard 掉了，图标看着能点却毫无反应。
            Image(systemName: currentPageIsBookmarked ? "bookmark.fill" : "bookmark")
                .frame(width: 34, height: 44)
                .contentShape(Rectangle())
                .onTapGesture {
                    tapFeedback()
                    showingBookmarks = true
                }
                .onLongPressGesture(minimumDuration: 0.45) {
                    guard currentPageURL != nil else { return }
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    toggleCurrentBookmark()
                }
                .accessibilityLabel(currentPageURL == nil
                                    ? "书签"
                                    : (currentPageIsBookmarked ? "已收藏，长按取消收藏" : "书签，长按收藏本页"))
                .accessibilityAddTraits(.isButton)
        }
        .font(.system(size: 16))
        .padding(.horizontal, 14)
        // 起始页这条栏是唯一的输入入口，所以它高一点；进入网页后收回普通地址栏。
        // 两态是同一条栏改高度，不是两个控件切换，动画才能连续。
        .frame(height: browserController.isShowingStartPage ? 56 : 46)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
        .overlay(Capsule().stroke(Color(uiColor: .separator).opacity(0.45)))
        // 动画挂在最外层：胶囊底和描边都在它内部，高度变化时三者一起走，不会边框先跳。
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: browserController.isShowingStartPage)
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    @ViewBuilder
    private var browserProgressBar: some View {
        if browserController.showsNavigationProgress {
            ProgressView(value: browserController.estimatedProgress)
                .progressViewStyle(.linear)
                .tint(.blue)
                .frame(height: 2)
                .padding(.horizontal, 14)
                .padding(.top, -5)
                .padding(.bottom, 3)
        }
    }

    private var browserContentArea: some View {
        ZStack {
            // 每次换标签换一个 identity，靠 transition 做「新标签打开」的动作；
            // 外层再包一层 ZStack，动画期间新旧两帧重叠在同一格里，不会挤动工具栏。
            ZStack {
                browserWebView

            if browserController.isColdStarting {
                coldStartPlaceholder
                    // 网页先淡入，占位晚 0.06s 再退，两层重叠着，慢站也不会闪白。
                    .transition(.asymmetric(
                        insertion: .identity,
                        removal: .opacity.animation(.easeOut(duration: 0.22).delay(0.06))
                    ))
                    .allowsHitTesting(false)
            }

            if let failure = browserController.failure,
               !browserController.isColdStarting,
               !browserController.isShowingStartPage {
                navigationFailureCard(failure)
                    .transition(.opacity)
            }

            if browserController.isShowingStartPage {
                browserStartPage
            }
            }
            .id(tabManager.activeTabID.uuidString + browserController.webViewID.uuidString)
            .transition(tabTransition)
        }
        .animation(.easeInOut(duration: 0.22), value: browserController.isColdStarting)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .overlay(alignment: .bottom) {
            if let toast = downloadToast {
                downloadToastBanner(toast)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .overlay(alignment: .top) {
            if let blocked = browserController.blockedNavigation {
                blockedDomainBanner(blocked)
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
    }

    /// 网页本体：BrowserView 的参数和闭包单独放一份，别和页面骨架挤在同一个表达式里。
    private var browserWebView: some View {
        BrowserView(
        address: browserAddress,
        controller: browserController,
        onCapture: addCandidate,
        onAddressChange: { value in
            // Page navigation callbacks must never overwrite what the user is
            // typing. While the address field is focused, only the tab state and
            // visit history are updated; the field keeps the pending input.
            if !addressBarFocused {
                browserAddress = value
            }
            let title = browserController.webView?.title ?? URL(string: value)?.host ?? value
            tabManager.update(tabManager.activeTabID, url: value, title: title)
            if let url = URL(string: value), ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                library.recordVisit(url: url, title: title)
            }
        },
        onNewTab: { url in
            openNewTabFromLink(url)
        },
        onAdPicker: { action, selector, count in
            handleAdPickerEvent(action, selector, count)
        },
        onFileDownload: { request in
            // 主文档是 zip/ipa 时浏览器层已经取消导航，这里先弹确认框让用户改名，确认后才入队。
            presentFileDownload(request)
        },
        isSniffingEnabled: hlsSniffingEnabled,
        isVideoSniffingEnabled: videoSniffingEnabled,
        isAdRedirectBlockingEnabled: adRedirectBlockingEnabled,
        isPopupBlockingEnabled: popupBlockingEnabled,
        adRuleEngine: adRuleEngine,
        isDesktopMode: tabManager.activeTab.desktopMode,
        stripMobilePrefix: tabManager.activeTab.stripMobilePrefix,
        zoomLevel: tabManager.activeTab.zoomLevel,
        showConsole: tabManager.activeTab.showConsole,
        userAgentMode: tabManager.activeTab.userAgentMode,
        customUserAgent: tabManager.activeTab.customUserAgent
    )
    // 冷启动时网页是空的，先藏起来，等页面真正开始呈现再淡入。
    .opacity(browserController.isColdStarting ? 0 : 1)
    .animation(.easeOut(duration: 0.22), value: browserController.isColdStarting)
    .overlay(alignment: adPickerBarAtBottom ? .bottom : .top) {
        if adPicking {
            adPickerBar
                .transition(.move(edge: adPickerBarAtBottom ? .bottom : .top).combined(with: .opacity))
        }
    }
    }

    // MARK: - 起始页配色

    /// 起始页底色。系统的 .systemGroupedBackground 在夜间是纯黑 #000，OLED 上显得太"陷"，
    /// 这里按设计稿给 #0C0D10；日间仍是分组灰 #F2F2F7。
    private static let startPageBackground = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.047, green: 0.051, blue: 0.063, alpha: 1)
            : UIColor(red: 0.949, green: 0.953, blue: 0.961, alpha: 1)
    }

    /// 快捷入口的图标块：夜间 #16181D，比底色亮一档；日间纯白压在灰底上。
    private static let shortcutTile = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.086, green: 0.094, blue: 0.114, alpha: 1)
            : .white
    }

    /// 起始页：快捷入口网格。
    private func activateHomeShortcut(_ shortcut: BrowserShortcut) {
        if isEditingHomeShortcuts {
            editingHomeShortcut = shortcut
            return
        }
        if shortcut.isTVBox {
            showingTVBox = true
        } else if shortcut.isReader == true {
            showingReader = true
        } else if shortcut.url == "app://downloads" {
            showingDownloads = true
        } else if shortcut.url == "app://files" {
            showingFiles = true
        } else if shortcut.url == "app://bookmarks" {
            showingBookmarks = true
        } else if let url = URL(string: shortcut.url) {
            browserAddress = url.absoluteString
            // 和地址栏提交走同一条路：空标签页先亮占位，别一点就白屏。
            openAddress(url)
        }
    }

    private var browserStartPage: some View {
        ScrollView {
            VStack(spacing: 22) {
                HStack {
                    Text("快捷入口").font(.system(size: 16, weight: .semibold))
                    Spacer()
                    // 入口是长按图标，这里不再常驻一个「编辑」按钮；
                    // 编辑态才留一个明确的出口，否则用户只能靠猜怎么退出。
                    if isEditingHomeShortcuts {
                        Button("完成") {
                            withAnimation(.easeInOut(duration: 0.2)) { isEditingHomeShortcuts = false }
                        }.font(.subheadline.weight(.medium))
                    }
                }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 28), count: 4), spacing: 24) {
                    ForEach(homeShortcuts) { shortcut in
                        VStack(spacing: 7) {
                            Image(systemName: shortcut.icon)
                                .font(.system(size: 25))
                                .foregroundStyle(.primary)
                                // 图标块铺满整列，列宽就是格子：原来图标 54 而列宽 78，
                                // 两侧各空 17 看着像浮在留白里。
                                .frame(maxWidth: .infinity)
                                .frame(height: 62)
                                .background(Color(uiColor: Self.shortcutTile),
                                            in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .strokeBorder(Color(uiColor: .separator).opacity(0.45), lineWidth: 0.5))
                            Text(shortcut.title)
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                        // 原来外面套的是 Button：Button 自带按压手势会吞掉长按，
                        // onLongPressGesture 挂在 Button 上基本不会触发。这里换成普通视图，
                        // 轻点走原动作、按住 0.45s 进编辑。
                        .onTapGesture { activateHomeShortcut(shortcut) }
                        .onLongPressGesture(minimumDuration: 0.45) {
                            guard !isEditingHomeShortcuts else { return }
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            withAnimation(.easeInOut(duration: 0.2)) { isEditingHomeShortcuts = true }
                        }
                        // 拖拽只在编辑态注册，否则它自己的长按会和上面抢手势。
                        .draggableWhen(isEditingHomeShortcuts, shortcut.id.uuidString)
                        .dropDestination(for: String.self) { values, _ in
                            guard isEditingHomeShortcuts, let raw = values.first,
                                  let sourceID = UUID(uuidString: raw) else { return false }
                            moveHomeShortcut(sourceID, before: shortcut.id)
                            return true
                        }
                    }
                    ForEach(0..<max(0, 8 - homeShortcuts.count), id: \.self) { _ in
                        Button {
                            editingHomeShortcut = BrowserShortcut(title: "", icon: "globe", url: "", isTVBox: false)
                        } label: {
                            VStack(spacing: 7) {
                                Image(systemName: "plus")
                                    .font(.system(size: 25))
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 62)
                                    .background(Color(uiColor: Self.shortcutTile),
                                                in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                                        .strokeBorder(Color(uiColor: .separator).opacity(0.45), lineWidth: 0.5))
                                Text("添加")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                        }.buttonStyle(.plain)
                    }
                    if homeShortcuts.count >= 8 && isEditingHomeShortcuts {
                        Button {
                            editingHomeShortcut = BrowserShortcut(title: "", icon: "globe", url: "", isTVBox: false)
                        } label: {
                            VStack(spacing: 7) {
                                Image(systemName: "plus")
                                    .font(.system(size: 25))
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 62)
                                    .background(Color(uiColor: Self.shortcutTile),
                                                in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                                        .strokeBorder(Color(uiColor: .separator).opacity(0.45), lineWidth: 0.5))
                                Text("添加")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                        }.buttonStyle(.plain)
                    }
                }
                if isEditingHomeShortcuts {
                    Text("拖动可排序；点图标修改或删除；点空白处退出。")
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 60)
            .padding(.bottom, 28)
            // 编辑态点空白退出：入口是长按，出口得留一个不用找的地方。
            .contentShape(Rectangle())
            .onTapGesture {
                guard isEditingHomeShortcuts else { return }
                withAnimation(.easeInOut(duration: 0.2)) { isEditingHomeShortcuts = false }
            }
        }
        // 两套底色都由 startPageBackground 给：夜间不再是纯黑，日间是分组灰。
        .background(Color(uiColor: Self.startPageBackground))
    }

    private var browserBottomBar: some View {
        HStack(spacing: 0) {
            browserTool("chevron.left", disabled: !browserController.canGoBack) { browserController.goBack() }
            browserTool("chevron.right", disabled: !browserController.canGoForward) { browserController.goForward() }
            browserTool("house") { openHomePage() }
            Button {
                tapFeedback()
                captureTabPreviews()
                showingTabOverview = true
            } label: {
                ZStack {
                    Image(systemName: "square")
                        .font(.system(size: 19, weight: .medium))
                    if tabManager.tabs.count > 1 {
                        Text("\(tabManager.tabs.count)")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.primary)
                            .minimumScaleFactor(0.7)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleStyle())
            // 长按标签图标：一键关掉全部标签，先确认再动手。
            .highPriorityGesture(
                LongPressGesture(minimumDuration: 0.5).onEnded { _ in
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    showingCloseAllTabsConfirm = true
                }
            )
            .accessibilityLabel("标签页，共 \(tabManager.tabs.count) 个，长按可关闭全部")
            Button {
                tapFeedback()
                showingBrowserMenu = true
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 19, weight: .medium))
                        .frame(maxWidth: .infinity, minHeight: 48)
                    if !candidates.isEmpty {
                        Circle().fill(.blue).frame(width: 7, height: 7).offset(x: -12, y: 9)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleStyle())
        }
        .padding(.horizontal, 8)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) {
            Rectangle().fill(Color(uiColor: .separator).opacity(0.2)).frame(height: 0.5)
        }
    }

    private var browserCandidatesSheet: some View {
        NavigationStack {
            List {
                if candidates.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "dot.radiowaves.left.and.right").font(.largeTitle).foregroundStyle(.secondary)
                        Text("暂未发现视频").font(.headline)
                        Text("播放网页中的视频后，识别到的资源会显示在这里。")
                            .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }.frame(maxWidth: .infinity).padding(.vertical, 28)
                } else {
                    ForEach(sortedCandidates, id: \.absoluteString) { url in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Image(systemName: "film").foregroundStyle(.blue)
                                Text(url.lastPathComponent.isEmpty ? "视频流" : url.lastPathComponent)
                                    .font(.subheadline.weight(.semibold)).lineLimit(1)
                                Spacer()
                                if url.pathExtension.lowercased() == "m3u8" {
                                    Button("解析") {
                                        AppDiagnostics.shared.log("UI", "点击解析 HLS 候选 url=\(AppDiagnostics.safeURL(url))")
                                        let cookies = candidateCookies[candidateKey(url)] ?? []
                                        showingBrowserCandidates = false
                                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                            inspect(url, cookies: cookies)
                                        }
                                    }.buttonStyle(.borderedProminent).controlSize(.small)
                                }
                            }
                            Text(url.host ?? url.absoluteString).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            Text(candidateMetadata[candidateKey(url)] ?? "正在识别…")
                                .font(.caption).foregroundStyle(.secondary)
                            HStack {
                                Button {
                                    AppDiagnostics.shared.log("UI", "点击复制嗅探地址")
                                    UIPasteboard.general.string = url.absoluteString
                                } label: {
                                    Label("复制地址", systemImage: "doc.on.doc")
                                }.buttonStyle(.bordered).controlSize(.small)
                                Button {
                                    let cookies = candidateCookies[candidateKey(url)] ?? []
                                    AppDiagnostics.shared.log("PLAYER", "从嗅探列表直接播放 url=\(AppDiagnostics.safeURL(url))")
                                    showingBrowserCandidates = false
                                    let metadata = candidateMetadata[candidateKey(url)] ?? ""
                                    let isHLS = metadata.hasPrefix("主播放列表") || metadata.hasPrefix("媒体播放列表")
                                    let isDirect = metadata.hasPrefix("普通视频直链")
                                    openPlayer(
                                        url,
                                        cookies: cookies,
                                        referrer: currentPageURL,
                                        downloadAction: (isHLS || isDirect) ? {
                                            if isHLS {
                                                downloadQueue.enqueueHLS(url, cookies: cookies, fileName: downloadTitle(for: url), stripMarkedAds: hlsDownloadStripMarkedAds)
                                            } else {
                                                downloadQueue.enqueueDirect(url, cookies: cookies, referrer: downloadReferrer(for: url), fileName: downloadTitle(for: url))
                                            }
                                        } : nil
                                    )
                                } label: { Label("播放", systemImage: "play.fill") }
                                    .buttonStyle(.borderedProminent).controlSize(.small)
                                if (candidateMetadata[candidateKey(url)] ?? "").hasPrefix("普通视频直链") {
                                    Button {
                                        AppDiagnostics.shared.log("UI", "点击下载普通视频 url=\(AppDiagnostics.safeURL(url))")
                                        showingBrowserCandidates = false
                                        startDirectVideoDownload(url, cookies: candidateCookies[candidateKey(url)] ?? [])
                                    } label: { Label("下载", systemImage: "arrow.down.circle") }
                                        .buttonStyle(.bordered).controlSize(.small)
                                }
                            }.font(.caption)
                        }.padding(.vertical, 5)
                    }
                }
            }
            .navigationTitle("视频嗅探")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("关闭") { showingBrowserCandidates = false } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("清空") {
                        candidates.removeAll()
                        candidateCookies.removeAll()
                        candidateMetadata.removeAll()
                        candidateSizes.removeAll()
                        candidateTitles.removeAll()
                        candidatePages.removeAll()
                    }.disabled(candidates.isEmpty)
                }
            }
        }
    }

    /// 工具箱各段单独成属性：整段塞进 List 的 body 里时，编译器会放弃类型检查。
    private var siteInfoSection: some View {
        Section {
            LabeledContent("站点", value: currentPageURL?.host ?? "未加载页面")
            LabeledContent("连接", value: isSecurePage ? "HTTPS 加密" : "未加密")
            HStack {
                Text("Cookie")
                Spacer(minLength: 12)
                Text(siteCookieSummary)
                    .foregroundStyle(.secondary)
            }
            // 长按整行把本站 Cookie 复制成请求头格式：name=value; name2=value2
            .contentShape(Rectangle())
            .onLongPressGesture(minimumDuration: 0.5) {
                copySiteCookies()
            }
            if let siteCookieCopyHint {
                Text(siteCookieCopyHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("本站")
        }
}

    private var pageDisplaySection: some View {
        Section {
            Toggle("桌面版网站", isOn: activeDesktopModeBinding)
            Toggle("桌面版时去除 m. 前缀", isOn: activeStripMobilePrefixBinding)
                .disabled(!tabManager.activeTab.desktopMode)
            HStack {
                Text("网页缩放")
                Spacer(minLength: 12)
                Button {
                    stepBrowserZoom(by: -0.1)
                } label: {
                    Image(systemName: "minus.circle")
                }
                .disabled(tabManager.activeTab.zoomLevel <= 0.5)
                Text("\(Int((tabManager.activeTab.zoomLevel * 100).rounded()))%")
                    .monospacedDigit()
                    .frame(minWidth: 46)
                Button {
                    stepBrowserZoom(by: 0.1)
                } label: {
                    Image(systemName: "plus.circle")
                }
                .disabled(tabManager.activeTab.zoomLevel >= 2.0)
            }
            Button("恢复 100%") {
                tabManager.setZoom(tabID: tabManager.activeTabID, zoomLevel: 1)
                applyBrowserZoom()
            }
            .font(.subheadline)
            .disabled(tabManager.activeTab.zoomLevel == 1)
        } header: {
            Text("页面显示")
        }
    }

    private var hiddenRulesSection: some View {
        Section {
            if let host = currentPageURL?.host, !host.isEmpty {
                Button {
                    AppDiagnostics.shared.log("UI", "站点工具箱：点选隐藏元素")
                    startAdPicking()
                } label: {
                    settingsRow("点选隐藏元素", "点一下要隐藏的整块，按本站保存", "eye.slash")
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                NavigationLink {
                    SiteHiddenRulesView(host: host,
                                        store: AdBlockStore.shared,
                                        count: $siteHiddenRuleCount)
                } label: {
                    HStack {
                        Text("本站隐藏规则")
                        Spacer(minLength: 12)
                        Text(siteHiddenRuleCount > 0 ? "\(siteHiddenRuleCount) 条" : "无")
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                HStack {
                    Text("本站隐藏规则")
                    Spacer(minLength: 12)
                    Text("未加载页面").foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("元素隐藏")
        }
    }

    private var mediaSniffSection: some View {
        Section {
            if let host = currentPageURL?.host, !host.isEmpty {
                Toggle("本站不嗅探", isOn: videoSniffBlacklistBinding(for: host))
            }
        } header: {
            Text("媒体嗅探")
        }
    }

    private var debugSection: some View {
        Section {
            Toggle("网页控制台", isOn: activeConsoleBinding)
        } header: {
            Text("调试")
        }
    }

    /// 站点工具箱：点地址栏左侧的小锁打开。
    /// 桌面版 / 去 m. 前缀 / 网页缩放都在这里，改的都是当前标签（BrowserTab），
    /// 不再从「菜单 → 设置 → 页面显示」三层入口绕。
    private var siteToolboxSheet: some View {
        NavigationStack {
            List {
                siteInfoSection
                userAgentSection
                pageDisplaySection
                hiddenRulesSection
                mediaSniffSection
                debugSection
            }
            .navigationTitle("站点工具箱")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showingSiteToolbox = false }
                }
            }
            .onAppear {
                siteCookieCopyHint = nil
                siteHiddenRuleCount = siteHiddenRulesForCurrentHost.count
                userAgentDraft = tabManager.activeTab.customUserAgent
                loadSiteCookies()
            }
        }
    }

    /// 当前站点已保存的隐藏规则（`host##selector`）。工具箱只列本站，不牵连其它站。
    private var siteHiddenRulesForCurrentHost: [String] {
        guard let host = currentPageURL?.host?.lowercased(), !host.isEmpty else { return [] }
        let prefix = host + "##"
        return adStore.customRules.filter { $0.lowercased().hasPrefix(prefix) }
    }

    /// 站点工具箱里的「本站隐藏规则」子页：只列本站规则并可左滑删除，新增仍走点选。
    /// 单独订阅 AdBlockStore——主视图刻意不订阅规则变化，订阅收在这一页，删规则不牵动整个浏览页重绘。
    private struct SiteHiddenRulesView: View {
        let host: String
        @ObservedObject var store: AdBlockStore
        @Binding var count: Int

        private var rules: [String] {
            let prefix = host.lowercased() + "##"
            return store.customRules.filter { $0.lowercased().hasPrefix(prefix) }
        }

        private func selectorText(for rule: String) -> String {
            guard let range = rule.range(of: "##") else { return rule }
            return String(rule[range.upperBound...])
        }

        var body: some View {
            List {
                if rules.isEmpty {
                    Text("本站还没有隐藏规则。")
                        .foregroundStyle(.secondary)
                } else {
                    Section {
                        ForEach(rules, id: \.self) { rule in
                            Text(selectorText(for: rule))
                                .font(.caption.monospaced())
                                .lineLimit(3)
                        }
                        .onDelete { offsets in
                            let targets = offsets.map { rules[$0] }
                            targets.forEach { store.removeCustomRule($0) }
                            count = rules.count
                            AppDiagnostics.shared.log("ADBLOCK", "删除本站隐藏规则 host=\(host) 共\(targets.count)条")
                        }
                    } footer: {
                        Text("左滑删除。删除后页面按新规则重载，被隐藏的元素会重新显示。")
                    }
                }
            }
            .navigationTitle("本站隐藏规则")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { count = rules.count }
        }
    }

    /// 嗅探黑名单管理：只做查看和左滑删除，加入靠工具箱里那个「本站不嗅探」开关。
    private struct VideoSniffBlacklistView: View {
        @AppStorage("videoSniffBlacklistedHosts") private var raw = ""

        private var hosts: [String] {
            raw.split(separator: ",")
                .map { String($0).trimmingCharacters(in: .whitespaces).lowercased() }
                .filter { !$0.isEmpty }
        }

        var body: some View {
            List {
                if hosts.isEmpty {
                    Text("黑名单是空的。")
                        .foregroundStyle(.secondary)
                } else {
                    Section {
                        ForEach(hosts, id: \.self) { host in
                            Text(host)
                                .font(.footnote.monospaced())
                        }
                        .onDelete { offsets in
                            var current = hosts
                            current.remove(atOffsets: offsets)
                            raw = current.joined(separator: ",")
                        }
                    } footer: {
                        Text("左滑删除。移出后该站下次打开时恢复嗅探。")
                    }
                }
            }
            .navigationTitle("嗅探黑名单")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    // MARK: - 元素点选

    private func startAdPicking() {
        guard let host = currentPageURL?.host else { return }
        adPickHost = host
        adPickSelector = ""
        adPickerBarAtBottom = true
        adPickPreviewing = false
        adPickMatchCount = 0
        adPicking = true
        showingBrowserMenu = false
        showingSiteToolbox = false
        browserController.startAdElementPicker()
    }

    private func handleAdPickerEvent(_ action: String, _ selector: String?, _ count: Int) {
        switch action {
        case "ready":
            AppDiagnostics.shared.log("ADBLOCK", "元素点选已进入 host=\(adPickHost)")
        case "preview":
            adPickSelector = selector ?? ""
            adPickPreviewing = false
            adPickMatchCount = count
        case "previewing":
            if let selector, !selector.isEmpty { adPickSelector = selector }
            adPickMatchCount = count
            adPickPreviewing = count > 0
        case "save":
            let picked = selector ?? ""
            if count > 1 {
                pendingAdSaveSelector = picked
                pendingAdSaveCount = count
                showingAdSaveConfirm = true
            } else {
                savePickedElement(picked)
            }
        case "reset":
            // 保存一条后选取器留在页面上继续用：清掉当前选中提示，等下一次点选。
            adPickSelector = ""
            adPickPreviewing = false
            adPickMatchCount = 0
        case "cancel":
            adPickPreviewing = false
            adPickMatchCount = 0
            adPicking = false
        default:
            break
        }
    }

    private func savePickedElement(_ selector: String) {
        let trimmed = selector.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !adPickHost.isEmpty else { return }
        adStore.addCustomRule("\(adPickHost)##\(trimmed)")
        AppDiagnostics.shared.log("ADBLOCK", "已保存元素隐藏规则 host=\(adPickHost) selector=\(trimmed)")
        // 保存后不退出点选：只清掉当前选中的高亮，接着点下一个要隐藏的元素；
        // 规则变化会由 BrowserView 热更新元素脚本，被隐藏的元素稍后自己消失。退出点「取消」。
        browserController.sendAdPickerCommand("saved")
        adPickSelector = ""
        adPickPreviewing = false
        adPickMatchCount = 0
    }

    private func cancelAdPicking() {
        browserController.sendAdPickerCommand("stop")
        adPickPreviewing = false
        adPickMatchCount = 0
        adPicking = false
    }

    private var adPickerBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Text(adPickSelector.isEmpty ? "点一下要隐藏的区域" : adPickSelector)
                    .font(.caption2.monospaced())
                    .lineLimit(2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    adPickerBarAtBottom.toggle()
                } label: {
                    Image(systemName: adPickerBarAtBottom ? "arrow.up.to.line" : "arrow.down.to.line")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 30, height: 24)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(adPickerBarAtBottom ? "把工具条移到顶部" : "把工具条移回底部")
            }
            if adPickMatchCount > 0 {
                Text(adPickMatchCount == 1
                     ? "这一条只会隐藏 1 个元素"
                     : "这一条会隐藏 \(adPickMatchCount) 个元素")
                    .font(.caption2)
                    .foregroundStyle(adPickMatchCount == 1 ? Color.secondary : Color.orange)
            }
            HStack(spacing: 0) {
                adPickerButton("扩大", "plus.magnifyingglass") {
                    browserController.sendAdPickerCommand("parent")
                }
                adPickerButton("缩小", "minus.magnifyingglass") {
                    browserController.sendAdPickerCommand("child")
                }
                adPickerButton(adPickPreviewing ? "收起" : "预览",
                               adPickPreviewing ? "eye.slash" : "eye") {
                    browserController.sendAdPickerCommand("preview")
                }
                adPickerButton("保存", "checkmark") {
                    browserController.sendAdPickerCommand("save")
                }
                adPickerButton("取消", "xmark") {
                    cancelAdPicking()
                }
            }
        }
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color(uiColor: .separator).opacity(0.5), lineWidth: 0.5)
        )
        .padding(.horizontal, 10)
        .padding(.top, adPickerBarAtBottom ? 0 : 8)
        .padding(.bottom, adPickerBarAtBottom ? 8 : 0)
        .alert("这条规则会隐藏 \(pendingAdSaveCount) 个元素", isPresented: $showingAdSaveConfirm) {
            Button("仍然保存", role: .destructive) { savePickedElement(pendingAdSaveSelector) }
            Button("返回调整", role: .cancel) {}
        } message: {
            Text("按当前选择器，页面上有 \(pendingAdSaveCount) 个元素会被隐藏，可能是同结构的其它卡片。可以先用「预览」确认，或用「扩大 / 缩小」调整范围。")
        }
    }

    private func adPickerButton(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 16, weight: .semibold))
                Text(title).font(.caption2)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var browserMenuSheet: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 0) {
                        menuQuickAction("刷新", "arrow.clockwise", enabled: currentPageURL != nil) {
                            browserController.reload()
                            showingBrowserMenu = false
                        }
                        menuQuickAction("复制网址", "doc.on.doc", enabled: currentPageURL != nil) {
                            if let url = currentPageURL { UIPasteboard.general.string = url.absoluteString }
                            showingBrowserMenu = false
                        }
                        menuQuickAction(currentPageIsBookmarked ? "取消收藏" : "收藏本页",
                                        currentPageIsBookmarked ? "bookmark.slash" : "bookmark",
                                        enabled: currentPageURL != nil) {
                            toggleCurrentBookmark()
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                }
                Section {
                    ForEach(orderedMenuItems(browserMenuDownloadOrder, defaults: menuDownloadDefaults), id: \.self) { item in
                        browserMenuRow(item)
                    }
                    .onMove { source, destination in
                        moveMenuItems(source, to: destination, raw: browserMenuDownloadOrder, defaults: menuDownloadDefaults) {
                            browserMenuDownloadOrder = $0
                        }
                    }
                } header: {
                    Text("下载")
                }
                Section {
                    Button {
                        showingBrowserMenu = false
                        showingReader = true
                    } label: {
                        settingsRow("阅读", "书库与漫画", "book")
                    }
                    .buttonStyle(.plain)
                    ForEach(orderedMenuItems(browserMenuRecordOrder, defaults: menuRecordDefaults), id: \.self) { item in
                        browserMenuRow(item)
                    }
                    .onMove { source, destination in
                        moveMenuItems(source, to: destination, raw: browserMenuRecordOrder, defaults: menuRecordDefaults) {
                            browserMenuRecordOrder = $0
                        }
                    }
                } header: {
                    Text("记录与嗅探")
                }
                Section {
                    NavigationLink {
                        diagnosticsSettingsPage
                    } label: {
                        settingsRow("运行状态与日志", "诊断日志 · 重建浏览器", "stethoscope")
                    }
                    NavigationLink {
                        settingsTab
                    } label: {
                        settingsRow("设置", "下载、浏览、服务与关于", "gearshape")
                    }
                } header: {
                    Text("排障与设置")
                }
            }
            .environment(\.editMode, $menuEditMode)
            .listStyle(.insetGrouped)
            .navigationTitle("浏览器菜单")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(menuEditMode == .active ? "完成排序" : "开始排序") {
                        menuEditMode = menuEditMode == .active ? .inactive : .active
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { showingBrowserMenu = false; menuEditMode = .inactive }
                }
            }
        }
    }

    /// 菜单顶部的页面动作：点完直接生效，不再多一层。
    private func menuQuickAction(_ title: String, _ icon: String, enabled: Bool = true,
                                 action: @escaping () -> Void) -> some View {
        Button {
            AppDiagnostics.shared.log("UI", "菜单快捷：\(title)")
            action()
        } label: {
            VStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 19))
                Text(title).font(.caption2).lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(enabled ? Color.primary : Color.secondary)
        .disabled(!enabled)
    }

    private var menuDownloadDefaults: [String] { ["downloads", "files"] }

    private var menuRecordDefaults: [String] { ["history", "bookmarks", "sniff"] }

    @ViewBuilder
    private func browserMenuRow(_ item: String) -> some View {
        switch item {
        case "downloads":
            NavigationLink {
                downloadsTab
            } label: {
                settingsRow("下载管理", "解析与下载任务", "arrow.down.circle.fill")
            }
        case "files":
            NavigationLink {
                filesTab
            } label: {
                settingsRow("已下载文件", "\(localFiles.count) 个文件", "folder")
            }
        case "sniff":
            menuRow("视频嗅探", candidates.isEmpty ? "暂无候选地址" : "\(candidates.count) 个候选地址", "dot.radiowaves.left.and.right") {
                showingBrowserMenu = false
                showingBrowserCandidates = true
            }
        case "history":
            menuRow("历史记录", "\(library.browsingHistory.count) 条记录", "clock.arrow.circlepath") {
                showingBrowserMenu = false
                showingBrowsingHistory = true
            }
        case "bookmarks":
            menuRow("书签", "已收藏 \(library.bookmarks.count) 个页面", "bookmark") {
                showingBrowserMenu = false
                showingBookmarks = true
            }
        default:
            EmptyView()
        }
    }

    private func orderedMenuItems(_ raw: String, defaults: [String]) -> [String] {
        let saved = raw.split(separator: ",").map(String.init)
        return saved.filter { defaults.contains($0) } + defaults.filter { !saved.contains($0) }
    }

    private func moveMenuItems(_ source: IndexSet, to destination: Int, raw: String,
                               defaults: [String], save: (String) -> Void) {
        var items = orderedMenuItems(raw, defaults: defaults)
        items.move(fromOffsets: source, toOffset: destination)
        save(items.joined(separator: ","))
    }

    private func menuRow(_ title: String, _ subtitle: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button {
            AppDiagnostics.shared.log("UI", "点击菜单：\(title)")
            action()
        } label: {
            settingsRow(title, subtitle, icon)
                .contentShape(Rectangle())
                .foregroundStyle(.primary)
        }
        .buttonStyle(.plain)
    }

    private var tabOverviewSheet: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 14) {
                    ForEach(tabManager.tabs) { tab in
                        VStack(alignment: .leading, spacing: 9) {
                            ZStack(alignment: .topTrailing) {
                                if !tab.url.isEmpty, let preview = tabPreviews[tab.id] {
                                    Image(uiImage: preview)
                                        .resizable()
                                        .scaledToFill()
                                        .frame(maxWidth: .infinity)
                                        .frame(height: 112)
                                        .clipped()
                                        .clipShape(RoundedRectangle(cornerRadius: 12))
                                } else {
                                    RoundedRectangle(cornerRadius: 12)
                                        .fill(Color(uiColor: .secondarySystemGroupedBackground))
                                        .frame(height: 112)
                                        .overlay {
                                            VStack(spacing: 7) {
                                                Image(systemName: "safari").font(.system(size: 28)).foregroundStyle(.secondary)
                                                Text(tab.url.isEmpty ? "起始页" : (URL(string: tab.url)?.host ?? tab.url))
                                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                            }.padding(.horizontal, 8)
                                        }
                                }
                                Button {
                                    closeTab(tab.id)
                                } label: {
                                    Image(systemName: "xmark.circle.fill").font(.title3).symbolRenderingMode(.palette)
                                        .foregroundStyle(.white, .gray)
                                }.padding(7)
                            }
                            Text(tab.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                            Text(tab.url.isEmpty ? "新标签页" : tab.url)
                                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .padding(9)
                        .background(tab.id == tabManager.activeTabID ? Color.blue.opacity(0.10) : Color(uiColor: .secondarySystemGroupedBackground),
                                    in: RoundedRectangle(cornerRadius: 16))
                        .overlay(RoundedRectangle(cornerRadius: 16).stroke(tab.id == tabManager.activeTabID ? Color.blue.opacity(0.5) : .clear, lineWidth: 1))
                        .contentShape(RoundedRectangle(cornerRadius: 16))
                        .onTapGesture {
                            switchTab(tab)
                            showingTabOverview = false
                        }
                        .contextMenu {
                            Button("关闭标签页", role: .destructive) { closeTab(tab.id) }
                            Button("关闭其他标签页") { tabManager.closeOthers(keeping: tab.id) }
                        }
                        .gesture(DragGesture(minimumDistance: 30).onEnded { value in
                            if abs(value.translation.width) > 80 { closeTab(tab.id) }
                        })
                    }
                    Button {
                        openBlankTab()
                    } label: {
                        VStack(spacing: 12) {
                            Image(systemName: "plus").font(.system(size: 28, weight: .medium))
                            Text("新建标签页").font(.subheadline.weight(.medium))
                        }
                        .frame(maxWidth: .infinity, minHeight: 158)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
                    }.buttonStyle(.plain)
                }.padding()
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("标签页（\(tabManager.tabs.count)）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("完成") { showingTabOverview = false } } }
        }
    }

    private func captureTabPreviews() {
        for tab in tabManager.tabs {
            // 起始页 / 空白页抓下来就是一张纯白图，标签卡上很丑也很刺眼，直接跳过。
            if tab.url.isEmpty || tab.controller.isShowingStartPage {
                tabPreviews[tab.id] = nil
                continue
            }
            guard let webView = tab.controller.webView else { continue }
            webView.takeSnapshot(with: nil) { image, _ in
                // 切后台时快照可能拿到空图，别把上一张好的覆盖掉。
                guard let image, image.size.width > 1, image.size.height > 1 else { return }
                DispatchQueue.main.async {
                    tabPreviews[tab.id] = image
                    TabPreviewStore.save(image, for: tab.id)
                }
            }
        }
    }

    private var moreTab: some View {
        NavigationStack {
            List {
                Section("管理") {
                    NavigationLink { downloadsTab } label: { Label("下载管理", systemImage: "arrow.down.circle") }
                    NavigationLink { filesTab } label: { Label("文件管理", systemImage: "folder") }
                }
                Section("设置") {
                    NavigationLink { settingsTab } label: { Label("设置", systemImage: "gearshape") }
                }
                Section("关于") {
                    LabeledContent("应用版本", value: BuildIdentity.appVersion)
                    LabeledContent("内部版本", value: BuildIdentity.internalVersion)
                    LabeledContent("构建编号", value: BuildIdentity.buildNumber)
                    LabeledContent("Git Commit", value: BuildIdentity.commit)
                    LabeledContent("浏览器内核", value: "WKWebView")
                    Button {
                        BuildIdentity.copyToPasteboard()
                    } label: {
                        Label("复制完整构建信息", systemImage: "doc.on.doc")
                    }
                }
            }
            .navigationTitle("更多")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    /// 应用当前标签的缩放。取值走 BrowserTab，注入用「当前活动标签的 WebView」。
    private func applyBrowserZoom() {
        let script = "document.documentElement.style.zoom = '\(tabManager.activeTab.zoomLevel)'"
        browserController.webView?.evaluateJavaScript(script, completionHandler: nil)
    }

    /// 面板里的加/减/重置：先写标签状态，再立刻注入一次（不用等下一轮界面刷新）。
    private func stepBrowserZoom(by delta: Double) {
        let current = tabManager.activeTab.zoomLevel
        // 10% 一档：浮点累加会跑出 1.2000000000000002，按一位小数收一下。
        let target = ((current + delta) * 10).rounded() / 10
        tabManager.setZoom(tabID: tabManager.activeTabID, zoomLevel: target)
        applyBrowserZoom()
    }

    /// 本站 Cookie 的数量摘要。0 条时写「无」，免得空着看不出是没取到还是真没有。
    private var siteCookieSummary: String {
        siteCookies.isEmpty ? "无" : "\(siteCookies.count) 条"
    }

    /// 取当前标签 WebView 的 Cookie，只留域名能覆盖当前站点的条目。
    /// getAllCookies 的回调不保证在主线程，统一回主线程写状态。
    private func loadSiteCookies() {
        guard let host = currentPageURL?.host?.lowercased(), !host.isEmpty else {
            siteCookies = []
            return
        }
        let store = browserController.webView?.configuration.websiteDataStore
            ?? WKWebsiteDataStore.default()
        store.httpCookieStore.getAllCookies { cookies in
            let matched = cookies.filter { cookie in
                let raw = cookie.domain.lowercased()
                let domain = raw.hasPrefix(".") ? String(raw.dropFirst()) : raw
                return !domain.isEmpty && (host == domain || host.hasSuffix("." + domain))
            }
            DispatchQueue.main.async {
                siteCookies = matched.sorted { $0.name < $1.name }
            }
        }
    }

    /// 长按 Cookie 行：复制成请求头格式 `name=value; name2=value2`，可直接贴进抓包工具。
    private func copySiteCookies() {
        guard !siteCookies.isEmpty else {
            siteCookieCopyHint = "本站没有 Cookie"
            return
        }
        UIPasteboard.general.string = siteCookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        siteCookieCopyHint = "已复制 \(siteCookies.count) 条"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { siteCookieCopyHint = nil }
    }

    private var browsingHistorySheet: some View {
        NavigationStack {
            Group {
                if library.browsingHistory.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "clock.arrow.circlepath").font(.system(size: 40)).foregroundStyle(.tertiary)
                        Text("暂无浏览记录").font(.headline)
                        Text("访问过的网页会自动保存在这里。").font(.subheadline).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(library.browsingHistory) { entry in
                            Button {
                                openLibraryPage(entry.url)
                                showingBrowsingHistory = false
                            } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(entry.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                                    Text(entry.url).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                    Text(entry.visitedAt.formatted(date: .numeric, time: .shortened))
                                        .font(.caption2).foregroundStyle(.tertiary)
                                }.padding(.vertical, 3)
                            }.buttonStyle(.plain)
                            .swipeActions {
                                Button(role: .destructive) { library.removeBrowsingVisit(entry.id) } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                    }.listStyle(.insetGrouped)
                }
            }
            .navigationTitle("浏览历史")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { showingBrowsingHistory = false }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("清空", role: .destructive) { library.clearBrowsingHistory() }
                        .disabled(library.browsingHistory.isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
    }

    private var browserBookmarksSheet: some View {
        NavigationStack {
            Group {
                if library.bookmarks.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "bookmark").font(.system(size: 40)).foregroundStyle(.tertiary)
                        Text("还没有书签").font(.headline)
                        Text("浏览网页时点地址栏旁的书签图标即可收藏，也可以从浏览器导入。")
                            .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        Button("从浏览器导入") { showingBookmarkImporter = true }
                            .buttonStyle(.bordered)
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(library.bookmarkFolders) { folder in
                            let items = library.bookmarks.filter { $0.folderID == folder.id }
                            if !items.isEmpty {
                                Section {
                                    ForEach(items) { bookmarkRow($0) }
                                } header: {
                                    HStack {
                                        Text(folder.name)
                                        Spacer()
                                        Menu {
                                            Button("重命名") {
                                                editingFolderID = folder.id
                                                editingFolderName = folder.name
                                            }
                                            Button("删除文件夹", role: .destructive) {
                                                library.deleteFolder(folder.id)
                                            }
                                        } label: {
                                            Image(systemName: "ellipsis").font(.caption)
                                        }
                                    }
                                }
                            }
                        }
                        let loose = library.bookmarks.filter { $0.folderID == nil }
                        if !loose.isEmpty {
                            Section(library.bookmarkFolders.isEmpty ? "全部书签" : "未分类") {
                                ForEach(loose) { bookmarkRow($0) }
                            }
                        }
                    }.listStyle(.insetGrouped)
                }
            }
            .navigationTitle("书签")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { showingBookmarks = false }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button(currentPageIsBookmarked ? "取消收藏" : "收藏本页") { toggleCurrentBookmark() }
                            .disabled(currentPageURL == nil)
                        Divider()
                        Button("新建文件夹", systemImage: "folder.badge.plus") {
                            newBookmarkFolderName = ""
                            showingNewBookmarkFolder = true
                        }
                        Button("导入书签", systemImage: "square.and.arrow.down") {
                            showingBookmarkImporter = true
                        }
                        Button("导出书签", systemImage: "square.and.arrow.up") {
                            bookmarkExportText = BookmarkTransfer.exportHTML(
                                bookmarks: library.bookmarks,
                                folders: library.bookmarkFolders
                            )
                            showingBookmarkExporter = true
                        }
                        .disabled(library.bookmarks.isEmpty)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
        }
        .presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
        .alert(
            "重命名文件夹",
            isPresented: Binding(
                get: { editingFolderID != nil },
                set: { if !$0 { editingFolderID = nil } }
            )
        ) {
            TextField("文件夹名称", text: $editingFolderName)
            Button("保存") {
                let name = editingFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
                if let id = editingFolderID, !name.isEmpty { library.renameFolder(id, to: name) }
                editingFolderID = nil
            }
            Button("取消", role: .cancel) { editingFolderID = nil }
        }
        .alert("新建文件夹", isPresented: $showingNewBookmarkFolder) {
            TextField("文件夹名称", text: $newBookmarkFolderName)
            Button("创建") {
                let name = newBookmarkFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty { library.createFolder(name: name) }
            }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog(
            "移动到",
            isPresented: Binding(
                get: { movingBookmarkID != nil },
                set: { if !$0 { movingBookmarkID = nil } }
            ),
            titleVisibility: .visible
        ) {
            ForEach(library.bookmarkFolders) { folder in
                Button(folder.name) {
                    if let id = movingBookmarkID { library.moveBookmark(id, to: folder.id) }
                    movingBookmarkID = nil
                }
            }
            Button("未分类") {
                if let id = movingBookmarkID { library.moveBookmark(id, to: nil) }
                movingBookmarkID = nil
            }
            Button("取消", role: .cancel) { movingBookmarkID = nil }
        }
        .fileImporter(
            isPresented: $showingBookmarkImporter,
            allowedContentTypes: [.html, .json, .plainText],
            allowsMultipleSelection: false
        ) { result in
            handleBookmarkImport(result)
        }
        .fileExporter(
            isPresented: $showingBookmarkExporter,
            document: BookmarkHTMLDocument(text: bookmarkExportText),
            contentType: .html,
            defaultFilename: "bookmarks"
        ) { result in
            if case .success = result {
                bookmarkTransferNote = "书签已导出，可以导入到 Safari、Chrome 或 Edge。"
            }
        }
        .alert(
            bookmarkTransferNote ?? "",
            isPresented: Binding(
                get: { bookmarkTransferNote != nil },
                set: { if !$0 { bookmarkTransferNote = nil } }
            )
        ) {
            Button("好", role: .cancel) { bookmarkTransferNote = nil }
        }
    }

    @ViewBuilder
    private func bookmarkRow(_ bookmark: BrowserBookmark) -> some View {
        Button {
            openLibraryPage(bookmark.url)
            showingBookmarks = false
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                Text(bookmark.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(bookmark.url).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }.padding(.vertical, 4)
        }
        .buttonStyle(.plain)
        .swipeActions {
            Button(role: .destructive) { library.removeBookmark(bookmark.id) } label: {
                Label("删除", systemImage: "trash")
            }
            Button {
                movingBookmarkID = bookmark.id
            } label: {
                Label("移动", systemImage: "folder")
            }
            .tint(.blue)
        }
    }

    private func handleBookmarkImport(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first else { return }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            bookmarkTransferNote = "读取文件失败"
            return
        }
        let text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1)
            ?? ""
        guard !text.isEmpty else {
            bookmarkTransferNote = "文件编码无法识别"
            return
        }
        let items = BookmarkTransfer.parseHTML(text)
        guard !items.isEmpty else {
            bookmarkTransferNote = "没有解析到书签，确认是浏览器导出的 HTML 书签文件"
            return
        }
        let outcome = library.importBookmarks(items)
        var note = "导入 \(outcome.added) 条"
        if outcome.skipped > 0 { note += "，跳过 \(outcome.skipped) 条重复" }
        if outcome.folders > 0 { note += "，新建 \(outcome.folders) 个文件夹" }
        bookmarkTransferNote = note
    }

    private func openLibraryPage(_ value: String) {
        guard let url = URL(string: value) else { return }
        browserAddress = url.absoluteString
        browserController.load(url)
    }

    private func tapFeedback() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    /// 网页在 App 里打不开时，让用户在 Safari 里再试一次。
    private func openCurrentPageInSafari() {
        guard let url = browserController.lastRequestedURL ?? currentPageURL else { return }
        UIApplication.shared.open(url)
    }

    private func navigationFailureCard(_ failure: BrowserNavigationFailure) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.icloud")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(.secondary)

            VStack(spacing: 5) {
                Text(failure.stage)
                    .font(.headline)
                Text("\(failure.elapsed) · 错误 \(failure.code)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let url = failure.url {
                    Text(url)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                }
            }

            HStack(spacing: 12) {
                Button {
                    tapFeedback()
                    browserController.retryLastFailure()
                } label: {
                    Text("重试")
                        .font(.subheadline.weight(.semibold))
                        .frame(minWidth: 72)
                }
                .buttonStyle(.borderedProminent)

                Button {
                    tapFeedback()
                    openCurrentPageInSafari()
                } label: {
                    Text("用 Safari 打开")
                        .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(22)
        .frame(maxWidth: 330)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color(uiColor: .separator).opacity(0.3), lineWidth: 0.6)
        )
        .shadow(color: .black.opacity(0.18), radius: 18, y: 6)
    }

    private func browserTool(_ symbol: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button {
            AppDiagnostics.shared.log("UI", "点击底部浏览器按钮：\(symbol)")
            action()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 19, weight: .medium))
                .frame(maxWidth: .infinity, minHeight: 48)
                .contentShape(Rectangle())
        }
        .foregroundStyle(disabled ? .tertiary : .primary)
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    private func browserLibraryTool(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: symbol).font(.system(size: 15, weight: .semibold))
                Text(title).font(.subheadline.weight(.semibold))
                Spacer(minLength: 0)
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(Color(uiColor: .secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var homeShortcuts: [BrowserShortcut] {
        var items = BrowserShortcut.defaults
        if let data = browserHomeShortcutsData.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([BrowserShortcut].self, from: data),
           !decoded.isEmpty {
            items = decoded
        }
        // 旧版本允许把 TVBox 格删掉，删完就没有任何入口了；这里补回一格。
        if !items.contains(where: { $0.isTVBox }) {
            items.insert(BrowserShortcut.defaults[0], at: 0)
        }
        // 阅读是后加的内置入口：老用户存的列表里没有，补在 TVBox 后面，位置仍然可以自己拖。
        if !items.contains(where: { $0.isReader == true }) {
            let readerEntry = BrowserShortcut.defaults.first { $0.isReader == true }!
            let anchor = items.firstIndex(where: { $0.isTVBox }) ?? -1
            items.insert(readerEntry, at: min(anchor + 1, items.count))
        }
        return items
    }

    private var shortcutSuggestions: [BrowserShortcut] {
        var values: [BrowserShortcut] = [
            BrowserShortcut(title: "下载管理", icon: "arrow.down.circle", url: "app://downloads", isTVBox: false),
            BrowserShortcut(title: "已下载文件", icon: "folder", url: "app://files", isTVBox: false),
            BrowserShortcut(title: "书签", icon: "bookmark", url: "app://bookmarks", isTVBox: false)
        ]
        values += tabManager.tabs.compactMap { tab -> BrowserShortcut? in
            guard let url = URL(string: tab.url), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { return nil }
            return BrowserShortcut(title: tab.title.isEmpty ? (url.host ?? "网页") : tab.title, icon: "globe", url: url.absoluteString, isTVBox: false)
        }
        values += library.bookmarks.compactMap { bookmark in
            guard let url = URL(string: bookmark.url) else { return nil }
            return BrowserShortcut(title: bookmark.title, icon: "bookmark", url: url.absoluteString, isTVBox: false)
        }
        var seen = Set<String>()
        return values.filter { !$0.url.isEmpty && seen.insert($0.url).inserted }
    }

    private func moveHomeShortcut(_ sourceID: UUID, before targetID: UUID) {
        var items = homeShortcuts
        guard let source = items.firstIndex(where: { $0.id == sourceID }),
              let target = items.firstIndex(where: { $0.id == targetID }), source != target else { return }
        let moved = items.remove(at: source)
        let destination = items.firstIndex(where: { $0.id == targetID }) ?? items.count
        items.insert(moved, at: destination)
        saveHomeShortcuts(items)
    }

    private func saveHomeShortcuts(_ shortcuts: [BrowserShortcut]) {
        guard let data = try? JSONEncoder().encode(shortcuts),
              let value = String(data: data, encoding: .utf8) else { return }
        browserHomeShortcutsData = value
    }

    private var downloadsTab: some View {
        NavigationStack {
            ScrollView {
                downloadsPageContent
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("下载管理")
            .navigationBarTitleDisplayMode(.inline)
            .fullScreenCover(isPresented: Binding(
                get: { localPlayingURL != nil },
                set: { if !$0 { localPlayingURL = nil } }
            )) {
                if let url = localPlayingURL {
                    HLSPlayerScreen(url: url, onClose: { localPlayingURL = nil })
                        .background(.black)
                }
            }
        }
    }

    private var downloadsPageContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            downloadsParseCard
            downloadsFileLinkCard
            downloadsQueueHeader
            FileCategoryChips(counts: queueCategoryCounts, selection: $selectedQueueCategory)
                .padding(.horizontal, -16)
            downloadsQueueBody
            downloadsHistoryCard
            Label("最多 3 个任务并行；HLS 暂停后保留已下载分片，继续时从缓存恢复。切到后台会申请有限执行时间，时间耗尽后自动暂停，回到应用可继续。", systemImage: "info.circle")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding()
    }

    private var downloadsParseCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("M3U8 解析").font(.headline)
                Spacer(minLength: 8)
                Text("解析后挑选清晰度").font(.caption2).foregroundStyle(.tertiary)
            }
            HStack(spacing: 8) {
                TextField("粘贴 m3u8 地址", text: $directURL, axis: .vertical)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .lineLimit(1...3)
                    .padding(.horizontal, 11).padding(.vertical, 9)
                    .background(Color(uiColor: .secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                Button {
                    if let value = UIPasteboard.general.string { directURL = value }
                } label: {
                    Image(systemName: "doc.on.clipboard").font(.body).frame(width: 40, height: 40)
                }.buttonStyle(.bordered)
            }
            Button(action: parseDirectURL) {
                if isInspecting { ProgressView().frame(maxWidth: .infinity) }
                else { Label("解析", systemImage: "text.magnifyingglass").frame(maxWidth: .infinity) }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .disabled(directURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isInspecting)
        }
        .padding(14)
        .background(.background, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color(uiColor: .separator).opacity(0.2)))
    }

    private var downloadsFileLinkCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("下载").font(.headline)
                Spacer(minLength: 8)
                Text("MP4 / MP3 / PDF / ZIP / APK").font(.caption2).foregroundStyle(.tertiary)
            }
            HStack(spacing: 8) {
                TextField("粘贴文件直链", text: $directFileURL, axis: .vertical)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .lineLimit(1...3)
                    .padding(.horizontal, 11).padding(.vertical, 9)
                    .background(Color(uiColor: .secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                Button {
                    if let value = UIPasteboard.general.string { directFileURL = value }
                } label: {
                    Image(systemName: "doc.on.clipboard").font(.body).frame(width: 40, height: 40)
                }.buttonStyle(.bordered)
            }
            Button(action: startDirectFileURLDownload) {
                Label("下载", systemImage: "arrow.down.circle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .disabled(directFileURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(14)
        .background(.background, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color(uiColor: .separator).opacity(0.2)))
    }

    private var downloadsQueueHeader: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("下载队列").font(.title3.bold())
                Text("最多同时下载 3 个任务，其余自动排队")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text("\(downloadQueue.activeCount) 进行中 · \(downloadQueue.queuedCount) 排队")
                .font(.caption.weight(.medium)).foregroundStyle(.blue)
        }
    }

    @ViewBuilder
    private var downloadsQueueBody: some View {
        if downloadQueue.items.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "arrow.down.circle").font(.system(size: 38)).foregroundStyle(.tertiary)
                Text("队列为空").font(.headline)
                Text("从网页嗅探视频，或粘贴 M3U8 地址开始下载。")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 28)
            .background(.background, in: RoundedRectangle(cornerRadius: 16))
        } else {
            VStack(spacing: 8) {
                let visibleItems = downloadQueue.items.filter { selectedQueueCategory == .all || $0.fileCategory == selectedQueueCategory }
                if visibleItems.isEmpty {
                    Text("该分类暂无任务").font(.caption).foregroundStyle(.secondary).padding()
                }
                ForEach(visibleItems) { item in
                    DownloadQueueRow(
                        item: item,
                        onPause: { downloadQueue.pause(item) },
                        onResume: { downloadQueue.resume(item) },
                        onCancel: { downloadQueue.cancel(item) },
                        onRetry: { downloadQueue.retry(item) },
                        onRemove: { downloadQueue.remove(item) }
                    )
                    .background(.background, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(Color(uiColor: .separator).opacity(0.22), lineWidth: 0.5)
                    )
                }
            }
            Button("清理已完成 / 失败 / 已取消记录") {
                downloadQueue.clearFinished()
            }
            .font(.caption)
            .disabled(!downloadQueue.items.contains { [.completed, .failed, .cancelled].contains($0.state) })
        }
    }

    @ViewBuilder
    private var downloadsHistoryCard: some View {
        if !library.history.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("下载历史").font(.title3.bold())
                    Spacer()
                    Button("清空") {
                        let oldEntries = library.history
                        for entry in oldEntries { library.removeHistory(entry.id) }
                    }.font(.caption).foregroundStyle(.secondary)
                }
                VStack(spacing: 0) {
                    ForEach(Array(library.history.prefix(30))) { entry in
                        HStack(spacing: 10) {
                            Image(systemName: "film").foregroundStyle(.blue)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(entry.fileName).font(.subheadline.weight(.medium)).lineLimit(1)
                                Text(entry.completedAt.formatted(date: .numeric, time: .shortened))
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if let url = URL(string: entry.fileURL), FileManager.default.fileExists(atPath: url.path) {
                                Button { openPlayer(url) } label: { Image(systemName: "play.circle").font(.title3) }
                                ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                            }
                            Button(role: .destructive) { library.removeHistory(entry.id) } label: {
                                Image(systemName: "trash")
                            }.buttonStyle(.plain)
                        }.padding(.vertical, 8)
                        if entry.id != library.history.prefix(30).last?.id { Divider() }
                    }
                }
                .padding(.horizontal, 12)
                .background(.background, in: RoundedRectangle(cornerRadius: 16))
            }
        }
    }

    private var filesTab: some View {
        NavigationStack {
            filesTabWithPlayer
                .navigationTitle("已下载")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        filesSortMenu
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { refreshFiles() } label: { Image(systemName: "arrow.clockwise") }
                    }
                }
        }
    }

    private var filesSortMenu: some View {
        Menu {
            Picker("排序", selection: $fileSortOrder) {
                ForEach(FileSortOrder.allCases) { order in
                    Text(order.rawValue).tag(order)
                }
            }
        } label: {
            Image(systemName: "arrow.up.arrow.down")
        }
        .accessibilityLabel("排序方式")
    }

    private var filesTabWithPlayer: some View {
        filesTabWithRename
            .fullScreenCover(isPresented: Binding(
                get: { localPlayingURL != nil },
                set: { if !$0 { localPlayingURL = nil } }
            )) {
                if let url = localPlayingURL {
                    HLSPlayerScreen(url: url, onClose: { localPlayingURL = nil })
                        .background(.black)
                }
            }
    }

    private var filesTabWithRename: some View {
        filesTabWithDeletePrompt
            .sheet(item: $sharingFile) { request in
                FileShareSheet(url: request.url)
            }
            .alert("重命名文件", isPresented: $showingRename) {
                TextField("文件名", text: $renameText)
                Button("保存") { renameSelectedFile() }
                Button("取消", role: .cancel) { renameTarget = nil }
            } message: {
                Text("文件扩展名会自动保留。")
            }
    }

    private var filesTabWithDeletePrompt: some View {
        filesTabList
            .confirmationDialog(
                "已生成 MP4",
                isPresented: $showingDeleteSourcePrompt,
                titleVisibility: .visible
            ) {
                Button("删除源 TS", role: .destructive) {
                    if let url = pendingDeleteSourceURL {
                        try? FileManager.default.removeItem(at: url)
                        refreshFiles()
                    }
                    pendingDeleteSourceURL = nil
                }
                Button("保留", role: .cancel) { pendingDeleteSourceURL = nil }
            } message: {
                Text("是否删除源文件 \(pendingDeleteSourceURL?.lastPathComponent ?? "TS")？")
            }
    }

    private var filesTabList: some View {
        Group {
            if localFiles.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "folder")
                        .font(.system(size: 44))
                        .foregroundStyle(.tertiary)
                    Text("还没有下载文件").font(.headline)
                    Text("完成下载的视频会显示在这里。")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(uiColor: .systemGroupedBackground))
            } else {
                VStack(spacing: 0) {
                    FileCategoryChips(counts: fileCategoryCounts, selection: $selectedFileCategory)
                    ZStack {
                        List {
                            ForEach(fileGroups) { group in
                                Section {
                                    ForEach(group.files, id: \.absoluteString) { url in
                                        fileRow(url)
                                    }
                                } header: {
                                    Text(group.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .listStyle(.plain)
                        .scrollContentBackground(.hidden)
                        .refreshable { refreshFiles() }
                        // 切分类或排序时整表重建，不和旧的分组结构做 diff。
                        // 之前分类胶囊带 withAnimation 改 selection，同时 section 结构也变，
                        // UICollectionView 会报 Invalid Number of Items 直接 abort。
                        .id("\(selectedFileCategory.rawValue)-\(fileSortOrder.rawValue)")
                        // 空态放在 List 外面：以前它是一行 Text，分类切空时 section 行数
                        // 从 N 掉到 1 再回到 N，diff 对不上同样会崩。
                        if fileGroups.isEmpty {
                            VStack(spacing: 8) {
                                Image(systemName: "tray")
                                    .font(.system(size: 34))
                                    .foregroundStyle(.tertiary)
                                Text("「\(selectedFileCategory.rawValue)」里还没有文件")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .allowsHitTesting(false)
                        }
                    }
                }
                .background(Color(uiColor: .systemGroupedBackground))
            }
        }
    }

    private var settingsBrowseSection: some View {
        Section {
            NavigationLink {
                browsingSettingsPage
            } label: {
                settingsRow("主页与搜索", browsingSummary, "safari")
            }
            NavigationLink {
                sniffingSettingsPage
            } label: {
                settingsRow("嗅探与拦截", sniffingSummary, "dot.radiowaves.left.and.right")
            }
            NavigationLink {
                adFilterSettingsPage
            } label: {
                settingsRow("广告拦截", adFilterSummary, "shield.lefthalf.filled")
            }
            NavigationLink {
                BrowserDataView(library: library)
            } label: {
                settingsRow("隐私与数据", "Cookie、网站存储、缓存与历史", "trash")
            }
        } header: {
            Text("浏览")
        }
    }

    private var settingsDownloadSection: some View {
        Section {
            NavigationLink {
                downloadSettingsPage
            } label: {
                settingsRow("下载与转封装", "分片 6 路并发 · 输出到 App 文稿目录", "arrow.down.circle")
            }
            NavigationLink {
                TVBoxSourceView(
                    downloadQueue: downloadQueue,
                    onOpenDownloads: { openDownloadsFromSettings() },
                    onOpenFiles: { openFilesFromSettings() }
                )
            } label: {
                settingsRow("视频源", tvboxSourceSummary, "play.tv")
            }
            NavigationLink {
                alistSettingsPage
            } label: {
                settingsRow("AList 连接", alistSummary, "icloud.and.arrow.up")
            }
            NavigationLink {
                backupSettingsPage
            } label: {
                settingsRow("备份与恢复", "打包配置到 AList，重装后导入", "externaldrive.badge.timemachine")
            }
            Button {
                downloadQueue.requestNotificationPermission()
            } label: {
                HStack(spacing: 12) {
                    settingsIcon("bell.badge")
                    VStack(alignment: .leading, spacing: 2) {
                        Text("下载完成通知").foregroundStyle(.primary)
                        Text("点按申请通知权限").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
            }
        } header: {
            Text("下载")
        }
    }

    private var settingsAboutSection: some View {
        Section("关于") {
            NavigationLink {
                AppUpdateView()
            } label: {
                settingsRow("检查更新", "当前 \(BuildIdentity.appVersion) (\(BuildIdentity.buildNumber))", "arrow.down.circle")
            }
        }
    }

    private var settingsTab: some View {
        NavigationStack {
            List {
                settingsBrowseSection
                settingsDownloadSection
                settingsAboutSection
            }
            .navigationTitle("设置")
        }
    }

    private func settingsIcon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(Color.accentColor)
            .frame(width: 26, height: 26)
            .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
    }

    private func settingsRow(_ title: String, _ subtitle: String, _ icon: String) -> some View {
        HStack(spacing: 12) {
            settingsIcon(icon)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
    }

    private enum TabTransitionStyle {
        case linkZoom
        case plusSlide
        case fade
    }

    private var tabTransition: AnyTransition {
        switch tabTransitionStyle {
        case .linkZoom:
            return .asymmetric(
                insertion: .scale(scale: 0.86, anchor: .center).combined(with: .opacity),
                removal: .scale(scale: 0.98).combined(with: .opacity)
            )
        case .plusSlide:
            return .asymmetric(
                insertion: .move(edge: .bottom).combined(with: .opacity),
                removal: .opacity
            )
        case .fade:
            return .opacity
        }
    }

    private func openNewTabFromLink(_ url: URL?) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        tabTransitionStyle = .linkZoom
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
            tabManager.addTab(url: url, fromLink: true)
            browserAddress = url?.absoluteString ?? ""
            showingTabOverview = false
        }
    }

    private func openBlankTab() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        tabTransitionStyle = .plusSlide
        withAnimation(.spring(response: 0.36, dampingFraction: 0.9)) {
            tabManager.addTab()
            browserAddress = ""
            showingTabOverview = false
        }
    }

    private func switchTab(_ tab: BrowserTab) {
        tabTransitionStyle = .fade
        withAnimation(.easeInOut(duration: 0.18)) {
            tabManager.activate(tab.id)
            browserAddress = tab.url
        }
    }

    /// 广告拦截有自己的设置行，这里不再重复报它的状态，只留嗅探与弹窗两类开关。
    private var sniffingSummary: String {
        [
            hlsSniffingEnabled ? "HLS 嗅探开" : "HLS 嗅探关",
            videoSniffingEnabled ? "普通视频开" : "普通视频关",
            popupBlockingEnabled ? "弹窗拦截开" : "弹窗拦截关",
        ].joined(separator: " · ")
    }

    private func configureAdRules() {
        adRuleEngine.configure(
            text: adStore.mergedText,
            includeBuiltIn: adBlockBuiltinEnabled,
            full: adBlockFullRules,
            resourceRules: adBlockResourceRulesEnabled
        )
    }

    private var browsingSummary: String {
        let home: String
        if browserHomePage == "custom" {
            home = browserCustomHomeURL.isEmpty ? "自定义主页未填写" : "自定义主页"
        } else {
            home = "起始页"
        }
        let engines = ["bing": "必应", "baidu": "百度", "google": "Google", "duckduckgo": "DuckDuckGo"]
        return "\(home) · \(engines[defaultSearchEngine] ?? defaultSearchEngine)"
    }

    private var adFilterSummary: String {
        guard adRedirectBlockingEnabled else { return "已关闭" }
        return adBlockSummary.isEmpty ? "未下载订阅规则" : adBlockSummary
    }

    /// 规则仓库与规则引擎都是单例：仓库管订阅文件和合并文本，引擎管解析与匹配。
    /// 这里只做只读引用，**不订阅**：订阅页已经有自己的 `AdSubscriptionsPage`，
    /// 由它单独观察这两个单例，进度变化才不会让整个浏览器视图树跟着重算。
    private var adStore: AdBlockStore { AdBlockStore.shared }
    private var adRuleEngine: AdRuleEngine { AdRuleEngine.shared }

    /// 视频源只说「有没有填」，不代表这个源一定能用——能不能解析只有 TVBox 页里那次加载知道。
    /// 只展示 host，不显示路径和参数。
    private var tvboxSourceSummary: String {
        let raw = tvboxCurrentSourceAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return "未配置，点按添加源" }
        if let host = URL(string: raw.contains("://") ? raw : "https://\(raw)")?.host, !host.isEmpty {
            return "已配置 · \(host)"
        }
        return "已配置"
    }

    /// 设置页本身就是叠在浏览器菜单上的 sheet，里面再开下载 / 文件面板必须先收起它，
    /// 否则两层 sheet 同时 present 会被系统丢掉。
    private func openDownloadsFromSettings() {
        showingBrowserMenu = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { showingDownloads = true }
    }

    private func openFilesFromSettings() {
        showingBrowserMenu = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { showingFiles = true }
    }

    /// 只报「能不能用」，不冒充登录态：本机没存地址就是未配置，存了地址也只说已配置，
    /// 有没有真的连上服务器只能由 alistSettingsPage 里那次「测试连接并保存」说明。
    ///
    /// 手输的地址常常没有协议头，这里统一补 `http://` 再解析；已经有协议头的只认
    /// http / https，其它协议（file、ftp 等）一律当未配置，避免把非网页地址说成可用。
    /// 只展示 host(:port)，不显示账号、密码和路径。
    private var alistSummary: String {
        let raw = alistBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return "未配置" }

        let candidate = raw.contains("://") ? raw : "http://\(raw)"
        guard let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty else {
            return "未配置"
        }

        // 只有真正不同于该协议的默认端口时才带出来，避免 https://host:443 这种噪音。
        let defaultPort = scheme == "https" ? 443 : 80
        if let port = url.port, port != defaultPort {
            // Foundation 对 IPv6 一般已经去掉方括号，但别赌：已带括号就原样用，避免 [[::1]]。
            let shownHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
            return "已配置 · \(shownHost):\(port)"
        }
        return "已配置 · \(host)"
    }

    private var streamCacheSizeText: String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: streamCacheBytes)
    }

    private var downloadSettingsPage: some View {
        List {
            Section("下载") {
                LabeledContent("分片并发", value: "6 路")
                LabeledContent("失败重试", value: "最多 3 次")
                LabeledContent("输出位置", value: "App 文稿目录")
            }
            Section {
                Toggle("启用播放缓存", isOn: $hlsStreamCacheEnabled)
                if hlsStreamCacheEnabled {
                    Picker("缓存上限", selection: $hlsStreamCacheLimitMB) {
                        Text("512 MB").tag(512)
                        Text("1 GB").tag(1024)
                        Text("2 GB").tag(2048)
                        Text("4 GB").tag(4096)
                        Text("8 GB").tag(8192)
                        Text("不限制").tag(0)
                    }
                    LabeledContent("已用", value: streamCacheSizeText)
                    Button("清空播放缓存", role: .destructive) {
                        HLSSegmentCache.shared.clear()
                        streamCacheBytes = 0
                    }
                }
            } header: {
                Text("播放缓存")
            } footer: {
                Text("播放 m3u8 时把分片写进磁盘，拖动到看过的位置直接从本地出，不再等网络。缓存放在系统 Caches 目录，空间紧张时可能被系统清理。")
            }
            Section {
                // 支持格式只在这一处展示：检查更新页原来也有一份，已删掉避免两处维护。
                ForEach(DownloadCapabilities.items) { item in
                    DownloadCapabilityRow(item: item)
                }
            } header: {
                Text("支持情况")
            }
        }
        .task {
            let bytes = await Task.detached(priority: .utility) { HLSSegmentCache.shared.totalBytes() }.value
            streamCacheBytes = bytes
        }
        .navigationTitle("下载与转封装")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var sniffBlacklistCountText: String {
        videoSniffBlacklistHosts.isEmpty ? "无" : "\(videoSniffBlacklistHosts.count) 个站点"
    }

    private var sniffingSettingsPage: some View {
        List {
            Section {
                Toggle("HLS 视频嗅探", isOn: $hlsSniffingEnabled)
                Toggle("普通视频嗅探（MP4 等）", isOn: $videoSniffingEnabled)
                NavigationLink {
                    VideoSniffBlacklistView()
                } label: {
                    HStack {
                        Text("嗅探黑名单")
                        Spacer(minLength: 12)
                        Text(sniffBlacklistCountText)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("嗅探")
            } footer: {
                Text("黑名单里的站点不采集候选，右下角也不会亮小圆点。加入用站点工具箱里的「本站不嗅探」。")
            }
            Section {
                // 开关本身只在「去广告」页里留一份，这里给个入口带状态，避免同一个开关摆两处。
                NavigationLink {
                    adFilterSettingsPage
                } label: {
                    HStack {
                        Text("广告域名拦截")
                        Spacer()
                        Text(adRedirectBlockingEnabled ? "已开启" : "已关闭")
                            .foregroundStyle(.secondary)
                    }
                }
                Toggle("弹窗 / 新窗口拦截", isOn: $popupBlockingEnabled)
            } header: {
                Text("拦截")
            }
        }
        .navigationTitle("嗅探与拦截")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// 站点工具箱里这两个开关只改当前活动标签页：写入统一走 BrowserTabManager，
    /// 关掉桌面版时由 setSiteDisplay 把「去 m. 前缀」一起归零。
    private var activeDesktopModeBinding: Binding<Bool> {
        Binding<Bool>(
            get: { tabManager.activeTab.desktopMode },
            set: { newValue in applyDesktopMode(newValue) }
        )
    }

    private func applyDesktopMode(_ enabled: Bool) {
        tabManager.setSiteDisplay(
            tabID: tabManager.activeTabID,
            desktopMode: enabled,
            stripMobilePrefix: tabManager.activeTab.stripMobilePrefix
        )
    }

    private var activeStripMobilePrefixBinding: Binding<Bool> {
        Binding<Bool>(
            get: { tabManager.activeTab.stripMobilePrefix },
            set: { newValue in applyStripMobilePrefix(newValue) }
        )
    }

    private func applyStripMobilePrefix(_ enabled: Bool) {
        tabManager.setSiteDisplay(
            tabID: tabManager.activeTabID,
            desktopMode: tabManager.activeTab.desktopMode,
            stripMobilePrefix: enabled
        )
    }

    /// 自定义 UA 是否可以提交：只在真的改动了草稿时才允许点「应用并重载」。
    private var canApplyCustomUserAgent: Bool {
        let draft = userAgentDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        return draft != tabManager.activeTab.customUserAgent
    }

    /// 自定义 UA 编辑区。单独抽出来是为了让工具箱的 body 保持扁平，
    /// 一长串修饰符 + 内联条件塞在 Section 里会把类型检查拖到超时。
    private var customUserAgentEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("粘贴自定义 UA", text: $userAgentDraft, axis: .vertical)
                .font(.caption.monospaced())
                .lineLimit(2...4)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            HStack {
                Button("应用并重载") {
                    tabManager.setUserAgent(tabID: tabManager.activeTabID,
                                            mode: "custom",
                                            custom: userAgentDraft)
                }
                .font(.footnote)
                .disabled(!canApplyCustomUserAgent)
            }
        }
    }

    private var userAgentSection: some View {
        Section {
            Picker("浏览器标识", selection: activeUserAgentModeBinding) {
                Text("iOS Safari").tag("ios")
                Text("Android Chrome").tag("android")
                Text("Windows Chrome").tag("windows")
                Text("macOS Safari").tag("mac")
                Text("跟随桌面版").tag("auto")
                Text("自定义").tag("custom")
            }
            if tabManager.activeTab.userAgentMode == "custom" {
                customUserAgentEditor
            }
        } header: {
            Text("浏览器标识")
        }
    }

    /// 工具箱里的浏览器标识：改的只是当前标签，变化后 BrowserView 会按新 UA 重载本页。
    private var activeUserAgentModeBinding: Binding<String> {
        Binding<String>(
            get: { tabManager.activeTab.userAgentMode },
            set: { newValue in applyUserAgentMode(newValue) }
        )
    }

    private func applyUserAgentMode(_ mode: String) {
        tabManager.setUserAgent(tabID: tabManager.activeTabID, mode: mode, custom: nil)
        if mode == "custom" {
            userAgentDraft = tabManager.activeTab.customUserAgent
        }
    }

    /// 工具箱里的网页控制台开关：按标签保存，只影响当前标签。
    private var activeConsoleBinding: Binding<Bool> {
        Binding<Bool>(
            get: { tabManager.activeTab.showConsole },
            set: { enabled in tabManager.setConsole(tabID: tabManager.activeTabID, enabled: enabled) }
        )
    }

    private var browsingSettingsPage: some View {        List {
            Section("主页") {
                Picker("主页内容", selection: $browserHomePage) {
                    Text("起始页").tag("start")
                    Text("自定义网址").tag("custom")
                }
                if browserHomePage == "custom" {
                    TextField("https://example.com", text: $browserCustomHomeURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }
            }
            Section("地址栏与搜索") {
                Picker("默认搜索引擎", selection: $defaultSearchEngine) {
                    Text("必应").tag("bing")
                    Text("百度").tag("baidu")
                    Text("Google").tag("google")
                    Text("DuckDuckGo").tag("duckduckgo")
                }
            }
            // 桌面版 / 去 m. 前缀 / 网页缩放已经搬到地址栏的小锁（站点工具箱），
            // 那一处是本页开关的唯一入口，这里不再重复放一份。
            Section {
                Toggle("恢复上次打开的标签页", isOn: $restoreTabsOnLaunch)
            } footer: {
                Text(restoreTabsOnLaunch
                     ? "下次启动会按上次的标签顺序恢复并重新加载页面。"
                     : "下次启动只打开一个起始页。")
            }
        }
        .navigationTitle("主页与搜索")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var adFilterSettingsPage: some View {
        List {
            Section {
                Toggle("广告拦截", isOn: $adRedirectBlockingEnabled)
                Toggle("启用内建规则", isOn: $adBlockBuiltinEnabled)
                Toggle("完整规则", isOn: $adBlockFullRules)
                Toggle("网页资源拦截（较慢）", isOn: $adBlockResourceRulesEnabled)
            } footer: {
                Text(adBlockFullRules
                     ? "完整规则最多使用 30,000 个广告域名，只拦截整站跳转，不编译到 WebKit。"
                     : "默认使用 12,000 个广告域名和 3,000 条元素隐藏规则，只拦截整站跳转，页面打开速度不受规则条数影响。")
                Text("“网页资源拦截”会额外编译 WebKit 内容拦截器去挡图片、脚本等资源，首次编译较慢，一般不需要开。")
            }
            Section {
                NavigationLink {
                    adCustomRulesPage
                } label: {
                    HStack {
                        Text("自定义规则")
                        Spacer()
                        Text("\(adStore.customRules.count) 条")
                            .foregroundStyle(.secondary)
                    }
                }
                NavigationLink {
                    AdSubscriptionsPage()
                } label: {
                    HStack {
                        Text("规则订阅")
                        Spacer()
                        Text(adStore.activeRuleCount > 0 ? "\(adStore.activeRuleCount.formatted()) 条" : "未更新")
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("广告拦截")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var adCustomRulesPage: some View {
        List {
            if adStore.customRules.isEmpty {
                Text("还没有自定义规则。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(adStore.customRules, id: \.self) { rule in
                Text(rule)
                    .font(.system(.footnote, design: .monospaced))
                    .lineLimit(2)
            }
            .onDelete { adStore.removeCustomRules(at: $0) }
        }
        .navigationTitle("自定义规则")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showingAddAdRule = true
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .alert("添加规则", isPresented: $showingAddAdRule) {
            TextField("||example.com^", text: $newAdRule)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("添加") {
                adStore.addCustomRule(newAdRule)
                newAdRule = ""
            }
            Button("取消", role: .cancel) { newAdRule = "" }
        } message: {
            Text("一行一条：||域名^ 拦截请求，域名##选择器 隐藏元素。")
        }
    }

    private var alistSettingsPage: some View {
        List {
            Section("AList 连接") {
                TextField("AList 地址，例如 https://alist.example.com", text: $alistBaseURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                TextField("AList 用户名", text: $alistUsername)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("AList 密码", text: $alistPassword)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("二步验证码（如启用）", text: $alistOTPCode)
                    .keyboardType(.numberPad)
                Toggle("上传时选择目录", isOn: $alistChooseDirectoryOnUpload)
                Button {
                    returnToFilesAfterAListPicker = false
                    pendingAListUploadURL = nil
                    pendingAListUploadCategory = nil
                    alistDirectoryPath = alistTargetDirectory.isEmpty ? "/" : alistTargetDirectory
                    showingAListDirectoryPicker = true
                } label: {
                    HStack {
                        Label("固定上传目录", systemImage: "folder")
                        Spacer()
                        Text(alistTargetDirectory.isEmpty ? "/" : alistTargetDirectory)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.plain)
                if !rememberedAListEntries.isEmpty {
                    NavigationLink {
                        alistRememberedDirectoriesPage
                    } label: {
                        HStack {
                            Label("按类型记忆的目录", systemImage: "square.stack.3d.up")
                            Spacer()
                            Text("已记 \(rememberedAListEntries.count) 项")
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                HStack {
                    Button {
                        testAListConnection()
                    } label: {
                        if isTestingAList { ProgressView() }
                        else { Label("测试连接并保存", systemImage: "checkmark.icloud") }
                    }
                    .disabled(isTestingAList || alistBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || alistUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || effectiveAListPassword.isEmpty)
                    Spacer()
                    Button("清除密码", role: .destructive) {
                        AListCredentialStore.deletePassword()
                        alistPassword = ""
                        alistSettingsStatus = "已清除本机保存的密码"
                    }
                    .font(.caption)
                }
                Text(alistSettingsStatus)
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("AList 连接")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// 「按类型记忆的目录」二级页：列已记的项、单项删除、整体清除。
    private var alistRememberedDirectoriesPage: some View {
        List {
            Section {
                ForEach(rememberedAListEntries) { entry in
                    HStack(spacing: 10) {
                        Label(entry.category.rawValue, systemImage: entry.category.symbol)
                        Spacer(minLength: 8)
                        Text(entry.path)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .onDelete { offsets in
                    let entries = rememberedAListEntries
                    for index in offsets where entries.indices.contains(index) {
                        forgetAListDirectory(for: entries[index].category)
                    }
                }
            } footer: {
                Text("上传时按文件扩展名取这里的目录；左滑删掉一项，该类文件下次就落回「固定上传目录」。")
            }
            Section {
                Button("清除全部记忆", role: .destructive) {
                    clearRememberedAListDirectories()
                }
                .disabled(rememberedAListEntries.isEmpty)
            }
        }
        .navigationTitle("按类型记忆的目录")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var backupTargetDirectory: String {
        let base = alistTargetDirectory.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return (base.isEmpty ? "" : base + "/") + BackupManager.folderName
    }

    private var autoBackupTimeText: String {
        guard autoBackupLastAt > 0 else { return "尚未备份" }
        let formatter = DateFormatter()
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter.string(from: Date(timeIntervalSince1970: autoBackupLastAt))
    }

    private var alistReadyForBackup: Bool {
        !alistBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !alistUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !effectiveAListPassword.isEmpty
    }

    private var backupSettingsPage: some View {
        List {
            Section("备份到 AList") {
                Button {
                    backupToAList()
                } label: {
                    HStack(spacing: 10) {
                        if isBackingUp { ProgressView() } else { Image(systemName: "arrow.up.doc.on.clipboard") }
                        Text(isBackingUp ? "正在备份…" : "立即备份")
                    }
                }
                .disabled(isBackingUp || isRestoringBackup || !alistReadyForBackup)

                Button {
                    prepareRestoreFromAList()
                } label: {
                    HStack(spacing: 10) {
                        if isRestoringBackup { ProgressView() } else { Image(systemName: "arrow.down.doc.on.clipboard") }
                        Text(isRestoringBackup ? "正在恢复…" : "从 AList 恢复最新备份")
                    }
                }
                .disabled(isBackingUp || isRestoringBackup || !alistReadyForBackup)

                Text(backupStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("自动备份") {
                Toggle("自动备份配置", isOn: $autoBackupConfig)
                if autoBackupConfig {
                    Text("App 退到后台时检查一次，24 小时内最多一次；配置没变化就不上传。只备份配置，不包含电子书。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if autoBackupLastAt > 0 {
                    Text("上次自动备份：\(autoBackupTimeText)")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Section("存放位置") {
                Text(backupTargetDirectory)
                    .font(.callout.monospaced())
                    .lineLimit(2)
                Text("相对 AList 的固定上传目录，可用「AList 连接」里改。")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("包含内容") {
                Text("起始页快捷入口与地址栏、书签、标签恢复开关、搜索引擎")
                Text("视频源地址与历史、下载与播放开关")
                Text("阅读进度、阅读主题与字号、漫画历史与书库")
                Text("下载到本地的电子书文件与书库索引")
                Text("广告拦截规则、嗅探黑名单、AList 连接信息")
            }
            .font(.callout)

            Section {
                Text("恢复后请完全退出 App 再打开，各页面才会读到新配置。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("备份与恢复")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            pendingRestoreFile.map { "用 \($0.name) 覆盖当前配置？" } ?? "",
            isPresented: $showingRestoreConfirm,
            titleVisibility: .visible
        ) {
            Button("恢复", role: .destructive) {
                if let file = pendingRestoreFile { restoreFromAList(file) }
            }
            Button("取消", role: .cancel) { pendingRestoreFile = nil }
        }
    }

    /// 切后台时顺手备份配置：24 小时内最多一次，内容没变就不传。
    /// 只传配置（几十 KB），电子书库体积大，留给手动备份。
    private func autoBackupConfigIfNeeded() {
        guard autoBackupConfig, alistReadyForBackup else { return }
        let now = Date()
        let elapsed = now.timeIntervalSince1970 - autoBackupLastAt
        guard elapsed >= 24 * 3600 else { return }
        let fingerprint = BackupManager.configFingerprint()
        guard !fingerprint.isEmpty else { return }
        if fingerprint == autoBackupLastHash {
            autoBackupLastAt = now.timeIntervalSince1970
            return
        }
        let baseURL = alistBaseURL
        let username = alistUsername
        let password = effectiveAListPassword
        let otpCode = alistOTPCode
        let target = backupTargetDirectory
        let stamp = now.timeIntervalSince1970
        Task {
            do {
                let summary = try BackupManager.makeBackupArchive(
                    includeBooks: false,
                    name: "hls-backup-auto.zip"
                )
                try await alistUploader.upload(
                    fileURL: summary.url,
                    serverAddress: baseURL,
                    username: username,
                    password: password,
                    otpCode: otpCode,
                    targetDirectory: target
                )
                try? FileManager.default.removeItem(at: summary.url)
                autoBackupLastAt = stamp
                autoBackupLastHash = fingerprint
                AppDiagnostics.shared.log("BACKUP", "自动备份配置成功：\(summary.configCount) 项")
            } catch {
                AppDiagnostics.shared.log("BACKUP", "自动备份失败：\(error.localizedDescription)")
            }
        }
    }

    private func backupToAList() {
        guard !isBackingUp, alistReadyForBackup else { return }
        isBackingUp = true
        backupStatus = "正在打包…"
        Task {
            do {
                let summary = try BackupManager.makeBackupArchive()
                try await alistUploader.upload(
                    fileURL: summary.url,
                    serverAddress: alistBaseURL,
                    username: alistUsername,
                    password: effectiveAListPassword,
                    otpCode: alistOTPCode,
                    targetDirectory: backupTargetDirectory
                )
                let sizeText = ByteCountFormatter.string(fromByteCount: summary.bytes, countStyle: .file)
                backupStatus = "已备份 \(summary.configCount) 项配置 + \(summary.bookCount) 本电子书（\(sizeText)）"
                try? FileManager.default.removeItem(at: summary.url)
            } catch {
                backupStatus = "备份失败：\(error.localizedDescription)"
            }
            isBackingUp = false
        }
    }

    private func prepareRestoreFromAList() {
        guard !isRestoringBackup, alistReadyForBackup else { return }
        isRestoringBackup = true
        backupStatus = "正在读取备份列表…"
        Task {
            do {
                let files = try await alistUploader.listFiles(
                    serverAddress: alistBaseURL,
                    username: alistUsername,
                    password: effectiveAListPassword,
                    otpCode: alistOTPCode,
                    directory: "/" + backupTargetDirectory
                )
                guard let latest = files.first(where: { $0.name.hasSuffix(".zip") }) else {
                    backupStatus = "AList 上没有找到备份文件"
                    isRestoringBackup = false
                    return
                }
                pendingRestoreFile = latest
                showingRestoreConfirm = true
                backupStatus = "找到 \(files.filter { $0.name.hasSuffix(".zip") }.count) 份备份"
            } catch {
                backupStatus = "读取备份列表失败：\(error.localizedDescription)"
            }
            isRestoringBackup = false
        }
    }

    private func restoreFromAList(_ file: AListFile) {
        pendingRestoreFile = nil
        isRestoringBackup = true
        backupStatus = "正在下载 \(file.name)…"
        Task {
            do {
                let data = try await alistUploader.download(
                    path: "/" + backupTargetDirectory + "/" + file.name,
                    serverAddress: alistBaseURL,
                    username: alistUsername,
                    password: effectiveAListPassword,
                    otpCode: alistOTPCode
                )
                let result = try BackupManager.restore(archive: data)
                backupStatus = "已恢复 \(result.config) 项配置、\(result.books) 本电子书，请完全退出 App 后重新打开"
            } catch {
                backupStatus = "恢复失败：\(error.localizedDescription)"
            }
            isRestoringBackup = false
        }
    }

    private var diagnosticsSettingsPage: some View {
        List {
            Section("当前加载状态") {
                Text(browserController.diagnostic)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    browserController.rebuildWebView()
                } label: {
                    Label("重建浏览器", systemImage: "arrow.clockwise")
                }
            }
            Section("诊断日志") {
                NavigationLink {
                    AppDiagnosticsLogView()
                } label: {
                    Label("查看诊断日志", systemImage: "doc.text.magnifyingglass")
                }
            }
        }
        .navigationTitle("运行状态与日志")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var variantPicker: some View {
        NavigationStack {
            List {
                if variants.isEmpty {
                    Section("播放列表信息") {
                        LabeledContent("分片数量", value: "\(parsedSegmentCount)")
                        LabeledContent("时长", value: formattedDuration(parsedDuration))
                        LabeledContent("类型", value: parsedIsEndList ? "VOD 点播" : "非完整列表")
                    }
                } else {
                    Section("选择清晰度") {
                        ForEach(variants) { variant in
                            Button { selectedVariantURL = variant.url } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(variant.resolution ?? "清晰度未知").font(.headline)
                                        Text(variant.bandwidth > 0 ? String(format: "%.2f Mbps", Double(variant.bandwidth) / 1_000_000) : "码率未知")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: selectedVariantURL == variant.url ? "largecircle.fill.circle" : "circle")
                                        .foregroundStyle(selectedVariantURL == variant.url ? .blue : .secondary)
                                }
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button(action: startPendingDownload) {
                    Label("开始下载", systemImage: "arrow.down.to.line").frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).padding()
                    .disabled(!parsedIsEndList && variants.isEmpty)
                    .background(.regularMaterial)
            }
            .navigationTitle("视频信息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("关闭") { showingVariants = false } } }
        }
    }

    // MARK: - 转下载确认

    /// 主文档被判定成文件（zip / ipa 等）时先弹确认框：用户看了眼文件名才知道发生了什么，
    /// 也顺手能在入队前改名。
    private func presentFileDownload(_ request: BrowserFileDownload) {
        AppDiagnostics.shared.log(
            "DOWNLOAD",
            "转下载待确认：\(request.suggestedFileName) 来自 \(request.host) 空标签=\(request.isBlankTab)"
        )
        // 预填时就带上「(1)」：同名文件已经在时就该在这一步看出来，而不是等下载完去列表里数。
        let proposed = downloadQueue.proposedFileName(request.suggestedFileName)
        fileDownloadRenamed = proposed != request.suggestedFileName
        fileDownloadName = proposed
        pendingFileDownload = request
        // 关的是「触发下载的那个标签」，不是当前激活的标签：后台标签也可能加载到文件。
        // 放在下一轮执行：先让确认框稳定出现，再换掉底下的 WebView。
        if tabManager.tabs.count > 1,
           let downloadTab = tabManager.tabs.first(where: { $0.controller === request.controller }),
           shouldCloseDownloadTab(downloadTab, request: request) {
            let blankTabID = downloadTab.id
            DispatchQueue.main.async {
                guard tabManager.tabs.contains(where: { $0.id == blankTabID }) else { return }
                tabManager.close(blankTabID)
            }
        }
    }

    /// 只关「纯粹为这次下载开出来」的标签。
    /// 只看「没显示过内容」不够：网盘页常常先 commit 一个 HTML 再 JS 跳转到文件，
    /// 那种标签也算白开一张，但 hasPresentedContent 已经是 true 了。
    private func shouldCloseDownloadTab(_ tab: BrowserTab, request: BrowserFileDownload) -> Bool {
        if request.isBlankTab { return true }
        // 点链接新开、且之后没再翻过别的页面（有返回历史说明用户还在用它）
        return tab.openedAsLinkTarget && !tab.controller.canGoBack
    }

    private func confirmPendingFileDownload() {
        guard let request = pendingFileDownload else { return }
        let name = fileDownloadName.trimmingCharacters(in: .whitespacesAndNewlines)
        pendingFileDownload = nil
        let item = downloadQueue.enqueueDirect(
            request.url,
            cookies: request.cookies,
            referrer: request.referrer,
            fileName: name.isEmpty ? nil : name
        )
        AppDiagnostics.shared.log("DOWNLOAD", "已转入下载队列：\(item.title) 来自 \(request.host)")
        showDownloadToast("已加入下载队列：\(item.title)")
    }

    private func showDownloadToast(_ text: String) {
        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
            downloadToast = DownloadToastMessage(text: text)
        }
        let token = downloadToast?.id
        // 6 秒后自动消失；期间来了新提示就尊重新的那条。
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
            guard downloadToast?.id == token else { return }
            dismissDownloadToast()
        }
    }

    private func openDownloadsFromToast() {
        dismissDownloadToast()
        showingDownloads = true
    }

    private func dismissDownloadToast() {
        withAnimation(.easeOut(duration: 0.2)) { downloadToast = nil }
    }

    /// 贴在页面下沿的横条：只有「查看」和关闭键可点，但两处都留足触摸区。
    /// 广告规则拦掉一次导航时的提示：以前静默 cancel，页面看起来就是「点了没反应」。
    private func blockedDomainBanner(_ blocked: BrowserController.BlockedNavigation) -> some View {
        HStack(spacing: 9) {
            Image(systemName: "hand.raised.fill")
                .font(.system(size: 15))
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text("已按广告规则拦截")
                    .font(.caption.weight(.semibold))
                Text(blocked.host)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 6)
            Button {
                tapFeedback()
                browserController.allowBlockedNavigation()
            } label: {
                Text("放行")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(Color.accentColor.opacity(0.16), in: Capsule())
            Button {
                tapFeedback()
                browserController.dismissBlockedNavigation()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 15))
        .overlay(RoundedRectangle(cornerRadius: 15).stroke(Color.primary.opacity(0.07), lineWidth: 1))
    }

    private func downloadToastBanner(_ toast: DownloadToastMessage) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 19))
                .foregroundStyle(.blue)
                .padding(.leading, 6)
            Text(toast.text)
                .font(.footnote)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: openDownloadsFromToast) {
                Text("查看")
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button(action: dismissDownloadToast) {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 5)
        .padding(.trailing, 4)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color(uiColor: .separator).opacity(0.25), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.16), radius: 14, y: 6)
    }

    private func downloadTitle(for url: URL) -> String? {
        if let sniffed = candidateTitles[candidateKey(url)], !sniffed.isEmpty { return sniffed }
        return currentPageTitle
    }

    private func downloadReferrer(for url: URL) -> URL? {
        candidatePages[candidateKey(url)] ?? currentPageURL
    }

    private func candidateKey(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        components.fragment = nil
        if (components.scheme == "https" && components.port == 443) ||
            (components.scheme == "http" && components.port == 80) {
            components.port = nil
        }
        return components.string ?? url.absoluteString
    }

    // MARK: - 嗅探黑名单

    /// 黑名单里的站点，小写、去重前不做额外处理，读写都过一遍规范化。
    private var videoSniffBlacklistHosts: [String] {
        videoSniffBlacklistedHosts
            .split(separator: ",")
            .map { String($0).trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty }
    }

    private func isVideoSniffBlacklisted(_ host: String?) -> Bool {
        guard let host = host?.lowercased().trimmingCharacters(in: .whitespaces), !host.isEmpty else { return false }
        return videoSniffBlacklistHosts.contains(host)
    }

    private func setVideoSniffBlacklisted(_ host: String, blocked: Bool) {
        let target = host.lowercased().trimmingCharacters(in: .whitespaces)
        guard !target.isEmpty else { return }
        var hosts = videoSniffBlacklistHosts
        if blocked {
            guard !hosts.contains(target) else { return }
            hosts.append(target)
            dropCandidates(fromHost: target)
        } else {
            hosts.removeAll { $0 == target }
        }
        videoSniffBlacklistedHosts = hosts.joined(separator: ",")
        AppDiagnostics.shared.log("SNIFF", "嗅探黑名单 \(blocked ? "加入" : "移出") host=\(target) 共\(hosts.count)个站点")
    }

    private func videoSniffBlacklistBinding(for host: String) -> Binding<Bool> {
        Binding(
            get: { isVideoSniffBlacklisted(host) },
            set: { setVideoSniffBlacklisted(host, blocked: $0) }
        )
    }

    /// 只清掉来自该站页面的候选，别的站已嗅到的结果保留。
    private func dropCandidates(fromHost host: String) {
        let target = host.lowercased()
        let kept = candidates.filter { candidate in
            guard let page = candidatePages[candidateKey(candidate)] else { return true }
            return page.host?.lowercased() != target
        }
        guard kept.count != candidates.count else { return }
        let keptKeys = Set(kept.map { candidateKey($0) })
        for candidate in candidates where !keptKeys.contains(candidateKey(candidate)) {
            let key = candidateKey(candidate)
            candidateCookies.removeValue(forKey: key)
            candidateMetadata.removeValue(forKey: key)
            candidateSizes.removeValue(forKey: key)
            candidateTitles.removeValue(forKey: key)
            candidatePages.removeValue(forKey: key)
        }
        candidates = kept
    }

    private func addCandidate(_ url: URL, cookies: [HTTPCookie], isDirectVideoResponse: Bool = false) {
        // 黑名单站点不采集：候选进不来，列表和右下角提示自然都不出现。
        if isVideoSniffBlacklisted(currentPageURL?.host ?? url.host) {
            return
        }
        AppDiagnostics.shared.log("SNIFF", "候选进入列表回调 url=\(AppDiagnostics.safeURL(url)) direct=\(isDirectVideoResponse)")
        let key = candidateKey(url)
        candidateCookies[key] = cookies
        if let sniffTitle = browserController.webView?.title?.trimmingCharacters(in: .whitespacesAndNewlines),
           !sniffTitle.isEmpty {
            candidateTitles[key] = sniffTitle
        }
        if let page = currentPageURL { candidatePages[key] = page }
        guard !candidates.contains(where: { candidateKey($0) == key }) else { return }
        candidates.insert(url, at: 0)
        let ext = url.pathExtension.lowercased()
        let isDirectVideo = isDirectVideoResponse || ["mp4", "m4v", "mov", "webm", "mkv", "avi"].contains(ext)
        candidateMetadata[key] = isDirectVideo ? "普通视频直链 · 正在获取大小…" : "正在识别播放列表…"
        if candidates.count > 20 {
            let removed = candidates.suffix(from: 20)
            for item in removed {
                let removedKey = candidateKey(item)
                candidateCookies.removeValue(forKey: removedKey)
                candidateMetadata.removeValue(forKey: removedKey)
                candidateSizes.removeValue(forKey: removedKey)
                candidateTitles.removeValue(forKey: removedKey)
                candidatePages.removeValue(forKey: removedKey)
            }
            candidates = Array(candidates.prefix(20))
        }

        guard !isDirectVideo else {
            Task {
                var request = URLRequest(url: url)
                request.httpMethod = "HEAD"
                request.timeoutInterval = 10
                if let page = candidatePages[key] ?? currentPageURL { request.setValue(page.absoluteString, forHTTPHeaderField: "Referer") }
                if let host = url.host?.lowercased() {
                    let matching = cookies.filter { cookie in
                        let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                        return (host == domain || host.hasSuffix("." + domain)) && url.path.hasPrefix(cookie.path)
                    }
                    for (name, value) in HTTPCookie.requestHeaderFields(with: matching) {
                        request.setValue(value, forHTTPHeaderField: name)
                    }
                }
                var bytes: Int64 = -1
                do {
                    let (_, response) = try await URLSession.shared.data(for: request)
                    bytes = response.expectedContentLength
                    if let http = response as? HTTPURLResponse,
                       let raw = http.value(forHTTPHeaderField: "Content-Length"),
                       let value = Int64(raw), value > 0 { bytes = value }
                } catch {}
                await MainActor.run {
                    guard candidates.contains(where: { candidateKey($0) == key }) else { return }
                    if bytes > 0 {
                        candidateSizes[key] = bytes
                        let formatter = ByteCountFormatter()
                        formatter.countStyle = .file
                        candidateMetadata[key] = "普通视频直链 · " + formatter.string(fromByteCount: bytes)
                    } else {
                        candidateMetadata[key] = "普通视频直链 · 大小未知"
                    }
                }
            }
            return
        }

        Task {
            do {
                let result = try await downloader.inspectPlaylist(url, cookies: cookies)
                guard candidates.contains(where: { candidateKey($0) == key }) else { return }
                if !result.variants.isEmpty {
                    candidateMetadata[key] = "主播放列表 · \(result.variants.count) 个清晰度"
                    for variant in result.variants {
                        let variantKey = candidateKey(variant.url)
                        let resolution = variant.resolution ?? "分辨率未知"
                        let bitrate = variant.bandwidth > 0
                            ? String(format: "%.2f Mbps", Double(variant.bandwidth) / 1_000_000)
                            : "码率未知"
                        candidateMetadata[variantKey] = "\(resolution) · \(bitrate)"
                    }
                } else if result.segmentCount > 0 {
                    if candidateMetadata[key] == nil || candidateMetadata[key] == "正在识别播放列表…" {
                        candidateMetadata[key] = "媒体播放列表 · \(result.segmentCount) 个分片"
                    }
                } else if candidateMetadata[key] == nil || candidateMetadata[key] == "正在识别播放列表…" {
                    candidateMetadata[key] = "播放列表已读取，未发现清晰度信息"
                }
            } catch {
                if candidates.contains(where: { candidateKey($0) == key }),
                   candidateMetadata[key] == nil || candidateMetadata[key] == "正在识别播放列表…" {
                    candidateMetadata[key] = "暂时无法读取播放列表"
                }
            }
        }
    }

    private var sortedCandidates: [URL] {
        candidates.sorted { left, right in
            let leftSize = candidateSizes[candidateKey(left)] ?? -1
            let rightSize = candidateSizes[candidateKey(right)] ?? -1
            if leftSize != rightSize { return leftSize > rightSize }
            return left.absoluteString < right.absoluteString
        }
    }

    private var addressBarDisplayValue: String {
        // While editing, the TextField must read back its own state. Reading
        // WKWebView.url here would overwrite every keystroke with the old page URL.
        let raw = addressBarFocused
            ? browserAddress
            : (currentPageURL?.absoluteString ?? browserAddress)
        if !addressBarFocused && !browserController.isLoading,
           let title = browserController.webView?.title?.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty { return title }
        return Self.addressText(raw)
    }

    /// 地址栏里保留 https://，只把根路径多余的结尾斜杠去掉。
    private static func addressText(_ raw: String) -> String {
        guard var components = URLComponents(string: raw), components.host != nil else { return raw }
        if components.path == "/" {
            components.path = ""
        }
        guard let value = components.string else { return raw }
        return value
    }

    /// 新标签页正在打开时的占位：显示目标域名，避免白屏或闪一帧起始页。
    private var coldStartPlaceholder: some View {
        let raw = browserAddress
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
        let host = raw.split(separator: "/").first.map(String.init) ?? "新标签页"
        return GeometryReader { proxy in
            ZStack {
                Color(uiColor: .systemBackground)
                if let snapshot = coldStartSnapshot {
                    // 上一次的画面直接铺满：内容一样，只差一条线走完，用户读不出"换过一张画"。
                    Image(uiImage: snapshot)
                        .resizable()
                        .scaledToFill()
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipped()
                        .overlay(Color(uiColor: .systemBackground).opacity(0.06))
                } else if coldStartSnapshotLoaded {
                    // 没有快照（首次安装、或关掉了恢复标签）：退回极简态，只留域名与一颗点。
                    VStack(spacing: 16) {
                        Text(host)
                            .font(.system(size: 19, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        ColdStartDot()
                    }
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .background(Color(uiColor: .systemBackground))
        .task(id: tabManager.activeTabID) {
            loadColdStartSnapshotIfNeeded()
        }
    }

    /// 只在冷启动、且这个标签确实有上次的地址时才取快照。
    /// 快照是 TabPreviewStore 切后台时存的，恢复的标签 id 不变，所以能对上。
    private func loadColdStartSnapshotIfNeeded() {
        let tabID = tabManager.activeTabID
        guard browserController.isColdStarting else {
            coldStartSnapshot = nil
            coldStartSnapshotTabID = nil
            coldStartSnapshotLoaded = false
            return
        }
        // 标签地址还是空的时候不能铺上一张像：那是别的页面，跟正要打开的没关系。
        let hasRestorableURL = !tabManager.activeTab.url.isEmpty
        coldStartSnapshot = hasRestorableURL ? TabPreviewStore.load(for: tabID) : nil
        coldStartSnapshotTabID = tabID
        coldStartSnapshotLoaded = true
    }

    /// 关掉最后一个标签页时不能留在原来那个页面：重建的空标签会复用已有 WebView 的当前状态，
    /// 看起来像“刷新”。这里显式把地址栏清空并让新标签直接显示起始页。
    private func closeTab(_ id: UUID) {
        let closingLastTab = tabManager.tabs.count <= 1
        tabTransitionStyle = .fade
        tabManager.close(id)
        tabPreviews[id] = nil
        TabPreviewStore.prune(keeping: Set(tabManager.tabs.map(\.id)))
        guard closingLastTab else { return }
        addressBarFocused = false
        browserAddress = ""
        tabManager.activeController.showStartPage()
    }

    private func copyCurrentPageURL() {
        guard let url = currentPageURL else { return }
        UIPasteboard.general.string = url.absoluteString
        addressCopyFeedback = "已复制网页地址"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { addressCopyFeedback = nil }
    }

    private var currentPageURL: URL? {
        let url = browserController.webView?.url ?? URL(string: browserAddress)
        guard let url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }

    /// 站点工具箱里那行「连接」用的口径，与地址栏小锁图标保持一致。
    private var isSecurePage: Bool {
        currentPageURL?.scheme?.lowercased() == "https"
    }

    private var currentPageTitle: String? {
        let title = browserController.webView?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let title, !title.isEmpty { return title }
        return currentPageURL?.deletingPathExtension().lastPathComponent
    }

    private var currentPageIsBookmarked: Bool {
        guard let url = currentPageURL else { return false }
        return library.isBookmarked(url)
    }

    private func toggleCurrentBookmark() {
        guard let url = currentPageURL, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        if let existing = library.bookmarks.first(where: { $0.url == url.absoluteString }) {
            library.removeBookmark(existing.id)
        } else {
            let title = browserController.webView?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let value = (title?.isEmpty == false ? title! : (url.host ?? url.absoluteString))
            library.addBookmark(url: url, title: value)
        }
    }

    private func openPlayer(
        _ url: URL,
        cookies: [HTTPCookie] = [],
        referrer: URL? = nil,
        title: String? = nil,
        subtitle: String? = nil,
        preloadedAsset: AVURLAsset? = nil,
        downloadAction: (() -> Void)? = nil
    ) {
        if url.isFileURL {
            guard localPlayingURL == nil else { return }
            localPlayingURL = url
            AppDiagnostics.shared.log("PLAYER", "从本地文件管理器直接打开：\(url.lastPathComponent)")
            return
        }
        guard playingURL == nil else { return }
        var headers = HTTPCookie.requestHeaderFields(with: cookies)
        if let referrer { headers["Referer"] = referrer.absoluteString }
        playingHeaders = headers
        playingTitle = title
        playingSubtitle = subtitle
        playingPreloadedAsset = preloadedAsset
        playingDownloadAction = downloadAction
        AppDiagnostics.shared.log("PLAYER", "请求播放资源 title=\(title ?? url.lastPathComponent) remote=\(url.isFileURL ? "false" : "true") headers=\(headers.keys.sorted().joined(separator: ","))")
        playingURL = url
    }

    private func startDirectVideoDownload(_ url: URL, cookies: [HTTPCookie]) {
        downloadQueue.enqueueDirect(url, cookies: cookies, referrer: downloadReferrer(for: url), fileName: downloadTitle(for: url))
        showingDownloads = true
    }

    private var alistDirectoryPicker: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Image(systemName: "folder.fill").foregroundStyle(.blue)
                        Text(alistDirectoryPath)
                            .font(.subheadline)
                            .lineLimit(2)
                        Spacer()
                        Button("选择此目录") { confirmAListDirectorySelection() }
                            .buttonStyle(.borderedProminent)
                            .disabled(isLoadingAListDirectories)
                    }
                }
                if alistDirectoryPath != "/" {
                    Button {
                        let parts = alistDirectoryPath.split(separator: "/")
                        alistDirectoryPath = parts.count <= 1 ? "/" : "/" + parts.dropLast().joined(separator: "/")
                        loadAListDirectories()
                    } label: {
                        Label("返回上一级", systemImage: "arrow.up.left")
                    }
                }
                Section("文件夹") {
                    if isLoadingAListDirectories {
                        HStack { Spacer(); ProgressView("正在读取目录…"); Spacer() }
                    } else if alistDirectories.isEmpty {
                        Text("此目录下没有子文件夹").foregroundStyle(.secondary)
                    } else {
                        ForEach(alistDirectories) { directory in
                            Button {
                                alistDirectoryPath = alistDirectoryPath == "/" ? "/\(directory.name)" : alistDirectoryPath + "/\(directory.name)"
                                loadAListDirectories()
                            } label: {
                                Label(directory.name, systemImage: "folder")
                                    .foregroundStyle(.primary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("选择 AList 上传目录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") {
                        let shouldReturnToFiles = returnToFilesAfterAListPicker
                        returnToFilesAfterAListPicker = false
                        showingAListDirectoryPicker = false
                        pendingAListUploadURL = nil
                        pendingAListUploadCategory = nil
                        if shouldReturnToFiles {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { showingFiles = true }
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { loadAListDirectories() } label: { Image(systemName: "arrow.clockwise") }
                        .disabled(isLoadingAListDirectories)
                }
            }
            .task { loadAListDirectories() }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func loadAListDirectories() {
        let password = alistPassword.isEmpty ? (AListCredentialStore.loadPassword() ?? "") : alistPassword
        guard !alistBaseURL.isEmpty, !alistUsername.isEmpty, !password.isEmpty else {
            errorMessage = "请先在设置中配置并测试 AList 登录。"
            showingAListDirectoryPicker = false
            return
        }
        isLoadingAListDirectories = true
        Task {
            do {
                let result = try await alistUploader.listDirectories(
                    serverAddress: alistBaseURL,
                    username: alistUsername,
                    password: password,
                    otpCode: alistOTPCode,
                    directory: alistDirectoryPath
                )
                alistDirectories = result
            } catch {
                errorMessage = "读取 AList 目录失败：\(error.localizedDescription)"
            }
            isLoadingAListDirectories = false
        }
    }

    /// 已记住的类型目录，键是 DownloadFileCategory.rawValue。
    private var rememberedAListDirectories: [String: String] {
        guard let data = alistTargetDirectoryByCategoryJSON.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return decoded.filter { !$0.value.isEmpty }
    }

    private var rememberedAListEntries: [RememberedAListDirectory] {
        let values = rememberedAListDirectories
        return DownloadFileCategory.allCases
            .filter { $0 != .all }
            .compactMap { category in
                guard let path = values[category.rawValue] else { return nil }
                return RememberedAListDirectory(category: category, path: path)
            }
    }

    private func rememberedAListDirectory(for category: DownloadFileCategory) -> String? {
        // 「全部」只是筛选用的伪类型，不参与记忆。
        guard category != .all else { return nil }
        return rememberedAListDirectories[category.rawValue]
    }

    private func rememberAListDirectory(_ path: String, for category: DownloadFileCategory) {
        guard category != .all else { return }
        var values = rememberedAListDirectories
        values[category.rawValue] = path.isEmpty ? "/" : path
        saveRememberedAListDirectories(values)
    }

    private func forgetAListDirectory(for category: DownloadFileCategory) {
        var values = rememberedAListDirectories
        values[category.rawValue] = nil
        saveRememberedAListDirectories(values)
    }

    private func clearRememberedAListDirectories() {
        alistTargetDirectoryByCategoryJSON = ""
    }

    private func saveRememberedAListDirectories(_ values: [String: String]) {
        guard !values.isEmpty,
              let data = try? JSONEncoder().encode(values),
              let text = String(data: data, encoding: .utf8) else {
            alistTargetDirectoryByCategoryJSON = ""
            return
        }
        alistTargetDirectoryByCategoryJSON = text
    }

    /// 上传该文件实际要用的目录：先看类型记忆，没有才落回「固定上传目录」。
    private func aListUploadDirectory(for fileURL: URL) -> String {
        let category = DownloadFileCategory.classify(fileURL)
        let directory = rememberedAListDirectory(for: category) ?? alistTargetDirectory
        return directory.isEmpty ? "/" : directory
    }

    private func confirmAListDirectorySelection() {
        let path = alistDirectoryPath.isEmpty ? "/" : alistDirectoryPath
        showingAListDirectoryPicker = false
        let shouldReturnToFiles = returnToFilesAfterAListPicker
        returnToFilesAfterAListPicker = false
        if let category = pendingAListUploadCategory {
            // 上传流程里选的目录只记到该文件类型名下，不动「固定上传目录」，
            // 两个入口各管各的，不会互相覆盖。
            rememberAListDirectory(path, for: category)
        } else {
            alistTargetDirectory = path
        }
        pendingAListUploadCategory = nil
        guard let fileURL = pendingAListUploadURL else { return }
        pendingAListUploadURL = nil
        performAListUpload(fileURL, targetDirectory: path)
        if shouldReturnToFiles {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                showingFiles = true
            }
        }
    }

    private var effectiveAListPassword: String {
        alistPassword.isEmpty ? (AListCredentialStore.loadPassword() ?? "") : alistPassword
    }

    private func testAListConnection() {
        let password = effectiveAListPassword
        guard !password.isEmpty else {
            alistSettingsStatus = "密码为空：请重新输入，或检查本机钥匙串中是否保存了密码。"
            return
        }
        isTestingAList = true
        alistSettingsStatus = "正在连接 AList…"
        Task {
            do {
                try await alistUploader.testConnection(
                    serverAddress: alistBaseURL,
                    username: alistUsername,
                    password: password,
                    otpCode: alistOTPCode
                )
                try AListCredentialStore.save(password: password)
                await MainActor.run {
                    alistPassword = password
                    alistSettingsStatus = "连接成功，账号密码已安全保存"
                }
            } catch {
                await MainActor.run { alistSettingsStatus = "连接失败：\(error.localizedDescription)" }
            }
            await MainActor.run { isTestingAList = false }
        }
    }

    private func uploadToAList(_ fileURL: URL) {
        let password = effectiveAListPassword
        guard !alistBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !alistUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !password.isEmpty else {
            errorMessage = "请先到设置 → AList 连接，填写服务器地址、账号和密码并测试连接。"
            return
        }

        let category = DownloadFileCategory.classify(fileURL)
        let directory = aListUploadDirectory(for: fileURL)

        if alistChooseDirectoryOnUpload {
            returnToFilesAfterAListPicker = true
            pendingAListUploadURL = fileURL
            pendingAListUploadCategory = category
            alistDirectoryPath = directory
            alistDirectories = []
            showingAListDirectoryPicker = true
        } else {
            performAListUpload(fileURL, targetDirectory: directory)
        }
    }

    private var uploadedFileURLs: Set<String> {
        Set(uploadedFileURLsJSON.split(separator: "\n").map(String.init))
    }

    private func persistUploadedFile(_ url: URL) {
        var values = uploadedFileURLs
        values.insert(url.absoluteString)
        uploadedFileURLsJSON = values.sorted().joined(separator: "\n")
    }

    private func performAListUpload(_ fileURL: URL, targetDirectory: String) {
        let password = effectiveAListPassword
        Task {
            do {
                try await alistUploader.upload(
                    fileURL: fileURL,
                    serverAddress: alistBaseURL,
                    username: alistUsername,
                    password: password,
                    otpCode: alistOTPCode,
                    targetDirectory: targetDirectory
                )
                persistUploadedFile(fileURL)
            } catch {
                errorMessage = "AList 上传失败：\(error.localizedDescription)"
            }
        }
    }

    private func formattedFileDate(_ url: URL) -> String {
        let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
        return date.formatted(date: .numeric, time: .shortened)
    }

    private func openHomePage() {
        AppDiagnostics.shared.log("UI", "主页按钮执行，主页类型=\(browserHomePage)")
        if browserHomePage == "custom" {
            let raw = browserCustomHomeURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else {
                browserAddress = ""
                tabManager.update(tabManager.activeTabID, url: "", title: "起始页")
                browserController.showStartPage()
                return
            }
            let normalized = raw.contains("://") ? raw : "https://" + raw
            guard let url = URL(string: normalized), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else {
                errorMessage = "主页网址无效，请在设置中检查。"
                return
            }
            browserAddress = url.absoluteString
            tabManager.update(tabManager.activeTabID, url: url.absoluteString, title: url.host ?? "主页")
            browserController.load(url)
        } else {
            browserAddress = ""
            tabManager.update(tabManager.activeTabID, url: "", title: "起始页")
            browserController.showStartPage()
        }
    }

    private func loadBrowserAddress() {
        let raw = browserAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        let hasWhitespace = raw.rangeOfCharacter(from: .whitespacesAndNewlines) != nil
        let normalized = raw.contains("://") ? raw : "https://" + raw
        if !hasWhitespace, let url = URL(string: normalized),
           let host = url.host, host.contains("."), !host.hasPrefix(".") {
            var targetURL = url
            if tabManager.activeTab.desktopMode && tabManager.activeTab.stripMobilePrefix,
               let host = url.host, host.lowercased().hasPrefix("m."),
               var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                components.host = String(host.dropFirst(2))
                if let stripped = components.url { targetURL = stripped }
            }
            browserAddress = targetURL.absoluteString
            openAddress(targetURL)
            return
        }
        let query = raw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? raw
        let prefix: String
        switch defaultSearchEngine {
        case "baidu": prefix = "https://www.baidu.com/s?wd="
        case "google": prefix = "https://www.google.com/search?q="
        case "duckduckgo": prefix = "https://duckduckgo.com/?q="
        default: prefix = "https://www.bing.com/search?q="
        }
        if let url = URL(string: prefix + query) {
            browserAddress = url.absoluteString
            openAddress(url)
        }
    }

    /// 地址栏提交时决定用不用占位：空标签页（起始页或者还没呈现出过内容）会先亮占位，
    /// 已经有内容的页面则直接换，旧页面留到 didCommit 再退，中间不闪白。
    private func openAddress(_ url: URL) {
        if browserController.isShowingStartPage || !browserController.hasPresentedContent {
            browserController.beginColdNavigation(to: url)
        } else {
            browserController.load(url)
        }
    }

    private func checkAdRulesAutoUpdate() {
        let interval: TimeInterval
        switch adRulesAutoUpdate {
        case "daily": interval = 24 * 60 * 60
        case "weekly": interval = 7 * 24 * 60 * 60
        default: return
        }
        AdBlockStore.shared.refreshIfNeeded(interval: interval)
    }

    private func startDirectFileURLDownload() {
        let raw = directFileURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = raw.contains("://") ? raw : "https://" + raw
        guard let url = URL(string: normalized), ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else {
            errorMessage = "请输入有效的 HTTP 或 HTTPS 文件直链。"
            return
        }
        downloadQueue.enqueueDirect(url, referrer: currentPageURL)
        directFileURL = ""
        showingDownloads = true
    }

    private func parseDirectURL() {
        let raw = directURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = raw.contains("://") ? raw : "https://" + raw
        guard let url = URL(string: normalized), ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else {
            errorMessage = "请输入有效的 HTTP 或 HTTPS M3U8 地址。"
            return
        }
        inspect(url, cookies: [], presentSheet: true)
    }

    private func inspect(_ url: URL, cookies: [HTTPCookie], presentSheet: Bool = true) {
        pendingURL = url
        pendingCookies = cookies
        selectedVariantURL = nil
        variants = []
        parsedSegmentCount = 0
        parsedDuration = 0
        parsedIsEndList = false
        errorMessage = nil
        isInspecting = true
        Task {
            do {
                let result = try await downloader.inspectPlaylist(url, cookies: cookies)
                await MainActor.run {
                    variants = result.variants
                    parsedSegmentCount = result.segmentCount
                    parsedDuration = result.duration
                    parsedIsEndList = result.isEndList
                    selectedVariantURL = result.variants.first?.url
                    isInspecting = false
                    if presentSheet { showingVariants = true }
                }
            } catch {
                await MainActor.run { isInspecting = false; errorMessage = error.localizedDescription }
            }
        }
    }

    private func startPendingDownload() {
        guard let url = selectedVariantURL ?? pendingURL else { return }
        showingVariants = false
        directURL = ""
        pendingURL = nil
        selectedVariantURL = nil
        variants = []
        startDownload(url, cookies: pendingCookies)
        pendingCookies = []
    }

    private func formattedDuration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "未知" }
        let total = Int(seconds.rounded())
        let hours = total / 3600, minutes = (total % 3600) / 60, secs = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, secs) : String(format: "%d:%02d", minutes, secs)
    }

    private func startDownload(_ url: URL, cookies: [HTTPCookie]) {
        downloadQueue.enqueueHLS(url, cookies: cookies, fileName: downloadTitle(for: url), stripMarkedAds: hlsDownloadStripMarkedAds)
        showingDownloads = true
    }

    /// 重新扫 Documents 刷新文件列表。
    /// - Parameter immediate: 冷启动首屏要立刻有内容；其余场景合并 0.12 秒，
    ///   避免同一轮里下载完成 / 上传完成 / 封装完成各改一次数据源。
    private func refreshFiles(immediate: Bool = false) {
        pendingFileRefresh?.cancel()
        if immediate {
            pendingFileRefresh = nil
            reloadFilesNow()
            return
        }
        let work = DispatchWorkItem { reloadFilesNow() }
        pendingFileRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    private func reloadFilesNow() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: documents,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        let next = urls.filter { !$0.hasDirectoryPath && $0.pathExtension.lowercased() != "log" }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedDescending }
        let existing = Set(next.map(\.absoluteString))
        // 这次刷新同时会改历史记录和文件列表。两个 @Published 各自带着动画进同一帧，
        // List 的 diff 就会拿到前后不一致的行数（Invalid Number of Items）。
        // 整段关掉动画、一次改到位，宁可少一段过渡也不能崩。
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            library.reconcileDownloadHistory(existingFileURLs: existing)
            let uploaded = uploadedFileURLs.intersection(existing)
            if uploaded != uploadedFileURLs {
                uploadedFileURLsJSON = uploaded.sorted().joined(separator: "\n")
            }
            // 内容没变就不赋值：少一次无意义的 diff，就少一次 UICollectionView 对不上的机会。
            guard next.map(\.absoluteString) != localFiles.map(\.absoluteString) else { return }
            localFiles = next
        }
    }

    private func packageExistingTS(_ url: URL) {
        // 连点两次会各起一轮封装，产出一堆 -UUID.mp4；同一文件只允许跑一轮。
        guard !packagingFiles.contains(url.path) else { return }
        packagingFiles.insert(url.path)
        packageStatus[url.path] = "正在封装 MP4…"
        let packager = HLSDownloadManager()
        packageCancellables[url.path] = packager.$status
            .receive(on: DispatchQueue.main)
            .sink { value in packageStatus[url.path] = value }
        Task {
            do {
                _ = try await packager.packageExistingTransportStream(url)
                refreshFiles()
                // 转换成功再问一次要不要删源 TS：不同文件情况不一样，别用一个全局开关替用户决定。
                pendingDeleteSourceURL = url
                showingDeleteSourcePrompt = true
            } catch {
                errorMessage = "TS 封装失败：\(error.localizedDescription)"
            }
            packageCancellables[url.path] = nil
            packageStatus[url.path] = nil
            packagingFiles.remove(url.path)
        }
    }

    private func beginRename(_ url: URL) {
        renameTarget = url
        renameText = url.deletingPathExtension().lastPathComponent
        showingRename = true
    }

    private func renameSelectedFile() {
        guard let source = renameTarget else { return }
        let stem = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stem.isEmpty else { errorMessage = "文件名不能为空。"; return }
        let safeStem = stem.replacingOccurrences(of: "/", with: "_")
        let destination = source.deletingLastPathComponent()
            .appendingPathComponent(safeStem)
            .appendingPathExtension(source.pathExtension)
        guard destination != source else { renameTarget = nil; return }
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            errorMessage = "同名文件已存在，请换一个名称。"
            return
        }
        do {
            try FileManager.default.moveItem(at: source, to: destination)
            if uploadedFileURLs.contains(source.absoluteString) {
                var values = uploadedFileURLs
                values.remove(source.absoluteString)
                values.insert(destination.absoluteString)
                uploadedFileURLsJSON = values.sorted().joined(separator: "\n")
            }
            if let entry = library.history.first(where: { $0.fileURL == source.absoluteString }) {
                library.removeHistory(entry.id)
                library.recordDownload(fileURL: destination, sourceURL: entry.sourceURL.flatMap { URL(string: $0) })
            }
            renameTarget = nil
            refreshFiles()
        } catch {
            errorMessage = "重命名失败：\(error.localizedDescription)"
        }
    }

    private func deleteFile(_ url: URL) {
        guard let index = localFiles.firstIndex(of: url) else { return }
        deleteFiles(at: IndexSet(integer: index))
    }

    // MARK: - 文件列表：行、排序、分组

    private func fileRow(_ url: URL) -> some View {
        DownloadedFileRow(
            url: url,
            sizeText: fileSize(url),
            dateText: Self.fileTimeFormatter.string(from: fileDate(url)),
            isUploaded: uploadedFileURLs.contains(url.absoluteString),
            isUploading: alistUploader.currentFilePath == url.path,
            uploadProgress: alistUploader.progress,
            isPackaging: packagingFiles.contains(url.path),
            packagingStatus: packageStatus[url.path],
            onOpen: {
                if DownloadFileCategory.classify(url) == .video { openPlayer(url) }
            },
            onUpload: { uploadToAList(url) }
        )
        .background(
            Color(uiColor: .secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color(uiColor: .separator).opacity(0.22), lineWidth: 0.5)
        )
        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) { deleteFile(url) } label: {
                Label("删除", systemImage: "trash")
            }
            if url.pathExtension.lowercased() == "ts" {
                Button { packageExistingTS(url) } label: {
                    Label("封装 MP4", systemImage: "arrow.triangle.2.circlepath")
                }
                .tint(.indigo)
            }
            Button { beginRename(url) } label: {
                Label("重命名", systemImage: "pencil")
            }
            .tint(.orange)
            Button { sharingFile = ShareRequest(url: url) } label: {
                Label("分享", systemImage: "square.and.arrow.up")
            }
            .tint(.blue)
        }
    }

    private var fileCategoryCounts: [DownloadFileCategory: Int] {
        var counts: [DownloadFileCategory: Int] = [:]
        for url in localFiles {
            let category = DownloadFileCategory.classify(url)
            counts[category, default: 0] += 1
            counts[.all, default: 0] += 1
        }
        return counts
    }

    private var queueCategoryCounts: [DownloadFileCategory: Int] {
        var counts: [DownloadFileCategory: Int] = [:]
        for item in downloadQueue.items {
            counts[item.fileCategory, default: 0] += 1
            counts[.all, default: 0] += 1
        }
        return counts
    }

    private var filteredFiles: [URL] {
        localFiles
            .filter { selectedFileCategory.includes($0) }
            .sorted { lhs, rhs in
                switch fileSortOrder {
                case .time: return fileDate(lhs) > fileDate(rhs)
                case .name: return lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent) == .orderedAscending
                case .size: return fileBytes(lhs) > fileBytes(rhs)
                }
            }
    }

    /// 按时间排序时按「今天 / 昨天 / 本周 / 更早」分组；按名称或大小时就是一整组。
    private var fileGroups: [FileGroup] {
        let files = filteredFiles
        guard fileSortOrder == .time else {
            // 标题里的数量会变，Section 身份不能跟着变，固定成 "all"。
            return files.isEmpty ? [] : [FileGroup(id: "all", title: "共 \(files.count) 个文件", files: files)]
        }
        var order: [String] = []
        var buckets: [String: [URL]] = [:]
        for url in files {
            let label = fileGroupLabel(for: fileDate(url))
            if buckets[label] == nil { order.append(label) }
            buckets[label, default: []].append(url)
        }
        return order.map { FileGroup(title: $0, files: buckets[$0] ?? []) }
    }

    private static let fileTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter
    }()

    private func fileDate(_ url: URL) -> Date {
        let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        return values?.creationDate ?? values?.contentModificationDate ?? .distantPast
    }

    private func fileBytes(_ url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }

    private func fileGroupLabel(for date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "今天" }
        if calendar.isDateInYesterday(date) { return "昨天" }
        if let week = calendar.dateInterval(of: .weekOfYear, for: Date()), week.contains(date) { return "本周" }
        return "更早"
    }

    private func fileSize(_ url: URL) -> String {
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(bytes))
    }

    private func deleteFiles(at offsets: IndexSet) {
        let targets = offsets.compactMap { localFiles.indices.contains($0) ? localFiles[$0] : nil }
        guard !targets.isEmpty else { return }
        // 删除时只动列表本身，并且不做动画。
        // 以前在同一个批量更新里顺带改了 library.history（@Published）、
        // uploadedFileURLsJSON（@AppStorage）、packagingFiles（@State）三份状态，
        // 任意一份都会在删除动画进行中再触发一次视图更新，UICollectionView
        // 读到的行数就和这次删除对不上，报 Invalid Number of Items 直接 abort。
        for url in targets {
            try? FileManager.default.removeItem(at: url)
        }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            localFiles.remove(atOffsets: offsets)
        }
        // 其余派生状态推到下一轮 runloop 再改，和 List 这次更新彻底错开。
        DispatchQueue.main.async {
            var uploaded = uploadedFileURLs
            for url in targets {
                if let entry = library.history.first(where: { $0.fileURL == url.absoluteString }) {
                    library.removeHistory(entry.id)
                }
                uploaded.remove(url.absoluteString)
                packagingFiles.remove(url.path)
                packageStatus[url.path] = nil
                packageCancellables[url.path]?.cancel()
                packageCancellables[url.path] = nil
            }
            if uploaded != uploadedFileURLs {
                uploadedFileURLsJSON = uploaded.sorted().joined(separator: "\n")
            }
        }
    }
}

/// 诊断日志二级页：只有点进来才读取日志正文，避免设置页每次开都加载几万字。
struct AppDiagnosticsLogView: View {
    @ObservedObject private var diagnostics = AppDiagnostics.shared
    @State private var showFullLog = false
    /// 点完立刻回一行字，2.5 秒后自动消失；这页以前点完屏幕毫无变化，看不出复制到底成功没有。
    @State private var copyHint: String?
    @State private var copyHintToken = 0
    @State private var refreshHint: String?
    @State private var refreshHintToken = 0

    private var previewText: String {
        let text = diagnostics.recentText
        guard !showFullLog else { return text.isEmpty ? "暂无日志" : text }
        guard !text.isEmpty else { return "暂无日志" }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.suffix(120).joined(separator: "\n")
    }

    var body: some View {
        List {
            Section {
                Button {
                    copyRecentLog()
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Label("复制最近 200 行", systemImage: "doc.on.doc")
                        if let copyHint {
                            Text(copyHint)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                ShareLink(item: diagnostics.exportURL()) {
                    Label("导出日志文件", systemImage: "square.and.arrow.up")
                }
                Button {
                    refreshLog()
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Label("刷新日志", systemImage: "arrow.clockwise")
                        if let refreshHint {
                            Text(refreshHint)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
            }

            Section {
                Text(previewText)
                    .font(.system(size: 10, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(showFullLog ? "只看最近 120 行" : "加载完整日志") {
                    showFullLog.toggle()
                    if showFullLog { diagnostics.refresh() }
                }
                .font(.caption)
            } header: {
                Text(showFullLog ? "完整日志" : "最近 120 行")
            } footer: {
                Text("从应用启动开始记录，最多约 2MB；相同事件自动合并；复制仅包含最近 200 行。")
            }
        }
        .navigationTitle("诊断日志")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { diagnostics.refresh() }
    }

    /// 复制：先确认真有内容再写剪贴板，成功和失败都给触感和一行字。
    /// 之前只写剪贴板就返回，日志为空时也一样安静，用户没法判断复制上没有。
    private func copyRecentLog() {
        let text = diagnostics.copyRecent(maxLines: 200)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true).count
        AppDiagnostics.shared.log("UI", "点击复制日志 行数=\(lines) 字符=\(text.count)")
        guard lines > 0, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            flashCopyHint("没有可复制的日志")
            return
        }
        UIPasteboard.general.string = text
        // 回读一次：极少见的情况下剪贴板没吃下这次写入，直接说"已复制"就成了假汇报。
        guard (UIPasteboard.general.string ?? "").isEmpty == false else {
            AppDiagnostics.shared.log("UI", "复制日志失败：写入后回读为空")
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            flashCopyHint("剪贴板没写入，再点一次")
            return
        }
        AppDiagnostics.shared.log("UI", "复制日志成功 行数=\(lines)")
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        flashCopyHint("已复制 \(lines) 行")
    }

    private func refreshLog() {
        diagnostics.refresh()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let count = diagnostics.recentText.split(separator: "\n", omittingEmptySubsequences: true).count
        flashRefreshHint(count > 0 ? "已刷新 · \(count) 行" : "日志还是空的")
    }

    private func flashCopyHint(_ text: String) {
        copyHint = text
        copyHintToken += 1
        let token = copyHintToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            if copyHintToken == token { copyHint = nil }
        }
    }

    private func flashRefreshHint(_ text: String) {
        refreshHint = text
        refreshHintToken += 1
        let token = refreshHintToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            if refreshHintToken == token { refreshHint = nil }
        }
    }
}

/// 图标按钮的按下反馈：轻微缩小 + 变暗，配合轻震动，点一下就有回应。
private struct PressScaleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.86 : 1)
            .opacity(configuration.isPressed ? 0.55 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// 冷启动占位里唯一的动效。夜间靠外发光，日间靠一圈涟漪——
/// 白底上没有发光可言，加 glow 只会变灰雾，所以两种外观换的是表达，不是亮度。
private struct ColdStartDot: View {
    @Environment(\.colorScheme) private var colorScheme
    @State private var animating = false

    var body: some View {
        ZStack {
            if colorScheme == .dark {
                Circle()
                    .fill(Color(uiColor: .systemBlue))
                    .frame(width: 6, height: 6)
                    .shadow(color: Color(uiColor: .systemBlue).opacity(0.85), radius: 7)
                    .scaleEffect(animating ? 1 : 0.82)
                    .opacity(animating ? 1 : 0.62)
            } else {
                Circle()
                    .stroke(Color(uiColor: .systemBlue).opacity(0.28), lineWidth: 1)
                    .frame(width: 22, height: 22)
                    .scaleEffect(animating ? 1.5 : 0.62)
                    .opacity(animating ? 0 : 0.9)
                Circle()
                    .fill(Color(uiColor: .systemBlue))
                    .frame(width: 8, height: 8)
            }
        }
        .frame(width: 26, height: 26)
        .onAppear {
            guard !animating else { return }
            withAnimation(colorScheme == .dark
                          ? .easeInOut(duration: 1.4).repeatForever(autoreverses: true)
                          : .easeOut(duration: 1.6).repeatForever(autoreverses: false)) {
                animating = true
            }
        }
    }
}

private extension View {
    /// 只在需要时注册拖拽，避免拖拽自身的长按识别和业务长按抢手势。
    @ViewBuilder
    func draggableWhen<T: Transferable>(_ enabled: Bool, _ payload: T) -> some View {
        if enabled {
            draggable(payload)
        } else {
            self
        }
    }
}
