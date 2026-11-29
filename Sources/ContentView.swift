import SwiftUI
import AVKit
import AVFoundation
import WebKit
import UIKit

private struct LocalVideoThumbnail: View {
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

private struct BrowserShortcut: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var title: String
    var icon: String
    var url: String
    var isTVBox: Bool

    static let defaults: [BrowserShortcut] = [
        BrowserShortcut(title: "TVBox", icon: "play.tv", url: "", isTVBox: true),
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
        let initialType = shortcut.isTVBox ? "tvbox" : (shortcut.url.hasPrefix("app://") ? String(shortcut.url.dropFirst(6)) : "web")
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
                                    shortcutType = suggestion.isTVBox ? "tvbox" : (suggestion.url.hasPrefix("app://") ? String(suggestion.url.dropFirst(6)) : "web")
                                }
                            }
                        }
                    }
                }
                Picker("入口类型", selection: $shortcutType) {
                    Text("网页").tag("web")
                    Text("TVBox").tag("tvbox")
                    Text("下载管理").tag("downloads")
                    Text("已下载文件").tag("files")
                    Text("书签").tag("bookmarks")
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
                        let specialIcons = ["downloads": "arrow.down.circle", "files": "folder", "bookmarks": "bookmark"]
                        updated.icon = shortcutType == "tvbox" ? "play.tv" : (shortcutType == "web" ? (icon.isEmpty ? "globe" : icon) : (specialIcons[shortcutType] ?? "square.grid.2x2"))
                        updated.url = shortcutType == "tvbox" ? "" : (shortcutType == "web" ? normalized : "app://\(shortcutType)")
                        updated.isTVBox = shortcutType == "tvbox"
                        onSave(updated)
                        dismiss()
                    }
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (shortcutType == "web" && url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                }
                ToolbarItem(placement: .bottomBar) {
                    Button("删除此入口", role: .destructive) {
                        onDelete(shortcut.id)
                        dismiss()
                    }
                }
            }
        }
    }
}

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var addressBarFocused: Bool
    @State private var addressCopyFeedback: String?
    @StateObject private var downloader = HLSDownloadManager()
    @StateObject private var library = BrowserLibraryStore()
    @StateObject private var tabManager = BrowserTabManager()
    @StateObject private var downloadQueue = DownloadQueueManager()
    @StateObject private var alistUploader = AListUploadManager()
    @StateObject private var appUpdateService = AppUpdateService()
    private var browserController: BrowserController { tabManager.activeController }
    @State private var showingBrowserMenu = false
    @State private var showingDownloads = false
    @State private var showingFiles = false
    @State private var showingTabOverview = false
    @State private var tabPreviews: [UUID: UIImage] = [:]
    @AppStorage("browserDesktopMode") private var browserDesktopMode = false
    @AppStorage("browserStripMobilePrefix") private var browserStripMobilePrefix = false
    @AppStorage("browserZoomLevel") private var browserZoomLevel = 1.0
    @AppStorage("hlsSniffingEnabled") private var hlsSniffingEnabled = true
    @AppStorage("hlsDownloadStripMarkedAds") private var hlsDownloadStripMarkedAds = true
    @AppStorage("hlsDeleteSourceAfterManualConvert") private var deleteSourceAfterManualConvert = false
    @AppStorage("videoSniffingEnabled") private var videoSniffingEnabled = true
    @AppStorage("adRedirectBlockingEnabled") private var adRedirectBlockingEnabled = false
    @AppStorage("popupBlockingEnabled") private var popupBlockingEnabled = false
    @AppStorage("customAdDomains") private var customAdDomains = ""
    @AppStorage("subscribedAdDomains") private var subscribedAdDomains = ""
    @AppStorage("subscribedAdCosmeticRules") private var subscribedAdCosmeticRules = ""
    @AppStorage("adRulesAutoUpdate") private var adRulesAutoUpdate = "never"
    @AppStorage("adRulesLastUpdatedAt") private var adRulesLastUpdatedAt = 0.0
    @AppStorage("adRulesSkippedCount") private var adRulesSkippedCount = 0
    @State private var isRefreshingAdRules = false
    @State private var adRulesStatus = "尚未更新订阅规则"
    @AppStorage("defaultSearchEngine") private var defaultSearchEngine = "bing"
    @AppStorage("browserHomePage") private var browserHomePage = "start"
    @AppStorage("browserCustomHomeURL") private var browserCustomHomeURL = ""
    @AppStorage("browserMenuDownloadOrder") private var browserMenuDownloadOrder = "downloads,files"
    @AppStorage("browserMenuBrowserOrder") private var browserMenuBrowserOrder = "history,bookmarks,sniff,share"
    @AppStorage("browserMenuDisplayOrder") private var browserMenuDisplayOrder = "desktop,strip,zoom"
    @AppStorage("browserMenuActionOrder") private var browserMenuActionOrder = "refresh,copy,settings"
    @AppStorage("alistBaseURL") private var alistBaseURL = ""
    @AppStorage("alistUsername") private var alistUsername = ""
    @AppStorage("alistTargetDirectory") private var alistTargetDirectory = "/"
    @AppStorage("alistChooseDirectoryOnUpload") private var alistChooseDirectoryOnUpload = false
    @State private var showingAListDirectoryPicker = false
    @State private var returnToFilesAfterAListPicker = false
    @State private var alistDirectoryPath = "/"
    @State private var alistDirectories: [AListDirectory] = []
    @State private var isLoadingAListDirectories = false
    @State private var pendingAListUploadURL: URL?
    @State private var menuEditMode: EditMode = .inactive
    @State private var showingBrowserCandidates = false
    @State private var showingBrowsingHistory = false
    @State private var showingBookmarks = false
    @AppStorage("browserHomeShortcuts") private var browserHomeShortcutsData = ""
    @State private var isEditingHomeShortcuts = false
    @State private var editingHomeShortcut: BrowserShortcut?
    @State private var showingTVBox = false

    // Browser
    @State private var browserAddress = ""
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
    @State private var isTestingAList = false
    @AppStorage("uploadedFileURLs.v1") private var uploadedFileURLsJSON = ""
    @State private var renameTarget: URL?
    @State private var renameText = ""
    @State private var showingRename = false

    // Local files
    @State private var localFiles: [URL] = []
    @State private var packagingFiles: Set<String> = []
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
            refreshFiles()
            if alistPassword.isEmpty { alistPassword = AListCredentialStore.loadPassword() ?? "" }
            checkAdRulesAutoUpdate()
            downloadQueue.onCompleted = { url, sourceURL in
                library.recordDownload(fileURL: url, sourceURL: sourceURL)
                refreshFiles()
            }
            browserAddress = tabManager.activeTab.url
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
        .onChange(of: scenePhase) { phase in
            AppDiagnostics.shared.log("APP", "scenePhase=\(String(describing: phase))")
            if phase == .active { downloadQueue.applicationDidBecomeActive() }
        }
        .sheet(isPresented: $showingVariants) {
            variantPicker
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .confirmationDialog("发现新版本", isPresented: $showingAppUpdatePrompt, titleVisibility: .visible) {
            Button("立即更新") { appUpdateService.openOTA() }
            Button("稍后", role: .cancel) {}
        } message: {
            if let latest = appUpdateService.latest {
                Text("HLS 下载器 \(latest.version)（构建 \(latest.build)）已发布。\n\(latest.releaseNotes)")
            }
        }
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

    private var browserTab: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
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
                                if focused { browserAddress = currentPageURL?.absoluteString ?? browserAddress }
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
                        Button { browserController.stopLoading() } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                    } else {
                        Button { browserController.reload() } label: {
                            Image(systemName: "arrow.clockwise").foregroundStyle(.secondary)
                        }.disabled(currentPageURL == nil)
                    }
                    Button(action: toggleCurrentBookmark) {
                        Image(systemName: currentPageIsBookmarked ? "bookmark.fill" : "bookmark")
                    }.disabled(currentPageURL == nil)
                }
                .font(.system(size: 16))
                .padding(.horizontal, 14)
                .frame(height: 46)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
                .overlay(Capsule().stroke(Color(uiColor: .separator).opacity(0.2)))
                .padding(.horizontal, 14).padding(.vertical, 8)

                if browserController.showsNavigationProgress {
                    ProgressView(value: browserController.estimatedProgress)
                        .progressViewStyle(.linear)
                        .tint(.blue)
                        .frame(height: 2)
                        .padding(.horizontal, 14)
                        .padding(.top, -5)
                        .padding(.bottom, 3)
                }

                ZStack {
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
                            tabManager.addTab(url: url)
                            browserAddress = url?.absoluteString ?? ""
                            showingTabOverview = false
                        },
                        isSniffingEnabled: hlsSniffingEnabled,
                        isVideoSniffingEnabled: videoSniffingEnabled,
                        isAdRedirectBlockingEnabled: adRedirectBlockingEnabled,
                        isPopupBlockingEnabled: popupBlockingEnabled,
                        customAdDomains: customAdDomains + "\n" + subscribedAdCosmeticRules,
                        isDesktopMode: browserDesktopMode,
                        stripMobilePrefix: browserStripMobilePrefix,
                        zoomLevel: browserZoomLevel
                    )
                    .id(tabManager.activeTabID.uuidString + browserController.webViewID.uuidString)

                    if browserController.isShowingStartPage {
                        ScrollView {
                            VStack(spacing: 24) {
                                VStack(spacing: 8) {
                                    Image(systemName: "safari").font(.system(size: 44, weight: .light)).foregroundStyle(.blue)
                                    Text("轻装上网").font(.title3.weight(.semibold))
                                    Text("搜索，或输入网址开始浏览").font(.caption).foregroundStyle(.secondary)
                                }
                                HStack {
                                    Text("快捷入口").font(.headline)
                                    Spacer()
                                    Button(isEditingHomeShortcuts ? "完成" : "编辑") {
                                        isEditingHomeShortcuts.toggle()
                                    }.font(.subheadline.weight(.medium))
                                }
                                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: 4), spacing: 20) {
                                    ForEach(homeShortcuts) { shortcut in
                                        Button {
                                            if isEditingHomeShortcuts {
                                                editingHomeShortcut = shortcut
                                            } else if shortcut.isTVBox {
                                                showingTVBox = true
                                            } else if shortcut.url == "app://downloads" {
                                                showingDownloads = true
                                            } else if shortcut.url == "app://files" {
                                                showingFiles = true
                                            } else if shortcut.url == "app://bookmarks" {
                                                showingBookmarks = true
                                            } else if let url = URL(string: shortcut.url) {
                                                browserAddress = url.absoluteString
                                                browserController.load(url)
                                            }
                                        } label: {
                                            VStack(spacing: 8) {
                                                Image(systemName: shortcut.icon)
                                                    .font(.system(size: 21))
                                                    .foregroundStyle(.primary)
                                                    .frame(width: 54, height: 54)
                                                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 17))
                                                Text(shortcut.title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                            }.frame(maxWidth: .infinity)
                                        }
                                        .buttonStyle(.plain)
                                        .onLongPressGesture { isEditingHomeShortcuts = true }
                                        .draggable(shortcut.id.uuidString)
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
                                            VStack(spacing: 8) {
                                                Image(systemName: "plus")
                                                    .font(.system(size: 21))
                                                    .foregroundStyle(.secondary)
                                                    .frame(width: 54, height: 54)
                                                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 17))
                                                Text("添加").font(.caption).foregroundStyle(.secondary)
                                            }.frame(maxWidth: .infinity)
                                        }.buttonStyle(.plain)
                                    }
                                    if homeShortcuts.count >= 8 && isEditingHomeShortcuts {
                                        Button {
                                            editingHomeShortcut = BrowserShortcut(title: "", icon: "globe", url: "", isTVBox: false)
                                        } label: {
                                            VStack(spacing: 8) {
                                                Image(systemName: "plus")
                                                    .font(.system(size: 21))
                                                    .foregroundStyle(.secondary)
                                                    .frame(width: 54, height: 54)
                                                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 17))
                                                Text("添加").font(.caption).foregroundStyle(.secondary)
                                            }.frame(maxWidth: .infinity)
                                        }.buttonStyle(.plain)
                                    }
                                }
                                if isEditingHomeShortcuts {
                                    Text("编辑模式：长按后拖动排序；点击入口修改或删除，也可从已有标签和收藏中添加。")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .padding(.horizontal, 20)
                            .padding(.top, 38)
                            .padding(.bottom, 28)
                        }
                        .background(Color(uiColor: .systemBackground))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                HStack(spacing: 0) {
                    browserTool("chevron.left", disabled: !browserController.canGoBack) { browserController.goBack() }
                    browserTool("chevron.right", disabled: !browserController.canGoForward) { browserController.goForward() }
                    browserTool("house") { openHomePage() }
                    Button { captureTabPreviews(); showingTabOverview = true } label: {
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
                    }
                    .buttonStyle(.plain)
                    Button { showingBrowserMenu = true } label: {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: "line.3.horizontal")
                                .font(.system(size: 19, weight: .medium))
                                .frame(maxWidth: .infinity, minHeight: 48)
                            if !candidates.isEmpty {
                                Circle().fill(.blue).frame(width: 7, height: 7).offset(x: -12, y: 9)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 8)
                .background(.ultraThinMaterial)
                .overlay(alignment: .top) {
                    Rectangle().fill(Color(uiColor: .separator).opacity(0.2)).frame(height: 0.5)
                }
            }
            .background(Color(uiColor: .systemBackground))
            .navigationBarHidden(true)
            .sheet(isPresented: $showingBrowserCandidates) { browserCandidatesSheet }
            .sheet(isPresented: $showingBrowsingHistory) { browsingHistorySheet }
            .sheet(isPresented: $showingBookmarks) { browserBookmarksSheet }
            .sheet(isPresented: $showingDownloads) { downloadsTab }
            .sheet(isPresented: $showingFiles) { filesTab }
            .sheet(isPresented: $showingAListDirectoryPicker) { alistDirectoryPicker }
            .sheet(isPresented: $showingBrowserMenu) {
                browserMenuSheet
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
            .sheet(isPresented: $showingTabOverview) {
                tabOverviewSheet
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
            .navigationDestination(isPresented: $showingTVBox) {
                TVBoxSourceView(downloadQueue: downloadQueue, onOpenDownloads: { showingDownloads = true }, onOpenFiles: { showingFiles = true })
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
                    saveHomeShortcuts(homeShortcuts.filter { $0.id != id })
                }
            }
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

    private var browserMenuSheet: some View {
        NavigationStack {
            List {
                Section("下载器") {
                    ForEach(orderedMenuItems(browserMenuDownloadOrder, defaults: ["downloads", "files"]), id: \.self) { item in
                        browserMenuRow(item)
                    }
                    .onMove { source, destination in
                        moveMenuItems(source, to: destination, raw: browserMenuDownloadOrder, defaults: ["downloads", "files"]) {
                            browserMenuDownloadOrder = $0
                        }
                    }
                }
                Section("浏览器") {
                    ForEach(orderedMenuItems(browserMenuBrowserOrder, defaults: ["history", "bookmarks", "sniff", "share"]), id: \.self) { item in
                        browserMenuRow(item)
                    }
                    .onMove { source, destination in
                        moveMenuItems(source, to: destination, raw: browserMenuBrowserOrder, defaults: ["history", "bookmarks", "sniff", "share"]) {
                            browserMenuBrowserOrder = $0
                        }
                    }
                }
                Section("网页显示") {
                    ForEach(orderedMenuItems(browserMenuDisplayOrder, defaults: ["desktop", "strip", "zoom"]), id: \.self) { item in
                        browserMenuRow(item)
                    }
                    .onMove { source, destination in
                        moveMenuItems(source, to: destination, raw: browserMenuDisplayOrder, defaults: ["desktop", "strip", "zoom"]) {
                            browserMenuDisplayOrder = $0
                        }
                    }
                }
                Section("页面操作") {
                    ForEach(orderedMenuItems(browserMenuActionOrder, defaults: ["refresh", "copy", "settings"]), id: \.self) { item in
                        browserMenuRow(item)
                    }
                    .onMove { source, destination in
                        moveMenuItems(source, to: destination, raw: browserMenuActionOrder, defaults: ["refresh", "copy", "settings"]) {
                            browserMenuActionOrder = $0
                        }
                    }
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

    @ViewBuilder
    private func browserMenuRow(_ item: String) -> some View {
        switch item {
        case "downloads":
            NavigationLink { downloadsTab } label: { Label("下载管理 · 解析与下载任务", systemImage: "arrow.down.circle.fill") }
        case "files":
            NavigationLink { filesTab } label: { Label("已下载文件", systemImage: "folder") }
        case "history":
            menuAction("历史记录", icon: "clock.arrow.circlepath") { showingBrowserMenu = false; showingBrowsingHistory = true }
        case "bookmarks":
            menuAction("书签", icon: "bookmark") { showingBrowserMenu = false; showingBookmarks = true }
        case "sniff":
            menuAction("视频嗅探（\(candidates.count)）", icon: "dot.radiowaves.left.and.right") { showingBrowserMenu = false; showingBrowserCandidates = true }
        case "share":
            menuAction("分享网页", icon: "square.and.arrow.up") {
                if let url = currentPageURL { UIPasteboard.general.string = url.absoluteString }
                showingBrowserMenu = false
            }
        case "desktop":
            Toggle("桌面版网站", isOn: $browserDesktopMode)
        case "strip":
            Toggle("桌面版时去除 m. 前缀", isOn: $browserStripMobilePrefix)
                .disabled(!browserDesktopMode)
        case "zoom":
            HStack {
                Text("网页缩放")
                Spacer()
                Button { browserZoomLevel = max(0.5, browserZoomLevel - 0.1); applyBrowserZoom() } label: { Image(systemName: "minus.circle") }
                Text("\(Int(browserZoomLevel * 100))%").monospacedDigit().frame(minWidth: 48)
                Button { browserZoomLevel = min(2.0, browserZoomLevel + 0.1); applyBrowserZoom() } label: { Image(systemName: "plus.circle") }
                Button("重置") { browserZoomLevel = 1; applyBrowserZoom() }.font(.caption)
            }
        case "refresh":
            menuAction("刷新网页", icon: "arrow.clockwise") { browserController.reload(); showingBrowserMenu = false }
        case "copy":
            menuAction("复制当前网址", icon: "doc.on.doc") {
                if let url = currentPageURL { UIPasteboard.general.string = url.absoluteString }
                showingBrowserMenu = false
            }
        case "settings":
            NavigationLink { settingsTab } label: { Label("设置", systemImage: "gearshape") }
        default:
            EmptyView()
        }
    }

    private func orderedMenuItems(_ raw: String, defaults: [String]) -> [String] {
        let saved = raw.split(separator: ",").map(String.init)
        return saved.filter { defaults.contains($0) } + defaults.filter { !saved.contains($0) }
    }

    private func moveMenuItems(_ source: IndexSet, to destination: Int, raw: String, defaults: [String], save: (String) -> Void) {
        var items = orderedMenuItems(raw, defaults: defaults)
        items.move(fromOffsets: source, toOffset: destination)
        save(items.joined(separator: ","))
    }

    private var tabOverviewSheet: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 14) {
                    ForEach(tabManager.tabs) { tab in
                        VStack(alignment: .leading, spacing: 9) {
                            ZStack(alignment: .topTrailing) {
                                if let preview = tabPreviews[tab.id] {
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
                            tabManager.activate(tab.id)
                            browserAddress = tab.url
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
                        tabManager.addTab()
                        browserAddress = ""
                        showingTabOverview = false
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
            guard let webView = tab.controller.webView else { continue }
            webView.takeSnapshot(with: nil) { image, _ in
                guard let image else { return }
                DispatchQueue.main.async { tabPreviews[tab.id] = image }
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

    private func menuAction(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button {
            AppDiagnostics.shared.log("UI", "点击菜单：\(title)")
            action()
        } label: {
            Label(title, systemImage: icon)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func applyBrowserZoom() {
        let script = "document.documentElement.style.zoom = '\(browserZoomLevel)'"
        browserController.webView?.evaluateJavaScript(script, completionHandler: nil)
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
                    VStack(spacing: 10) {
                        Image(systemName: "bookmark").font(.system(size: 40)).foregroundStyle(.tertiary)
                        Text("还没有书签").font(.headline)
                        Text("浏览网页时点击地址栏旁的书签图标即可收藏。").font(.subheadline).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(library.bookmarks) { bookmark in
                            Button {
                                openLibraryPage(bookmark.url)
                                showingBookmarks = false
                            } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(bookmark.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                                    Text(bookmark.url).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }.padding(.vertical, 4)
                            }.buttonStyle(.plain)
                            .swipeActions {
                                Button(role: .destructive) { library.removeBookmark(bookmark.id) } label: {
                                    Label("删除", systemImage: "trash")
                                }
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
            }
        }
        .presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
    }

    private func openLibraryPage(_ value: String) {
        guard let url = URL(string: value) else { return }
        browserAddress = url.absoluteString
        browserController.load(url)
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
        guard let data = browserHomeShortcutsData.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([BrowserShortcut].self, from: data),
              !decoded.isEmpty else { return BrowserShortcut.defaults }
        return decoded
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
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("添加下载").font(.title2.bold())
                        Text("粘贴 M3U8 地址解析清晰度，也可以从网页嗅探结果直接加入队列。")
                            .font(.subheadline).foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            TextField("https://example.com/video.m3u8", text: $directURL, axis: .vertical)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .keyboardType(.URL)
                                .lineLimit(1...3)
                                .padding(12)
                                .background(Color(uiColor: .secondarySystemBackground))
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                            Button {
                                if let value = UIPasteboard.general.string { directURL = value }
                            } label: {
                                Image(systemName: "doc.on.clipboard").font(.title3).frame(width: 42, height: 46)
                            }.buttonStyle(.bordered)
                        }
                        Button(action: parseDirectURL) {
                            if isInspecting { ProgressView().frame(maxWidth: .infinity) }
                            else { Label("解析 M3U8 地址", systemImage: "text.magnifyingglass").frame(maxWidth: .infinity) }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(directURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isInspecting)
                    }
                    .padding()
                    .background(.background, in: RoundedRectangle(cornerRadius: 18))
                    .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color(uiColor: .separator).opacity(0.25)))

                    VStack(alignment: .leading, spacing: 10) {
                        Text("直接下载文件").font(.title3.bold())
                        Text("输入任意 HTTP/HTTPS 文件直链，无需网页嗅探。支持视频、音频、APK、压缩包和文档。")
                            .font(.caption).foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            TextField("粘贴文件下载地址（MP4 / MP3 / PDF / ZIP / APK…）", text: $directFileURL, axis: .vertical)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .keyboardType(.URL)
                                .lineLimit(1...3)
                                .padding(12)
                                .background(Color(uiColor: .secondarySystemBackground))
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                            Button {
                                if let value = UIPasteboard.general.string { directFileURL = value }
                            } label: {
                                Image(systemName: "doc.on.clipboard").font(.title3).frame(width: 42, height: 46)
                            }.buttonStyle(.bordered)
                        }
                        Button(action: startDirectFileURLDownload) {
                            Label("加入文件下载队列", systemImage: "arrow.down.circle")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(directFileURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    .padding()
                    .background(.background, in: RoundedRectangle(cornerRadius: 18))
                    .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color(uiColor: .separator).opacity(0.25)))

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

                    Picker("任务分类", selection: $selectedQueueCategory) {
                        ForEach(DownloadFileCategory.allCases) { category in
                            Text(category.rawValue).tag(category)
                        }
                    }
                    .pickerStyle(.menu)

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
                        VStack(spacing: 0) {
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
                                if item.id != downloadQueue.items.last?.id {
                                    Divider()
                                }
                            }
                        }
                        .padding(.horizontal, 14)
                        .background(.background, in: RoundedRectangle(cornerRadius: 16))
                        Button("清理已完成 / 失败 / 已取消记录") {
                            downloadQueue.clearFinished()
                        }
                        .font(.caption)
                        .disabled(!downloadQueue.items.contains { [.completed, .failed, .cancelled].contains($0.state) })
                    }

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

                    Label("最多 3 个任务并行；HLS 暂停后保留已下载分片，继续时从缓存恢复。切到后台会申请有限执行时间，时间耗尽后自动暂停，回到应用可继续。", systemImage: "info.circle")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding()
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

    private var filesTab: some View {
        NavigationStack {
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
                    List {
                        Section {
                            Picker("文件分类", selection: $selectedFileCategory) {
                                ForEach(DownloadFileCategory.allCases) { category in
                                    Text(category.rawValue).tag(category)
                                }
                            }
                            .pickerStyle(.menu)
                        }
                        ForEach(localFiles.filter { selectedFileCategory.includes($0) }, id: \.absoluteString) { url in
                            HStack(spacing: 12) {
                                Button {
                                    if DownloadFileCategory.classify(url) == .video { openPlayer(url) }
                                } label: {
                                    HStack(spacing: 12) {
                                        if DownloadFileCategory.classify(url) == .video {
                                            LocalVideoThumbnail(url: url)
                                                .frame(width: 76, height: 58)
                                                .clipShape(RoundedRectangle(cornerRadius: 9))
                                        } else {
                                            Image(systemName: DownloadFileCategory.classify(url).symbol)
                                                .font(.title2)
                                                .foregroundStyle(.secondary)
                                                .frame(width: 76, height: 58)
                                                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 9))
                                        }
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(url.deletingPathExtension().lastPathComponent)
                                                .font(.subheadline.weight(.medium))
                                                .lineLimit(1)
                                            Text("\(fileSize(url)) · \(url.pathExtension.uppercased())")
                                                .font(.caption.weight(.medium))
                                                .foregroundStyle(.secondary)
                                            if alistUploader.currentFilePath == url.path {
                                                ProgressView(value: alistUploader.progress)
                                                Text(alistUploader.status).font(.caption2).foregroundStyle(.secondary)
                                            } else if uploadedFileURLs.contains(url.absoluteString) {
                                                Label("已上传到 AList", systemImage: "checkmark.circle.fill")
                                                    .font(.caption2).foregroundStyle(.green)
                                            }
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                Spacer(minLength: 4)
                                Button { uploadToAList(url) } label: {
                                    Image(systemName: alistUploader.currentFilePath == url.path ? "icloud.and.arrow.up.fill" : "icloud.and.arrow.up")
                                        .font(.title3)
                                        .frame(width: 34, height: 42)
                                }
                                .buttonStyle(.plain)
                                .disabled(alistUploader.isUploading)
                                if url.pathExtension.lowercased() == "ts" {
                                    Button { packageExistingTS(url) } label: {
                                        Image(systemName: packagingFiles.contains(url.path) ? "hourglass" : "arrow.triangle.2.circlepath")
                                            .font(.title3)
                                            .frame(width: 34, height: 42)
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(packagingFiles.contains(url.path))
                                    .accessibilityLabel("尝试封装为 MP4，保留原始 TS")
                                }
                                ShareLink(item: url) {
                                    Image(systemName: "square.and.arrow.up")
                                        .font(.title3)
                                        .frame(width: 34, height: 42)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.vertical, 5)
                            .contentShape(Rectangle())
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) { deleteFile(url) } label: {
                                    Label("删除", systemImage: "trash")
                                }
                                Button { beginRename(url) } label: {
                                    Label("重命名", systemImage: "pencil")
                                }.tint(.orange)
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .refreshable { refreshFiles() }
                }
            }
            .navigationTitle("已下载")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: refreshFiles) { Image(systemName: "arrow.clockwise") }
                }
            }
            .alert("重命名文件", isPresented: $showingRename) {
                TextField("文件名", text: $renameText)
                Button("保存") { renameSelectedFile() }
                Button("取消", role: .cancel) { renameTarget = nil }
            } message: {
                Text("文件扩展名会自动保留。")
            }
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

    private var settingsTab: some View {
        NavigationStack {
            List {
                Section("浏览器设置") {
                    Toggle("HLS 视频嗅探", isOn: $hlsSniffingEnabled)
                    Toggle("普通视频嗅探（MP4 等）", isOn: $videoSniffingEnabled)
                    Text(videoSniffingEnabled ? "已开启：识别 MP4、M4V、MOV、WebM 直链及 video/* 响应。" : "已关闭：不检测普通视频直链，不影响 HLS 嗅探。")
                        .font(.caption).foregroundStyle(.secondary)
                    Label("网页视频使用网站自己的播放器", systemImage: "play.rectangle")
                        .font(.subheadline)
                    Text("已启用 WKWebView 内联播放和 playsinline 兼容处理。嗅探只记录候选地址，不会拦截网页播放器或自动接管播放；需要下载时仍可从视频嗅探页单独操作。")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(hlsSniffingEnabled ? "已开启：浏览网页时自动检测 HLS 视频地址。" : "已关闭：不注入 HLS 嗅探脚本，普通网页仍可正常浏览。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Toggle("广告域名拦截", isOn: $adRedirectBlockingEnabled)
                    Text("开启后拦截内置、自定义及订阅域名的网页请求和顶层跳转。默认关闭。")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("弹窗 / 新窗口拦截", isOn: $popupBlockingEnabled)
                    Text("阻止网页通过 window.open 或新窗口链接打开页面。默认关闭。")
                        .font(.caption).foregroundStyle(.secondary)
                }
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
                    Text("点击浏览器底部的主页按钮时打开此页面。起始页仅提供搜索和常用网站快捷入口。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("地址栏与搜索") {
                    Picker("默认搜索引擎", selection: $defaultSearchEngine) {
                        Text("必应").tag("bing")
                        Text("百度").tag("baidu")
                        Text("Google").tag("google")
                        Text("DuckDuckGo").tag("duckduckgo")
                    }
                }
                Section("ABP 自定义规则") {
                    Text("支持常用 Adblock Plus 规则：||example.com^ 拦截域名请求；@@||example.com^ 例外规则暂不转换；example.com##.ad 隐藏网页元素。复杂正则和高级选项会按兼容能力处理。")
                        .font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $customAdDomains)
                        .font(.system(.footnote, design: .monospaced))
                        .frame(minHeight: 130)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    HStack {
                        Text("每行一条规则")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("清空自定义规则", role: .destructive) { customAdDomains = "" }
                            .font(.caption)
                    }
                }
                Section("广告规则订阅") {
                    Picker("自动更新", selection: $adRulesAutoUpdate) {
                        Text("从不").tag("never")
                        Text("每天").tag("daily")
                        Text("每周").tag("weekly")
                    }
                    Text("订阅 EasyList、EasyList China、CJX's Annoyance、EasyPrivacy、EasyList Warning Removal 和老毛子规则。域名请求规则分批编译，网页元素隐藏规则单独注入；并非所有 ABP 高级语法都能由 WebKit 完整支持。")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(subscribedAdDomains.isEmpty && subscribedAdCosmeticRules.isEmpty ? "未下载订阅规则" : "\(subscribedAdDomains.components(separatedBy: .newlines).filter { !$0.isEmpty }.count) 个域名 · \(subscribedAdCosmeticRules.components(separatedBy: .newlines).filter { !$0.isEmpty }.count) 条元素规则")
                                .font(.subheadline.weight(.medium))
                            Text(adRulesStatus + " · 未转换规则：\(adRulesSkippedCount)").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            refreshAdRules()
                        } label: {
                            if isRefreshingAdRules { ProgressView() }
                            else { Label("更新全部", systemImage: "arrow.clockwise") }
                        }.disabled(isRefreshingAdRules)
                    }
                    if !subscribedAdDomains.isEmpty || !subscribedAdCosmeticRules.isEmpty {
                        Button("清除订阅规则", role: .destructive) {
                            subscribedAdDomains = ""
                            subscribedAdCosmeticRules = ""
                            adRulesStatus = "已清除订阅规则"
                        }
                    }
                }
                Section("AList 上传") {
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
                    Text("关闭时直接上传到记住的目录；开启后每次上传前可浏览并选择 AList 文件夹，选择结果会自动记住。")
                        .font(.caption).foregroundStyle(.secondary)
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
                    Text("上传使用 AList 原生 PUT /api/fs/put 接口。账号密码仅保存在本机钥匙串；上传时重新登录获取临时 Token。目标目录需事先存在并具有写入权限。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("下载通知") {
                    Button {
                        downloadQueue.requestNotificationPermission()
                    } label: {
                        Label("允许下载完成通知", systemImage: "bell.badge")
                    }
                    Text("授权后，下载完成时会发送本地通知。")
                        .font(.caption).foregroundStyle(.secondary)
                }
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
                    Text("日志挪到二级页面，设置页不再读取全文；需要复制或导出时点进去。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section("下载设置") {
                    LabeledContent("分片并发", value: "6 路")
                    LabeledContent("失败重试", value: "最多 3 次")
                    LabeledContent("输出位置", value: "App 文稿目录")
                }
                Section("支持情况") {
                    Label("HLS VOD 播放列表", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.primary)
                    Label("AES-128 加密", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.primary)
                    Label("TS 兼容播放（VLC）", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.primary)
                    Label("TS 无损封装 MP4（尽力尝试）", systemImage: "checkmark.circle")
                        .foregroundStyle(.primary)
                    Label("直播 / DRM / SAMPLE-AES", systemImage: "xmark.circle")
                        .foregroundStyle(.secondary)
                }
                Section("关于") {
                    LabeledContent("应用", value: "HLS 下载器")
                    NavigationLink {
                        AppUpdateView()
                    } label: {
                        Label("检查更新", systemImage: "arrow.down.circle")
                    }
                }
            }
            .navigationTitle("设置")
        }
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

    private func addCandidate(_ url: URL, cookies: [HTTPCookie], isDirectVideoResponse: Bool = false) {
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
        if raw.hasPrefix("https://") { return String(raw.dropFirst(8)) }
        if raw.hasPrefix("http://") { return String(raw.dropFirst(7)) }
        return raw
    }

    /// 关掉最后一个标签页时不能留在原来那个页面：重建的空标签会复用已有 WebView 的当前状态，
    /// 看起来像“刷新”。这里显式把地址栏清空并让新标签直接显示起始页。
    private func closeTab(_ id: UUID) {
        let closingLastTab = tabManager.tabs.count <= 1
        tabManager.close(id)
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

    private func confirmAListDirectorySelection() {
        alistTargetDirectory = alistDirectoryPath.isEmpty ? "/" : alistDirectoryPath
        showingAListDirectoryPicker = false
        let shouldReturnToFiles = returnToFilesAfterAListPicker
        returnToFilesAfterAListPicker = false
        guard let fileURL = pendingAListUploadURL else { return }
        pendingAListUploadURL = nil
        performAListUpload(fileURL, targetDirectory: alistTargetDirectory)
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
            errorMessage = "请先到设置 → AList 上传，填写服务器地址、账号和密码并测试连接。"
            return
        }

        if alistChooseDirectoryOnUpload {
            returnToFilesAfterAListPicker = true
            pendingAListUploadURL = fileURL
            alistDirectoryPath = alistTargetDirectory.isEmpty ? "/" : alistTargetDirectory
            alistDirectories = []
            showingAListDirectoryPicker = true
        } else {
            performAListUpload(fileURL, targetDirectory: alistTargetDirectory)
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
            if browserDesktopMode && browserStripMobilePrefix,
               let host = url.host, host.lowercased().hasPrefix("m."),
               var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                components.host = String(host.dropFirst(2))
                if let stripped = components.url { targetURL = stripped }
            }
            browserAddress = targetURL.absoluteString
            browserController.load(targetURL)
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
        guard Date().timeIntervalSince1970 - adRulesLastUpdatedAt >= interval else { return }
        refreshAdRules()
    }

    private func refreshAdRules() {
        isRefreshingAdRules = true
        adRulesStatus = "正在更新 6 个规则订阅…"
        Task {
            let feeds: [(String, String)] = [
                ("EasyList", "https://easylist.to/easylist/easylist.txt"),
                ("EasyList China", "https://easylist-downloads.adblockplus.org/easylistchina.txt"),
                ("CJX's Annoyance", "https://raw.githubusercontent.com/cjx82630/cjxlist/master/cjx-annoyance.txt"),
                ("EasyList Privacy", "https://easylist-downloads.adblockplus.org/easyprivacy.txt"),
                ("EasyList Warning Removal", "https://easylist-msie.adblockplus.org/antiadblockfilters.txt"),
                ("老毛子", "https://easylist-downloads.adblockplus.org/ruadlist+easylist.txt")
            ]
            var domains = Set<String>()
            var cosmetic = Set<String>()
            var succeeded = 0
            var failures: [String] = []
            var skipped = 0
            for (name, address) in feeds {
                do {
                    guard let url = URL(string: address) else { throw URLError(.badURL) }
                    var request = URLRequest(url: url)
                    request.timeoutInterval = 45
                    request.setValue("text/plain", forHTTPHeaderField: "Accept")
                    let (data, response) = try await URLSession.shared.data(for: request)
                    guard let http = response as? HTTPURLResponse,
                          (200..<300).contains(http.statusCode),
                          let text = String(data: data, encoding: .utf8) else {
                        throw URLError(.badServerResponse)
                    }
                    succeeded += 1
                    for rawLine in text.components(separatedBy: .newlines) {
                        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                        if line.isEmpty || line.hasPrefix("!") || line.hasPrefix("[") { continue }
                        if line.hasPrefix("@@") { skipped += 1; continue }
                        if line.contains("##"), !line.contains("#@#"), !line.hasPrefix("##") {
                            cosmetic.insert(line)
                            continue
                        }
                        let normalized = line.lowercased()
                        if normalized.hasPrefix("||") {
                            let body = String(normalized.dropFirst(2))
                            let host = String(body.prefix { $0 != "^" && $0 != "/" && $0 != "$" && $0 != "*" && $0 != "|" })
                            if Self.isValidAdDomain(host) { domains.insert(host) } else { skipped += 1 }
                        } else {
                            let fields = normalized.split(whereSeparator: { $0.isWhitespace })
                            if fields.count >= 2 && (fields[0] == "0.0.0.0" || fields[0] == "127.0.0.1") {
                                var accepted = 0
                                for field in fields.dropFirst() {
                                    let host = String(field)
                                    if Self.isValidAdDomain(host) { domains.insert(host); accepted += 1 }
                                }
                                if accepted == 0 { skipped += 1 }
                            } else {
                                skipped += 1
                            }
                        }
                    }
                } catch {
                    failures.append(name)
                }
            }
            await MainActor.run {
                guard succeeded > 0, !domains.isEmpty || !cosmetic.isEmpty else {
                    adRulesStatus = "更新失败：所有订阅均不可用"
                    isRefreshingAdRules = false
                    return
                }
                if !failures.isEmpty {
                    domains.formUnion(subscribedAdDomains.components(separatedBy: .newlines).filter { !$0.isEmpty })
                    cosmetic.formUnion(subscribedAdCosmeticRules.components(separatedBy: .newlines).filter { !$0.isEmpty })
                }
                subscribedAdDomains = domains.sorted().joined(separator: "\n")
                subscribedAdCosmeticRules = cosmetic.sorted().joined(separator: "\n")
                adRulesSkippedCount = skipped
                adRulesLastUpdatedAt = Date().timeIntervalSince1970
                browserController.reload()
                let failedText = failures.isEmpty ? "" : "；失败：\(failures.joined(separator: "、"))（已保留旧规则）"
                adRulesStatus = "更新完成：\(succeeded)/6 个订阅 · \(domains.count) 域名 · \(cosmetic.count) 元素规则\(failedText)"
                isRefreshingAdRules = false
            }
        }
    }

    private static func isValidAdDomain(_ domain: String) -> Bool {
        guard domain.utf8.count <= 253, domain.contains(".") else { return false }
        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        return labels.count >= 2 && labels.allSatisfy { label in
            label.utf8.count <= 63 &&
            label.range(of: #"^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$"#, options: .regularExpression) != nil
        }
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

    private func refreshFiles() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: documents,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        localFiles = urls.filter { !$0.hasDirectoryPath && $0.pathExtension.lowercased() != "log" }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedDescending }
        let existing = Set(localFiles.map(\.absoluteString))
        library.reconcileDownloadHistory(existingFileURLs: existing)
        let uploaded = uploadedFileURLs.intersection(existing)
        if uploaded != uploadedFileURLs {
            uploadedFileURLsJSON = uploaded.sorted().joined(separator: "\n")
        }
    }

    private func packageExistingTS(_ url: URL) {
        // 连点两次会各起一轮封装，产出一堆 -UUID.mp4；同一文件只允许跑一轮。
        guard !packagingFiles.contains(url.path) else { return }
        packagingFiles.insert(url.path)
        Task {
            let packager = HLSDownloadManager()
            do {
                _ = try await packager.packageExistingTransportStream(url)
                if deleteSourceAfterManualConvert {
                    try? FileManager.default.removeItem(at: url)
                }
                refreshFiles()
            } catch {
                errorMessage = "TS 封装失败：\(error.localizedDescription)"
            }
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

    private func fileSize(_ url: URL) -> String {
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(bytes))
    }

    private func deleteFiles(at offsets: IndexSet) {
        for index in offsets where localFiles.indices.contains(index) {
            let url = localFiles[index]
            try? FileManager.default.removeItem(at: url)
            if let entry = library.history.first(where: { $0.fileURL == url.absoluteString }) {
                library.removeHistory(entry.id)
            }
        }
        refreshFiles()
    }
}

/// 诊断日志二级页：只有点进来才读取日志正文，避免设置页每次开都加载几万字。
struct AppDiagnosticsLogView: View {
    @ObservedObject private var diagnostics = AppDiagnostics.shared
    @State private var showFullLog = false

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
                    UIPasteboard.general.string = diagnostics.copyRecent(maxLines: 200)
                } label: {
                    Label("复制最近 200 行", systemImage: "doc.on.doc")
                }
                ShareLink(item: diagnostics.exportURL()) {
                    Label("导出日志文件", systemImage: "square.and.arrow.up")
                }
                Button {
                    diagnostics.refresh()
                } label: {
                    Label("刷新日志", systemImage: "arrow.clockwise")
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
}
