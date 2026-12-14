import SwiftUI
import AVKit
import UIKit
import CoreMedia
import AVFoundation
import MediaPlayer

/// 手势操作时屏幕中央的实时提示：滑动距离、目标时间、当前亮度/音量。
private struct PlayerGestureHUD: Equatable {
    let symbol: String
    let title: String
    let detail: String?
    let progress: Double?
}

private struct AVPlayerSurface: UIViewRepresentable {
    let player: AVPlayer?

    func makeUIView(context: Context) -> AVPlayerLayerContainer {
        let view = AVPlayerLayerContainer()
        view.playerLayer.videoGravity = .resizeAspect
        view.playerLayer.player = player
        PlayerPictureInPicture.shared.attach(layer: view.playerLayer)
        return view
    }

    func updateUIView(_ uiView: AVPlayerLayerContainer, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
    }
}

private final class AVPlayerLayerContainer: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

struct HLSPlayerScreen: View {
    let url: URL
    var headers: [String: String] = [:]
    var title: String? = nil
    var subtitle: String? = nil
    var preloadedAsset: AVURLAsset? = nil
    var tvboxPlayback: TVBoxPlayback? = nil
    var downloadQueue: DownloadQueueManager? = nil
    var resumePosition: Double = 0
    var onPlaybackProgress: ((TVBoxPlayback, Double, Double) -> Void)? = nil
    var onDownload: (() -> Void)? = nil
    let onClose: () -> Void

    @State private var activePlayback: TVBoxPlayback?
    @StateObject private var pip = PlayerPictureInPicture.shared
    private enum PlayerPanel { case more, orientation }

    @State private var showingEpisodePicker = false
    @State private var showingMorePanel = false
    @State private var showingOrientationPanel = false
    @State private var showRateOptions = false
    @State private var downloadFeedback: String?
    @AppStorage("hlsStripMarkedAds") private var stripMarkedAds = true
    @AppStorage("playerAutoNextEpisode") private var autoNext = true
    @AppStorage("hlsDownloadStripMarkedAds") private var stripAdsOnDownload = true
    @AppStorage("hlsDeleteSourceAfterDownload") private var deleteSourceAfterDownload = true

    init(
        url: URL,
        headers: [String: String] = [:],
        title: String? = nil,
        subtitle: String? = nil,
        preloadedAsset: AVURLAsset? = nil,
        tvboxPlayback: TVBoxPlayback? = nil,
        downloadQueue: DownloadQueueManager? = nil,
        resumePosition: Double = 0,
        onPlaybackProgress: ((TVBoxPlayback, Double, Double) -> Void)? = nil,
        onDownload: (() -> Void)? = nil,
        onClose: @escaping () -> Void
    ) {
        self.url = url
        self.headers = headers
        self.title = title
        self.subtitle = subtitle
        self.preloadedAsset = preloadedAsset
        self.tvboxPlayback = tvboxPlayback
        self.downloadQueue = downloadQueue
        self.resumePosition = resumePosition
        self.onPlaybackProgress = onPlaybackProgress
        self.onDownload = onDownload
        self.onClose = onClose
        _activePlayback = State(initialValue: tvboxPlayback)
        _resumePositionState = State(initialValue: resumePosition)
    }

    private var currentURL: URL {
        if let activePlayback,
           filteredPlaylistSourceURL == activePlayback.url,
           let filteredPlaylistURL {
            return filteredPlaylistURL
        }
        return activePlayback?.url ?? url
    }
    private var currentTitle: String { activePlayback?.videoTitle ?? title ?? displayName }
    private var currentSubtitle: String {
        if let activePlayback { return "\(activePlayback.sourceName) · \(activePlayback.episodeName)" }
        return subtitle ?? (usesVLC ? "VLC 播放" : "正在播放")
    }
    private var canDownloadCurrent: Bool {
        if activePlayback != nil { return Self.isDownloadable(currentURL) }
        return onDownload != nil
    }

    @State private var fillScreen = false
    @State private var orientationMode: PlayerOrientationMode = .automatic
    @State private var playerErrorMessage: String?
    @State private var itemObservation: NSKeyValueObservation?
    @State private var timeControlObservation: NSKeyValueObservation?
    @State private var playerItemStatus: AVPlayerItem.Status = .unknown
    @State private var isBuffering = true
    /// 浮层单独控制：短暂 0.3 秒的重新缓冲不值得铺一层黑底+转圈，
    /// 拖动时那样闪一下就让人以为「缓存没用」。
    @State private var showBufferingOverlay = true
    @State private var bufferingOverlayTask: Task<Void, Never>?
    @State private var vlcStatusMessage: String? = "正在连接视频源…"
    @State private var filteredPlaylistURL: URL?
    @State private var filteredPlaylistSourceURL: URL?
    /// 缓存代理后的播放列表：分片地址已经换成本地服务，拖动回看直接从磁盘出。
    @State private var cachedPlaylistURL: URL?
    @State private var cachedPlaylistSourceURL: URL?
    @State private var isPreparingStreamCache = false
    /// 这个源代理失败过就不要再试，否则每次重进播放器都要白等一轮。
    @State private var cacheFailedSourceURL: URL?
    @State private var adFilterFailedSourceURL: URL?
    @State private var adFilterTask: Task<Void, Never>?
    @State private var playbackEndObserver: NSObjectProtocol?
    @State private var isPreparingFilteredPlaylist = false
    @State private var filteredPlaybackWatchdog: Task<Void, Never>?
    @State private var vlcIsPlaying = true
    @State private var vlcSeekRequest: Double?
    @State private var player: AVPlayer?
    @State private var periodicTimeObserver: Any?
    @State private var resumeAppliedURL = ""
    @State private var resumePositionState = 0.0
    @State private var lastKnownPlaybackPosition = 0.0
    /// 进度条上的浅色缓冲段，来自 AVPlayerItem.loadedTimeRanges（配合分片缓存，拖过的位置会连成片）。
    @State private var bufferedRanges: [ClosedRange<Double>] = []
    @State private var lastKnownPlaybackDuration = 0.0
    @State private var lastPersistedPlaybackPosition = 0.0
    @State private var playbackRate = 1.0
    /// 长按加速：按住固定 2x，松手回到用户设定的倍速。
    /// 只是瞬时速率，不写进 playbackRate，退出播放器也不会把设定改掉。
    @State private var isRateBoosting = false
    /// 加速时顶部的小胶囊文案。单独一个状态，就是为了不走屏幕中央那个大 HUD，
    /// 那个会挡住画面正中的字幕和内容。
    @State private var rateBoostText: String?
    @State private var dragOffset: CGFloat = 0
    @State private var controlsVisible = true
    @State private var isLocked = false
    @State private var pendingTapTask: Task<Void, Never>?
    @State private var lastDoubleTapDate = Date.distantPast
    @State private var hideControlsTask: Task<Void, Never>?
    @State private var seekFeedback: String?
    /// 手势方向：一次拖动只做一件事，避免中途在亮度/音量/进度之间跳。
    private enum DragAxis { case none, seek, brightness, volume }
    @State private var dragAxis: DragAxis = .none
    @State private var seekStartPosition: Double = 0
    @State private var seekPreviewTarget: Double = 0
    @State private var brightnessStart: CGFloat = 1
    @State private var volumeStart: Float = 0
    @State private var gestureHUD: PlayerGestureHUD?
    @State private var hudClearTask: Task<Void, Never>?
    private static var volumeSlider: UISlider?
    @State private var avIsPlaying = true
    @State private var playbackInfoText: String?

    private var usesVLC: Bool {
        ["ts", "mkv", "avi", "webm"].contains(currentURL.pathExtension.lowercased())
    }

    private var displayName: String {
        if let title, !title.isEmpty { return title }
        let name = currentURL.deletingPathExtension().lastPathComponent
        return name.isEmpty ? "正在播放" : name
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            Group {
                if usesVLC {
                    VLCPlayerView(url: currentURL, headers: headers, isPlaying: $vlcIsPlaying, seekRequest: $vlcSeekRequest, onStatusChange: { status in
                        vlcStatusMessage = status
                        if let status, status.hasPrefix("播放失败") { playerErrorMessage = status }
                    }, onProgressChange: { position, duration in
                        lastKnownPlaybackPosition = position
                        lastKnownPlaybackDuration = duration
                        if position - lastPersistedPlaybackPosition >= 10, let activePlayback {
                            lastPersistedPlaybackPosition = position
                            onPlaybackProgress?(activePlayback, position, duration)
                        }
                    }, onEnded: {
                        Task { @MainActor in handlePlaybackEnded() }
                    })
                    .id(currentURL.absoluteString)
                } else {
                    AVPlayerSurface(player: player)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .scaleEffect(fillScreen ? 1.12 : 1)
            .clipped()
            .ignoresSafeArea()
            // 单击：延时 230ms 再切控制层，给双击让路；双击左/右半屏退 / 进 10 秒。
            .simultaneousGesture(
                SpatialTapGesture(count: 1)
                    .onEnded { _ in
                        guard !isLocked else { return }
                        pendingTapTask?.cancel()
                        pendingTapTask = Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 230_000_000)
                            guard !Task.isCancelled,
                                  Date().timeIntervalSince(lastDoubleTapDate) > 0.4 else { return }
                            toggleControls()
                        }
                    }
            )
            .simultaneousGesture(
                SpatialTapGesture(count: 2)
                    .onEnded { _ in
                        guard !isLocked else { return }
                        pendingTapTask?.cancel()
                        pendingTapTask = nil
                        lastDoubleTapDate = Date()
                        withAnimation(.easeInOut(duration: 0.18)) { controlsVisible = true }
                        // 双击就是暂停/继续，不分区域：原来左右半屏各自快退/快进 10 秒，
                        // 想暂停只能去点控制栏，手势和主诉求反了。
                        let willPause = usesVLC ? vlcIsPlaying : avIsPlaying
                        togglePlayback()
                        // 暂停后别让控制栏自己淡出，用户多半还要按播放或拖进度。
                        if willPause { hideControlsTask?.cancel() }
                    }
            )
            .simultaneousGesture(
                DragGesture(minimumDistance: 12)
                    .onChanged { value in handlePlayerDrag(value) }
                    .onEnded { value in finishPlayerDrag(value) }
            )
            // 长按加速：按住 0.3 秒固定 2x，松手恢复。
            // 必须接一段 DragGesture：单独的 LongPressGesture 手指移动超过 10pt 就判定结束，
            // 手一抖就掉回 1x。sequenced 之后由后面那段接管，按多久都保持 2x。
            .simultaneousGesture(
                LongPressGesture(minimumDuration: 0.3)
                    .sequenced(before: DragGesture(minimumDistance: 0))
                    .onChanged { value in
                        guard case .second(true, _) = value else { return }
                        beginRateBoostIfNeeded()
                    }
                    .onEnded { _ in endRateBoost() }
            )

            if isPreparingFilteredPlaylist {
                VStack(spacing: 12) {
                    ProgressView().tint(.white).scaleEffect(1.2)
                    Text("正在检查播放列表广告片段…")
                        .font(.footnote).foregroundStyle(.white.opacity(0.85))
                }
                .padding(18)
                .background(.black.opacity(0.48), in: RoundedRectangle(cornerRadius: 14))
            } else if isPreparingStreamCache {
                VStack(spacing: 12) {
                    ProgressView().tint(.white).scaleEffect(1.2)
                    Text("正在准备播放缓存…")
                        .font(.footnote).foregroundStyle(.white.opacity(0.85))
                }
                .padding(18)
                .background(.black.opacity(0.48), in: RoundedRectangle(cornerRadius: 14))
            } else if usesVLC, let vlcStatusMessage, playerErrorMessage == nil {
                VStack(spacing: 12) {
                    ProgressView().tint(.white).scaleEffect(1.2)
                    Text(vlcStatusMessage).font(.footnote).foregroundStyle(.white.opacity(0.85))
                }
                .padding(18)
                .background(.black.opacity(0.48), in: RoundedRectangle(cornerRadius: 14))
            } else if !usesVLC, playerErrorMessage == nil && (playerItemStatus != .readyToPlay || showBufferingOverlay) {
                VStack(spacing: 12) {
                    ProgressView().tint(.white).scaleEffect(1.2)
                    Text(playerItemStatus == .readyToPlay ? "正在缓冲视频…" : "正在加载视频源…")
                        .font(.footnote).foregroundStyle(.white.opacity(0.85))
                }
                .padding(18)
                .background(.black.opacity(0.48), in: RoundedRectangle(cornerRadius: 14))
            }

            if let hud = gestureHUD {
                gestureHUDView(hud)
            }

            // 长按加速的提示：贴顶居中的小胶囊，只报当前倍速，不遮画面中央。
            if let rateBoostText {
                VStack {
                    HStack(spacing: 6) {
                        Image(systemName: "speedometer")
                            .font(.system(size: 12, weight: .semibold))
                        Text(rateBoostText)
                            .font(.system(size: 14, weight: .semibold).monospacedDigit())
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.55), in: Capsule())
                    .overlay(Capsule().stroke(.white.opacity(0.16), lineWidth: 0.5))
                    Spacer()
                }
                .padding(.top, 72)
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            if let playerErrorMessage {
                VStack {
                    Spacer()
                    Text(playerErrorMessage)
                        .font(.footnote)
                        .foregroundStyle(.white)
                        .padding(12)
                        .background(.red.opacity(0.75), in: RoundedRectangle(cornerRadius: 12))
                    Spacer()
                }
                .padding(.horizontal, 24)
            }

            if controlsVisible && !isLocked {
                VStack(spacing: 0) {
                    header
                    Spacer(minLength: 12)
                    PlayerControlBar(
                        isPlaying: usesVLC ? vlcIsPlaying : avIsPlaying,
                        position: lastKnownPlaybackPosition,
                        duration: lastKnownPlaybackDuration,
                        infoLine: usesVLC ? nil : playbackInfoText,
                        canPrev: canPlayPrev,
                        canNext: canPlayNext,
                        hasEpisodes: activePlayback != nil,
                        bufferedRanges: usesVLC ? [] : bufferedRanges,
                        onTogglePlay: togglePlayback,
                        onPrev: { playRelativeEpisode(-1) },
                        onNext: { playRelativeEpisode(1) },
                        onSeek: { target in
                            seek(to: target)
                            scheduleControlsHide()
                        },
                        onLock: {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                isLocked = true
                                controlsVisible = false
                            }
                            hideControlsTask?.cancel()
                        },
                        onShowEpisodes: {
                            withAnimation(.easeInOut(duration: 0.22)) { showingEpisodePicker = true }
                        }
                    )
                }
                .padding(.top, 4)
                .padding(.bottom, 4)
                .transition(.opacity)
            }

            if isLocked {
                VStack {
                    Spacer()
                    HStack {
                        Button {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                isLocked = false
                                controlsVisible = true
                            }
                            scheduleControlsHide()
                        } label: {
                            Image(systemName: "lock.fill")
                                .font(.system(size: 19, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("解锁播放控制")
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 24)
                }
                .transition(.opacity)
            }

            if showingEpisodePicker && activePlayback != nil {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    episodePanel
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(
                    Color.black.opacity(0.30)
                        .ignoresSafeArea()
                        .onTapGesture {
                            withAnimation(.easeInOut(duration: 0.2)) { showingEpisodePicker = false }
                            scheduleControlsHide()
                        }
                )
                .transition(.opacity)
            }

            if showingMorePanel {
                panelOverlay { morePanelContent }
            }
            if showingOrientationPanel {
                panelOverlay { orientationPanelContent }
            }
        }
        .overlay(alignment: .bottom) {
            if let seekFeedback {
                Text(seekFeedback)
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 11)
                    .background(.black.opacity(0.76), in: Capsule())
                    .padding(.bottom, feedbackBottomInset)
            } else if let downloadFeedback {
                Text(downloadFeedback)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(.black.opacity(0.72), in: Capsule())
                    .padding(.bottom, feedbackBottomInset)
            }
        }
        .offset(y: dragOffset)
        .statusBarHidden(false)
        .contentShape(Rectangle())
        .simultaneousGesture(
            DragGesture(minimumDistance: 18)
                .onChanged { value in
                    guard !isLocked,
                          value.startLocation.y < 110,
                          value.translation.height > 0,
                          abs(value.translation.height) > abs(value.translation.width) * 1.2 else { return }
                    dragOffset = min(value.translation.height, 260)
                }
                .onEnded { value in
                    guard !isLocked else {
                        withAnimation(.interactiveSpring(response: 0.32, dampingFraction: 0.82)) { dragOffset = 0 }
                        return
                    }
                    let isDownward = value.startLocation.y < 110 && value.translation.height > 0 &&
                        abs(value.translation.height) > abs(value.translation.width) * 1.2
                    if isDownward && (value.translation.height > 105 || value.predictedEndTranslation.height > 165) {
                        closePlayer()
                    } else {
                        withAnimation(.interactiveSpring(response: 0.32, dampingFraction: 0.82)) {
                            dragOffset = 0
                        }
                    }
                }
        )
        .onAppear {
            if !usesVLC { configureCurrentPlayback() }
            scheduleControlsHide()
        }
        .onChange(of: stripMarkedAds) { _ in
            adFilterFailedSourceURL = nil
            // 开关变了，之前代理出来的列表可能带着（或去掉了）广告，必须重新代理。
            cachedPlaylistURL = nil
            cachedPlaylistSourceURL = nil
            cacheFailedSourceURL = nil
            if activePlayback != nil { configureCurrentPlayback() }
        }
        .onChange(of: currentURL) { _ in
            // 换集/换源时如果手指还按着，加速状态必须收掉，否则新视频会以 2x 起播。
            endRateBoost()
            cachedPlaylistURL = nil
            cachedPlaylistSourceURL = nil
            cacheFailedSourceURL = nil
            isPreparingStreamCache = false
            playerErrorMessage = nil
            vlcStatusMessage = "正在连接视频源…"
            vlcIsPlaying = true
            vlcSeekRequest = nil
            downloadFeedback = nil
            playbackInfoText = nil
            if usesVLC {
                lastKnownPlaybackPosition = 0
                lastKnownPlaybackDuration = 0
                lastPersistedPlaybackPosition = 0
                if let periodicTimeObserver, let player { player.removeTimeObserver(periodicTimeObserver) }
                periodicTimeObserver = nil
                player?.pause()
                player?.replaceCurrentItem(with: nil)
                player = nil
                itemObservation = nil
                timeControlObservation = nil
            } else {
                configureCurrentPlayback()
            }
        }
        .onDisappear {
            endRateBoost()
            PlayerPictureInPicture.shared.detach()
            requestOrientation(.automatic)
            itemObservation = nil
            timeControlObservation = nil
            hideControlsTask?.cancel()
            adFilterTask?.cancel()
            isPreparingFilteredPlaylist = false
            isPreparingStreamCache = false
            if let playbackEndObserver { NotificationCenter.default.removeObserver(playbackEndObserver) }
            playbackEndObserver = nil
            filteredPlaybackWatchdog?.cancel()
            filteredPlaybackWatchdog = nil
            savePlaybackProgress()
            if let periodicTimeObserver, let player { player.removeTimeObserver(periodicTimeObserver) }
            periodicTimeObserver = nil
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            player = nil
            if let filteredPlaylistURL {
                try? FileManager.default.removeItem(at: filteredPlaylistURL)
                self.filteredPlaylistURL = nil
                filteredPlaylistSourceURL = nil
            }
        }
    }

    private var header: some View {
        ZStack {
            Text(currentTitle)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .padding(.horizontal, 110)

            HStack(spacing: 0) {
                Button(action: closePlayer) {
                    Image(systemName: "xmark")
                        .font(.system(size: 21, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭播放器")

                if pip.isSupported {
                    Button(action: { pip.toggle() }) {
                        Image(systemName: pip.isActive ? "pip.exit" : "pip.enter")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(pip.isActive ? "退出画中画" : "画中画")
                }

                Spacer(minLength: 8)

                orientationMenu
                moreMenu
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 2)
        .shadow(color: .black.opacity(0.45), radius: 7, x: 0, y: 1)
    }

    /// 屏幕方向：横屏看片时随时能切回竖屏，不用再翻「更多」菜单。
    private var orientationMenu: some View {
        Button {
            togglePanel(showingOrientationPanel ? nil : .orientation)
        } label: {
            Image(systemName: orientationSymbol)
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("屏幕方向")
    }

    private var orientationSymbol: String {
        switch orientationMode {
        case .portrait: return "iphone"
        case .landscape: return "iphone.landscape"
        case .automatic: return "arrow.triangle.2.circlepath"
        }
    }

    private var moreMenu: some View {
        Button {
            togglePanel(showingMorePanel ? nil : .more)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 21, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("更多")
    }

    // MARK: - 长按加速

    /// 长按起手。只有 AVPlayer 在播时才生效：VLC 播放器没有倍速接口，
    /// 与其给个按下去没反应的假手势，不如干脆不接。
    private func beginRateBoostIfNeeded() {
        guard !isLocked, !isRateBoosting, !usesVLC else { return }
        // 已经在调进度/亮度/音量了就别再抢一次手势。
        guard dragAxis == .none else { return }
        guard let player, player.timeControlStatus == .playing else { return }
        isRateBoosting = true
        pendingTapTask?.cancel()
        pendingTapTask = nil
        hideControlsTask?.cancel()
        hudClearTask?.cancel()
        player.rate = 2.0
        rateBoostText = "2.0x"
    }

    private func endRateBoost() {
        guard isRateBoosting else { return }
        isRateBoosting = false
        // 恢复到用户设定倍速；暂停时改 defaultRate，别把暂停的画面拉起来播。
        if let player {
            if player.timeControlStatus == .playing {
                player.rate = Float(playbackRate)
            } else {
                player.defaultRate = Float(playbackRate)
            }
        }
        // 松手常被系统同时判成一次单击，0.4 秒内不让它去切控制层。
        lastDoubleTapDate = Date()
        withAnimation(.easeOut(duration: 0.18)) { rateBoostText = nil }
        scheduleHUDClear()
    }

    /// 一次拖动只认一个方向：横滑调进度，左半屏竖滑调亮度、右半屏竖滑调音量。
    private func handlePlayerDrag(_ value: DragGesture.Value) {
        guard !isLocked, !isRateBoosting else { return }
        pendingTapTask?.cancel()
        let dx = value.translation.width
        let dy = value.translation.height

        if dragAxis == .none {
            // 顶部 110pt 以内是「下拉关闭播放器」的区域，那一下不抢去调亮度/音量。
            guard value.startLocation.y >= 110 else { return }
            guard max(abs(dx), abs(dy)) > 14 else { return }
            if abs(dx) > abs(dy) * 1.2 {
                dragAxis = .seek
                seekStartPosition = currentPosition
                seekPreviewTarget = currentPosition
            } else if abs(dy) > abs(dx) * 1.2 {
                if value.startLocation.x < windowWidth / 2 {
                    dragAxis = .brightness
                    brightnessStart = UIScreen.main.brightness
                } else {
                    dragAxis = .volume
                    volumeStart = currentSystemVolume()
                }
            }
            hideControlsTask?.cancel()
            hudClearTask?.cancel()
        }

        switch dragAxis {
        case .seek:
            let span = max(windowWidth, 1)
            // 一整屏宽 ≈ 总时长的一半：几分钟的短剧不会被一滑跳掉半集，
            // 一两小时的长片也不用反复滑十几次。区间卡在 3 分钟到 60 分钟。
            let total = max(lastKnownPlaybackDuration, 0)
            let fullSpan: Double = total > 0 ? min(max(total * 0.5, 180), 3600) : 180
            let offset = Double(dx / span) * fullSpan
            var target = seekStartPosition + offset
            target = max(target, 0)
            if total > 0 { target = min(target, total) }
            seekPreviewTarget = target
            let moved = abs(target - seekStartPosition)
            let signed = target >= seekStartPosition ? "+" : "−"
            gestureHUD = PlayerGestureHUD(
                symbol: target >= seekStartPosition ? "goforward" : "gobackward",
                title: "\(signed)\(formattedPlaybackTime(moved))",
                detail: "\(formattedPlaybackTime(seekStartPosition)) → \(formattedPlaybackTime(target))",
                progress: total > 0 ? target / total : nil
            )
        case .brightness:
            let next = min(max(brightnessStart - dy / 260, 0.02), 1)
            UIScreen.main.brightness = next
            gestureHUD = PlayerGestureHUD(
                symbol: "sun.max.fill",
                title: "亮度 \(Int((next * 100).rounded()))%",
                detail: nil,
                progress: Double(next)
            )
        case .volume:
            let next = min(max(volumeStart - Float(dy / 260), 0), 1)
            applySystemVolume(next)
            gestureHUD = PlayerGestureHUD(
                symbol: next <= 0.001 ? "speaker.slash.fill" : "speaker.wave.2.fill",
                title: "音量 \(Int((next * 100).rounded()))%",
                detail: nil,
                progress: Double(next)
            )
        case .none:
            break
        }
    }

    private func finishPlayerDrag(_ value: DragGesture.Value) {
        let axis = dragAxis
        dragAxis = .none
        // 加速手势期间产生的拖动不算进度/音量操作。
        guard !isRateBoosting else { return }
        defer { scheduleHUDClear() }
        guard axis == .seek else { return }
        // 松手才真正跳转，拖动过程只更新提示，避免反复 seek 造成卡顿。
        _ = seek(to: seekPreviewTarget)
        withAnimation(.easeInOut(duration: 0.18)) { controlsVisible = true }
        scheduleControlsHide()
    }

    private func scheduleHUDClear() {
        hudClearTask?.cancel()
        hudClearTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { gestureHUD = nil }
        }
    }

    private func currentSystemVolume() -> Float {
        AVAudioSession.sharedInstance().outputVolume
    }

    /// 系统音量没有公开写接口，这里借 MPVolumeView 内部的 slider 来设，和实体音量键效果一致。
    private func applySystemVolume(_ value: Float) {
        if Self.volumeSlider == nil {
            let volumeView = MPVolumeView(frame: CGRect(x: -2000, y: -2000, width: 40, height: 40))
            volumeView.showsRouteButton = false
            if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
               let window = scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first {
                window.addSubview(volumeView)
            }
            Self.volumeSlider = volumeView.subviews.compactMap { $0 as? UISlider }.first
        }
        Self.volumeSlider?.value = min(max(value, 0), 1)
    }

    private func gestureHUDView(_ hud: PlayerGestureHUD) -> some View {
        VStack(spacing: 7) {
            HStack(spacing: 8) {
                Image(systemName: hud.symbol).font(.system(size: 15, weight: .semibold))
                Text(hud.title).font(.headline.monospacedDigit())
            }
            .foregroundStyle(.white)
            if let detail = hud.detail {
                Text(detail)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.75))
            }
            if let progress = hud.progress {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.22))
                        Capsule()
                            .fill(Color.white)
                            .frame(width: max(2, geo.size.width * CGFloat(min(max(progress, 0), 1))))
                    }
                }
                .frame(width: 150, height: 3)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 16))
        .transition(.opacity)
    }

    private func formattedPlaybackTime(_ value: Double) -> String {
        guard value.isFinite, value >= 0 else { return "00:00" }
        let seconds = Int(value)
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        let remainder = seconds % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, remainder)
            : String(format: "%02d:%02d", minutes, remainder)
    }

    private var episodePanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("选集")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                    if let activePlayback {
                        Text("\(activePlayback.videoTitle) · \(activePlayback.sourceName)")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.5))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { showingEpisodePicker = false }
                    scheduleControlsHide()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: 28, height: 28)
                        .background(.white.opacity(0.12), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("收起选集")
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 10)

            if let playback = activePlayback, playback.playSources.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(playback.playSources) { source in
                            let isCurrentSource = source.id == playback.selectedSourceID
                            Button {
                                if let first = source.episodes.first {
                                    selectEpisode(source: source, episode: first)
                                }
                            } label: {
                                Text(source.name)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(isCurrentSource ? Color.black : Color.white)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 6)
                                    .background(
                                        Capsule().fill(isCurrentSource ? Color.white : Color.white.opacity(0.14))
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .padding(.bottom, 10)
            }

            ScrollView {
                VStack(spacing: 6) {
                    if let playback = activePlayback,
                       let source = playback.playSources.first(where: { $0.id == playback.selectedSourceID }) {
                        ForEach(source.episodes) { episode in
                            episodePanelRow(
                                episode,
                                sourceName: source.name,
                                isCurrent: episode.id == playback.selectedEpisodeID
                            ) {
                                selectEpisode(source: source, episode: episode)
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 16)
            }
        }
        .frame(width: panelWidth)
        .frame(maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(.ultraThinMaterial)
        )
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Color.black.opacity(0.35))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(.white.opacity(0.10), lineWidth: 0.8)
        )
        .environment(\.colorScheme, .dark)
        .shadow(color: .black.opacity(0.4), radius: 28, x: 0, y: 10)
        .padding(.trailing, 10)
        .padding(.top, 50)
        .padding(.bottom, 44)
    }

    private func episodePanelRow(
        _ episode: TVBoxEpisode,
        sourceName: String,
        isCurrent: Bool,
        onTap: @escaping () -> Void
    ) -> some View {
        Button(action: onTap) {
            HStack(spacing: 10) {
                ZStack {
                    Circle().fill(isCurrent ? Color.white : Color.white.opacity(0.12))
                    Image(systemName: "play.fill")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(isCurrent ? Color.black : Color.white.opacity(0.8))
                }
                .frame(width: 30, height: 30)

                VStack(alignment: .leading, spacing: 2) {
                    Text(episode.name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(sourceName)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.5))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isCurrent ? Color.white.opacity(0.16) : Color.white.opacity(0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(isCurrent ? Color.white.opacity(0.85) : Color.clear, lineWidth: 1.2)
            )
        }
        .buttonStyle(.plain)
    }

    private func selectEpisode(source: TVBoxPlaySource, episode: TVBoxEpisode) {
        guard let nextURL = URL(string: episode.url),
              ["http", "https"].contains(nextURL.scheme?.lowercased() ?? ""),
              let playback = activePlayback else { return }
        savingProgressBeforeSwitch()
        Task {
            // 分享页要先解析成 m3u8，否则切过去就是一屏 403。
            let resolved = await TVBoxPlaybackResolver.resolvePlayableURL(nextURL) ?? nextURL
            await MainActor.run {
                activePlayback = TVBoxPlayback(
                    videoTitle: playback.videoTitle,
                    sourceName: source.name,
                    episodeName: episode.name,
                    url: resolved,
                    playSources: playback.playSources,
                    selectedSourceID: source.id,
                    selectedEpisodeID: episode.id,
                    siteName: playback.siteName,
                    siteID: playback.siteID
                )
                showingEpisodePicker = false
                scheduleControlsHide()
            }
        }
    }

    private func savingProgressBeforeSwitch() {
        savePlaybackProgress()
        resumeAppliedURL = ""
        resumePositionState = 0
        lastKnownPlaybackPosition = 0
        lastKnownPlaybackDuration = 0
        lastPersistedPlaybackPosition = 0
    }

    private func downloadCurrent() {
        if let activePlayback {
            enqueueTVBoxDownload(activePlayback.url.absoluteString, fileName: "\(activePlayback.videoTitle)_\(activePlayback.episodeName)")
        } else {
            onDownload?()
            downloadFeedback = "已加入下载队列"
        }
    }

    private func enqueueTVBoxDownload(_ address: String, fileName: String? = nil) {
        guard let queue = downloadQueue,
              let target = URL(string: address),
              Self.isDownloadable(target) else { return }
        if target.pathExtension.lowercased() == "m3u8" {
            queue.enqueueHLS(target, fileName: fileName, stripMarkedAds: stripAdsOnDownload)
        } else {
            queue.enqueueDirect(target, fileName: fileName)
        }
        downloadFeedback = "已加入下载队列"
    }

    private static func isDownloadable(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext == "m3u8" || ["mp4", "m4v", "mov", "ts", "mkv", "avi", "webm", "flv"].contains(ext)
    }

    @MainActor
    private func configureCurrentPlayback() {
        if let activePlayback,
           adFilterFailedSourceURL == activePlayback.url {
            configureAVPlayer()
            return
        }
        if let activePlayback,
           let filteredPlaylistURL,
           filteredPlaylistSourceURL == activePlayback.url,
           stripMarkedAds {
            configureAVPlayer()
            return
        }

        if let oldPlaylist = filteredPlaylistURL {
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            try? FileManager.default.removeItem(at: oldPlaylist)
        }
        filteredPlaylistURL = nil
        filteredPlaylistSourceURL = nil

        guard stripMarkedAds, let activePlayback else {
            isPreparingFilteredPlaylist = false
            configureAVPlayer()
            return
        }
        // 缓存代理会在同一次拉取里顺手把广告分片摘掉，
        // 这里就不再多拉一遍列表了——慢站第二遍经常超时，反而回退成带广告的原始列表。
        if HLSSegmentCache.isEnabled {
            isPreparingFilteredPlaylist = false
            configureAVPlayer()
            return
        }

        startAdFiltering(for: activePlayback.url)
    }

    /// 单独摘广告的一步。缓存代理能顺手摘掉时不会走到这里，
    /// 一旦代理失败（本地服务没起来、列表结构不支持等）就退回来只做过滤，
    /// 免得出现「一缓存就整条链路失效、广告和缓存一起没了」。
    @MainActor
    private func startAdFiltering(for source: URL) {
        adFilterTask?.cancel()
        isPreparingFilteredPlaylist = true
        adFilterTask = Task {
            do {
                // 不能只看扩展名：有些站播放地址没有 .m3u8，但内容就是 HLS，
                // 只按扩展名判断会出现「下载能去广告、播放去不掉」。
                guard await HLSPlaybackAdFilter.looksLikeHLS(url: source, headers: headers) else {
                    await MainActor.run {
                        guard self.activePlayback?.url == source else { return }
                        isPreparingFilteredPlaylist = false
                        adFilterFailedSourceURL = source
                        AppDiagnostics.shared.log("TVBOX", "不是 HLS 播放列表，跳过广告过滤")
                        configureAVPlayer()
                    }
                    return
                }
                let result = try await HLSPlaybackAdFilter.prepare(url: source, headers: headers)
                await MainActor.run {
                    guard self.activePlayback?.url == source else { return }
                    if let result {
                        filteredPlaylistURL = result.playlistURL
                        filteredPlaylistSourceURL = source
                        AppDiagnostics.shared.log("TVBOX", "播放前过滤广告分片：\(result.removedSegmentCount) 个")
                        isPreparingFilteredPlaylist = false
                        configureAVPlayer()
                    } else {
                        AppDiagnostics.shared.log("TVBOX", "播放列表未检测到可安全过滤的广告分片")
                        isPreparingFilteredPlaylist = false
                        // 记下来：这个源已经查过、没有可删的分片，别每次都重跑一遍拉取。
                        adFilterFailedSourceURL = source
                        cachedPlaylistURL = nil
                        cachedPlaylistSourceURL = nil
                        configureAVPlayer()
                    }
                }
            } catch {
                if Task.isCancelled { return }
                await MainActor.run {
                    guard self.activePlayback?.url == source else { return }
                    isPreparingFilteredPlaylist = false
                    adFilterFailedSourceURL = source
                    AppDiagnostics.shared.log("TVBOX", "广告过滤失败，回退原始播放列表：\(error.localizedDescription)")
                    configureAVPlayer()
                }
            }
        }
    }

    /// 默认音频会话是 ambient，会被手机侧边的静音开关一并静音。
    /// 视频播放要显式声明成 playback，静音时也能出声（VLC 那条路径早就这么设了）。
    private static func activatePlaybackAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback, options: [.allowAirPlay])
        try? session.setActive(true)
    }

    @MainActor
    private func configureAVPlayer() {
        guard !usesVLC else { return }
        Self.activatePlaybackAudioSession()

        // 先把播放列表换成缓存代理地址，再建 AVPlayerItem。
        // 代理是异步的，这里只触发一次，完成后重新进本函数走正常建流路径。
        let cacheSource: URL? = {
            if let activePlayback { return activePlayback.url }
            return ["m3u8", "m3u"].contains(currentURL.pathExtension.lowercased()) ? currentURL : nil
        }()
        // 广告过滤还没出结果时先不代理：否则会把带广告的原始列表写进缓存，
        // 后面缓存命中就一直带广告，看着像「播放去广告失效」。
        if isPreparingFilteredPlaylist { return }
        if let cacheSource,
           HLSSegmentCache.isEnabled,
           cachedPlaylistSourceURL != cacheSource,
           cacheFailedSourceURL != cacheSource,
           !isPreparingStreamCache {
            isPreparingStreamCache = true
            // 已经过滤过广告就直接拿过滤后的列表做底，省一次重复拉取。
            let base: URL
            if filteredPlaylistSourceURL == cacheSource, let filteredPlaylistURL {
                base = filteredPlaylistURL
            } else {
                base = cacheSource
            }
            Task {
                do {
                    let result = try await HLSPlaylistProxy.proxy(url: base, headers: headers, stripAds: stripMarkedAds)
                    await MainActor.run {
                        isPreparingStreamCache = false
                        guard self.activePlayback?.url == cacheSource || (self.activePlayback == nil && self.currentURL == cacheSource) else { return }
                        if let result {
                            cachedPlaylistURL = result.url
                            cachedPlaylistSourceURL = cacheSource
                            AppDiagnostics.shared.log("CACHE", "播放列表已代理到本地缓存：\(result.segmentCount) 片")
                            configureAVPlayer()
                        } else {
                            cacheFailedSourceURL = cacheSource
                            AppDiagnostics.shared.log("CACHE", "播放列表代理返回空（skd:// 或本地服务未就绪），回退直连")
                            // 代理不成就单独走广告过滤，别让「去广告」跟着一起失效。
                            if stripMarkedAds, let active = activePlayback, active.url == cacheSource, filteredPlaylistSourceURL != cacheSource {
                                startAdFiltering(for: cacheSource)
                            } else {
                                configureAVPlayer()
                            }
                        }
                    }
                } catch {
                    await MainActor.run {
                        isPreparingStreamCache = false
                        guard self.activePlayback?.url == cacheSource || (self.activePlayback == nil && self.currentURL == cacheSource) else { return }
                        cacheFailedSourceURL = cacheSource
                        AppDiagnostics.shared.log("CACHE", "播放列表代理失败：\(error.localizedDescription)，回退直连")
                        if stripMarkedAds, let active = activePlayback, active.url == cacheSource, filteredPlaylistSourceURL != cacheSource {
                            startAdFiltering(for: cacheSource)
                        } else {
                            configureAVPlayer()
                        }
                    }
                }
            }
            return
        }

        itemObservation = nil
        timeControlObservation = nil
        player?.pause()
        playerItemStatus = .unknown
        isBuffering = true
        playbackInfoText = nil
        let asset: AVURLAsset
        if HLSSegmentCache.isEnabled,
           let cacheSource,
           cachedPlaylistSourceURL == cacheSource,
           let cachedPlaylistURL {
            asset = AVURLAsset(url: cachedPlaylistURL, options: headers.isEmpty ? nil : ["AVURLAssetHTTPHeaderFieldsKey": headers])
        } else if let activePlayback,
           filteredPlaylistSourceURL == activePlayback.url,
           let filteredPlaylistURL {
            asset = AVURLAsset(url: filteredPlaylistURL, options: headers.isEmpty ? nil : ["AVURLAssetHTTPHeaderFieldsKey": headers])
        } else if let activePlayback {
            asset = TVBoxPlaybackPreloader.shared.asset(for: activePlayback.url)
        } else if currentURL == url, let preloadedAsset {
            asset = preloadedAsset
        } else {
            asset = AVURLAsset(url: currentURL, options: headers.isEmpty ? nil : ["AVURLAssetHTTPHeaderFieldsKey": headers])
        }
        let item = AVPlayerItem(asset: asset)
        bufferedRanges = []
        // 默认算法在 2x 以上会把音频静音（所以按住 2x 有声音、滑到 3x 就哑）。
        // spectral 支持 1/32~32 倍且变调不变音，全速率都能出声。
        item.audioTimePitchAlgorithm = .spectral
        // 播完自动下一集：只监听当前 item，换集时重新挂。
        if let playbackEndObserver { NotificationCenter.default.removeObserver(playbackEndObserver) }
        playbackEndObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name.AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { _ in
            Task { @MainActor in handlePlaybackEnded() }
        }
        // 过滤/代理后的播放列表由本地服务提供，某些源（AES-128 密钥在远端）AVPlayer 会一直停在
        // unknown 不给 failed，这里兜底：看缓冲有没有进展，卡死就退回原始列表，绝不无限转圈。
        filteredPlaybackWatchdog?.cancel()
        let usingLocalPlaylist = activePlayback.map { playback in
            (filteredPlaylistSourceURL == playback.url && filteredPlaylistURL != nil)
                || (HLSSegmentCache.isEnabled && cachedPlaylistSourceURL == playback.url && cachedPlaylistURL != nil)
        } ?? false
        // 走本地缓存时不需要备 12 秒：数据在磁盘上，要多少给多少，
        // 备太多反而让 seek 之后迟迟不肯起播（这就是「明明有缓存还在缓冲」）。
        item.preferredForwardBufferDuration = usingLocalPlaylist ? 4 : 12
        if let activePlayback, usingLocalPlaylist {
            filteredPlaybackWatchdog = Task { @MainActor in
                // 这类站首片 2~3MB、key 单独一次请求，起播本来就慢。
                // 固定超时两头不讨好：短了把能播的判死，长了让真失败的黑屏干等。
                // 改成看缓冲有没有进展：连续 5 秒一点没涨就判定卡死并回退，有进展就继续等（上限 25 秒）。
                var lastLoaded = 0.0
                var stagnantSeconds = 0
                let deadline = Date().addingTimeInterval(25)
                func stillLocal(_ playback: TVBoxPlayback) -> Bool {
                    (filteredPlaylistSourceURL == playback.url && filteredPlaylistURL != nil)
                        || (cachedPlaylistSourceURL == playback.url && cachedPlaylistURL != nil)
                }
                while Date() < deadline {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    if Task.isCancelled { return }
                    let current = activePlayback.url
                    guard stillLocal(activePlayback),
                          playerItemStatus != .readyToPlay else { return }
                    let loaded = player?.currentItem?.loadedTimeRanges.last?.timeRangeValue.end.seconds ?? 0
                    if loaded > lastLoaded + 0.01 {
                        lastLoaded = loaded
                        stagnantSeconds = 0
                    } else {
                        stagnantSeconds += 1
                    }
                    // 缓冲已经涨到能起播还没 ready，说明不是卡在网络上，再多给几秒。
                    if stagnantSeconds >= 5, lastLoaded <= 0.01 {
                        let reason = player?.currentItem?.error?.localizedDescription ?? "无 error"
                        AppDiagnostics.shared.log("TVBOX", "本地播放列表 5 秒无任何缓冲进展（status=\(playerItemStatus.rawValue)，error=\(reason)），回退直连")
                        fallBackToDirectPlaylist(for: current)
                        return
                    }
                }
                let current = activePlayback.url
                guard stillLocal(activePlayback),
                      playerItemStatus != .readyToPlay else { return }
                let reason = player?.currentItem?.error?.localizedDescription ?? "无 error"
                AppDiagnostics.shared.log("TVBOX", "本地播放列表 25 秒未就绪（status=\(playerItemStatus.rawValue)，缓冲=\(String(format: "%.1f", lastLoaded)) 秒，error=\(reason)），回退直连")
                fallBackToDirectPlaylist(for: current)
            }
        }
        itemObservation = item.observe(\.status, options: [.initial, .new]) { observed, _ in
            DispatchQueue.main.async {
                playerItemStatus = observed.status
                if observed.status == .readyToPlay || observed.status == .failed {
                    filteredPlaybackWatchdog?.cancel()
                    filteredPlaybackWatchdog = nil
                }
                if observed.status == .readyToPlay {
                    let duration = observed.duration.seconds
                    if duration.isFinite { lastKnownPlaybackDuration = duration }
                    playbackInfoText = Self.describeVideoTrack(of: observed)
                }
                let localFailed: URL? = {
                    guard observed.status == .failed, let activePlayback else { return nil }
                    if filteredPlaylistSourceURL == activePlayback.url, filteredPlaylistURL != nil {
                        return activePlayback.url
                    }
                    if cachedPlaylistSourceURL == activePlayback.url, cachedPlaylistURL != nil {
                        return activePlayback.url
                    }
                    return nil
                }()
                if let localFailed {
                    // 带上 AVFoundation 的 domain/code：-11800 是「打不开」，底下 -1004 才是连不上，
                    // -12881 之类则是解密失败，光看文案分不出来。
                    let nsError = observed.error as NSError?
                    let detail = nsError.map { "\($0.domain) \($0.code) / \($0.localizedDescription)" } ?? "无 error"
                    AppDiagnostics.shared.log("TVBOX", "本地播放列表无法播放（\(detail)），回退直连")
                    fallBackToDirectPlaylist(for: localFailed)
                    return
                } else if observed.status == .failed {
                    playerErrorMessage = observed.error?.localizedDescription ?? "视频资源加载失败，请检查链接、Cookie 或 Referer。"
                } else if observed.status == .readyToPlay,
                          resumePositionState > 0,
                          resumeAppliedURL != currentURL.absoluteString {
                    resumeAppliedURL = currentURL.absoluteString
                    player?.seek(to: CMTime(seconds: resumePositionState, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                }
            }
        }
        if let player {
            if let periodicTimeObserver { player.removeTimeObserver(periodicTimeObserver); self.periodicTimeObserver = nil }
            // 分片在本地磁盘上时，没必要等系统判断「缓冲够了」才开始出画面：
            // 拖动松手后先出帧，后面缺的片由本地服务立刻补。
            player.automaticallyWaitsToMinimizeStalling = !usingLocalPlaylist
            player.replaceCurrentItem(with: item)
            timeControlObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) { observed, _ in
                DispatchQueue.main.async {
                    isBuffering = observed.timeControlStatus == .waitingToPlayAtSpecifiedRate
                    updateBufferingOverlay(isBuffering)
                }
            }
            player.play()
            avIsPlaying = true
        } else {
            let newPlayer = AVPlayer(playerItem: item)
            timeControlObservation = newPlayer.observe(\.timeControlStatus, options: [.initial, .new]) { observed, _ in
                DispatchQueue.main.async {
                    isBuffering = observed.timeControlStatus == .waitingToPlayAtSpecifiedRate
                    updateBufferingOverlay(isBuffering)
                }
            }
            newPlayer.allowsExternalPlayback = true
            player = newPlayer
            newPlayer.play()
            avIsPlaying = true
        }
        if let player {
            periodicTimeObserver = player.addPeriodicTimeObserver(
                forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
                queue: .main
            ) { time in
                refreshBufferedRanges()
                guard let activePlayback,
                      time.seconds.isFinite, time.seconds >= 0 else { return }
                let duration = player.currentItem?.duration.seconds ?? 0
                lastKnownPlaybackPosition = time.seconds
                lastKnownPlaybackDuration = duration.isFinite ? duration : 0
                if time.seconds - lastPersistedPlaybackPosition >= 10 {
                    lastPersistedPlaybackPosition = time.seconds
                    onPlaybackProgress?(activePlayback, time.seconds, lastKnownPlaybackDuration)
                }
            }
        }
    }

    private func refreshBufferedRanges() {
        guard !usesVLC else {
            if !bufferedRanges.isEmpty { bufferedRanges = [] }
            return
        }
        var ranges: [ClosedRange<Double>] = player?.currentItem?.loadedTimeRanges.compactMap { value in
            let range = value.timeRangeValue
            let start = range.start.seconds
            let length = range.duration.seconds
            guard start.isFinite, length.isFinite, length > 0 else { return nil }
            return start...(start + length)
        } ?? []
        // AVPlayer 的 loadedTimeRanges 只领先播放点几秒，肉眼基本看不见；
        // 这里把磁盘上已经缓存的分片按时间轴换算成区间并进去，进度条才是「真实可用」的长度。
        ranges.append(contentsOf: HLSSegmentCache.shared.cachedTimeRanges())
        ranges.sort { $0.lowerBound < $1.lowerBound }
        var merged: [ClosedRange<Double>] = []
        for range in ranges {
            if let last = merged.last, range.lowerBound <= last.upperBound + 0.01 {
                merged[merged.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        if merged != bufferedRanges { bufferedRanges = merged }
    }

    /// 缓冲浮层消抖：真的连续卡 0.35 秒以上才盖上去，避免拖动时闪一下黑底。
    private func updateBufferingOverlay(_ buffering: Bool) {
        if buffering {
            guard !showBufferingOverlay, playerItemStatus == .readyToPlay else { return }
            guard bufferingOverlayTask == nil else { return }
            bufferingOverlayTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 350_000_000)
                if !Task.isCancelled, isBuffering { showBufferingOverlay = true }
                bufferingOverlayTask = nil
            }
        } else {
            bufferingOverlayTask?.cancel()
            bufferingOverlayTask = nil
            if showBufferingOverlay { withAnimation(.easeOut(duration: 0.15)) { showBufferingOverlay = false } }
        }
    }

    /// 本地列表（广告过滤或缓存代理）起不来时退回直连原始地址。
    /// 同时把这个源记进失败名单，避免回退后又立刻重新代理、来回打转。
    @MainActor
    private func fallBackToDirectPlaylist(for source: URL) {
        adFilterFailedSourceURL = source
        cacheFailedSourceURL = source
        if let stale = filteredPlaylistURL, stale.isFileURL {
            try? FileManager.default.removeItem(at: stale)
        }
        filteredPlaylistURL = nil
        filteredPlaylistSourceURL = nil
        cachedPlaylistURL = nil
        cachedPlaylistSourceURL = nil
        playerErrorMessage = nil
        configureAVPlayer()
    }

    // MARK: - 播放控制

    private var windowWidth: CGFloat {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })?
            .windows.first(where: { $0.isKeyWindow })?.bounds.width ?? 390
    }

    private var panelWidth: CGFloat {
        max(280, min(430, windowWidth * 0.56))
    }

    private var feedbackBottomInset: CGFloat {
        controlsVisible && !isLocked ? 132 : 52
    }

    private func toggleControls() {
        // 面板开着时，单击先收面板，控制层保持不动。
        if showingMorePanel || showingOrientationPanel {
            closePanels()
            return
        }
        withAnimation(.easeInOut(duration: 0.18)) { controlsVisible.toggle() }
        if controlsVisible { scheduleControlsHide() } else { hideControlsTask?.cancel() }
    }

    private func togglePanel(_ panel: PlayerPanel?) {
        hideControlsTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) {
            controlsVisible = true
            showingMorePanel = panel == .more
            showingOrientationPanel = panel == .orientation
            if panel != .more { showRateOptions = false }
        }
        // 面板全关回去了才恢复自动隐藏
        if panel == nil { scheduleControlsHide() }
    }

    private func closePanels() {
        withAnimation(.easeInOut(duration: 0.18)) {
            showingMorePanel = false
            showingOrientationPanel = false
            showRateOptions = false
        }
        scheduleControlsHide()
    }

    private func panelOverlay<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            content()
                .padding(.top, 66)
                .padding(.trailing, 14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .background(
            Color.black.opacity(0.28)
                .ignoresSafeArea()
                .onTapGesture { closePanels() }
        )
        .transition(.opacity)
    }

    private func popupRow(_ title: String, _ symbol: String, checked: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.system(size: 15)).frame(width: 22, alignment: .center)
                Text(title).font(.subheadline)
                Spacer(minLength: 8)
                if checked {
                    Image(systemName: "checkmark").font(.caption.weight(.semibold))
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .frame(height: 42)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func popupToggle(_ title: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            Text(title).font(.subheadline).foregroundStyle(.white)
        }
        .toggleStyle(.switch)
        .tint(.blue)
        .padding(.horizontal, 12)
        .frame(height: 44)
    }

    private var panelBackground: some View {
        RoundedRectangle(cornerRadius: 18)
            .fill(.ultraThinMaterial)
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.white.opacity(0.10), lineWidth: 0.5))
    }

    private var orientationPanelContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("屏幕方向")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.55))
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 4)
            popupRow("竖屏", "iphone", checked: orientationMode == .portrait) {
                setOrientation(.portrait)
                closePanels()
            }
            popupRow("横屏", "iphone.landscape", checked: orientationMode == .landscape) {
                setOrientation(.landscape)
                closePanels()
            }
            popupRow("跟随系统旋转", "arrow.triangle.2.circlepath", checked: orientationMode == .automatic) {
                setOrientation(.automatic)
                closePanels()
            }
        }
        .padding(.bottom, 6)
        .frame(width: min(260, windowWidth - 60))
        .background(panelBackground)
        .environment(\.colorScheme, .dark)
    }

    private var morePanelContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            if activePlayback != nil {
                popupRow("选集与线路", "list.bullet") {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showingMorePanel = false
                        showingEpisodePicker = true
                    }
                }
            }
            if canDownloadCurrent {
                popupRow("下载当前视频", "arrow.down.to.line") {
                    downloadCurrent()
                    closePanels()
                }
            }
            if !usesVLC {
                popupRow("播放速度 · \(rateText(playbackRate))", "speedometer") {
                    withAnimation(.easeInOut(duration: 0.18)) { showRateOptions.toggle() }
                }
                if showRateOptions {
                    HStack(spacing: 6) {
                        ForEach([0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { value in
                            Button {
                                setPlaybackRate(value)
                                withAnimation(.easeInOut(duration: 0.18)) { showRateOptions = false }
                            } label: {
                                Text(rateText(value))
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(abs(playbackRate - value) < 0.001 ? .black : .white)
                                    .padding(.horizontal, 9)
                                    .frame(height: 28)
                                    .background(
                                        abs(playbackRate - value) < 0.001 ? Color.white : Color.white.opacity(0.14),
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
                }
            }
            Divider().overlay(Color.white.opacity(0.12))
            popupToggle("播放时跳过广告片段", isOn: $stripMarkedAds)
            popupToggle("播完自动下一集", isOn: $autoNext)
            popupToggle("下载时跳过广告分片", isOn: $stripAdsOnDownload)
            popupToggle("下载后删除源 TS（转 MP4 成功时）", isOn: $deleteSourceAfterDownload)
            Divider().overlay(Color.white.opacity(0.12))
            popupRow(fillScreen ? "还原画面" : "填充画面",
                     fillScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right") {
                withAnimation(.easeInOut(duration: 0.2)) { fillScreen.toggle() }
            }
        }
        .padding(.vertical, 6)
        .frame(width: min(300, windowWidth - 60))
        .background(panelBackground)
        .environment(\.colorScheme, .dark)
    }

    private func togglePlayback() {
        if usesVLC {
            vlcIsPlaying.toggle()
        } else if avIsPlaying {
            player?.pause()
            avIsPlaying = false
        } else {
            player?.play()
            avIsPlaying = true
        }
        scheduleControlsHide()
    }

    private var currentPosition: Double {
        if usesVLC { return lastKnownPlaybackPosition }
        let value = player?.currentTime().seconds ?? lastKnownPlaybackPosition
        return value.isFinite ? value : lastKnownPlaybackPosition
    }

    private var currentDuration: Double {
        if usesVLC { return lastKnownPlaybackDuration }
        let value = player?.currentItem?.duration.seconds ?? lastKnownPlaybackDuration
        return value.isFinite ? value : lastKnownPlaybackDuration
    }

    @discardableResult
    private func seek(to target: Double) -> Double {
        let limit = currentDuration
        let clamped = limit > 0 ? min(max(0, target), limit) : max(0, target)
        if usesVLC {
            vlcSeekRequest = clamped
            lastKnownPlaybackPosition = clamped
        } else {
            // 精确 seek 要求从关键帧解到目标帧，HLS 上每次都要重新解码一串分片，
            // 即使这些分片已经在本地磁盘里也会卡一下。给半秒容差后落点仍在关键帧附近。
            let tolerance = CMTime(seconds: 0.5, preferredTimescale: 600)
            player?.seek(to: CMTime(seconds: clamped, preferredTimescale: 600), toleranceBefore: tolerance, toleranceAfter: tolerance)
            lastKnownPlaybackPosition = clamped
        }
        return clamped
    }

    private func jump(by delta: Double) {
        let target = seek(to: currentPosition + delta)
        seekFeedback = "\(delta >= 0 ? "+" : "−")\(formattedPlaybackTime(abs(delta)))  ·  \(formattedPlaybackTime(target))"
        scheduleControlsHide()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) { seekFeedback = nil }
    }

    private func rateText(_ value: Double) -> String {
        value == 1 ? "1×" : String(format: "%g×", value)
    }

    // MARK: - 上一集 / 下一集

    private var currentEpisodeContext: (source: TVBoxPlaySource, index: Int)? {
        guard let activePlayback,
              let source = activePlayback.playSources.first(where: { $0.id == activePlayback.selectedSourceID }),
              let index = source.episodes.firstIndex(where: { $0.id == activePlayback.selectedEpisodeID }) else {
            return nil
        }
        return (source, index)
    }

    private var canPlayPrev: Bool {
        guard let context = currentEpisodeContext else { return false }
        return context.index > 0
    }

    private var canPlayNext: Bool {
        guard let context = currentEpisodeContext else { return false }
        return context.index + 1 < context.source.episodes.count
    }

    /// 一集播完：记完时长，按开关自动进下一集。
    @MainActor
    private func handlePlaybackEnded() {
        avIsPlaying = false
        if lastKnownPlaybackDuration > 0 {
            lastKnownPlaybackPosition = lastKnownPlaybackDuration
        }
        guard autoNext, canPlayNext else { return }
        AppDiagnostics.shared.log("PLAYER", "本集播放结束，自动播放下一集")
        playRelativeEpisode(1)
    }

    private func playRelativeEpisode(_ offset: Int) {
        guard let context = currentEpisodeContext else { return }
        let next = context.index + offset
        guard context.source.episodes.indices.contains(next) else { return }
        selectEpisode(source: context.source, episode: context.source.episodes[next])
    }

    /// 左下角那行 `HEVC 1080p 25FPS 2049kbps`：AVPlayer 拿得到轨道参数才显示。
    private static func describeVideoTrack(of item: AVPlayerItem) -> String? {
        guard let track = item.asset.tracks(withMediaType: .video).first else { return nil }
        var parts: [String] = []
        if let raw = track.formatDescriptions.first {
            let description = raw as! CMFormatDescription
            let subType = CMFormatDescriptionGetMediaSubType(description)
            if subType == kCMVideoCodecType_HEVC {
                parts.append("HEVC")
            } else if subType == kCMVideoCodecType_H264 {
                parts.append("H.264")
            }
        }
        let size = track.naturalSize.applying(track.preferredTransform)
        let height = Int(abs(size.height).rounded())
        if height > 0 { parts.append("\(height)p") }
        let fps = track.nominalFrameRate
        if fps > 0 { parts.append("\(Int(fps.rounded()))FPS") }
        let kbps = Int(track.estimatedDataRate / 1000)
        if kbps > 0 { parts.append("\(kbps)kbps") }
        return parts.isEmpty ? nil : parts.joined(separator: "  ")
    }

    private func setOrientation(_ mode: PlayerOrientationMode) {
        orientationMode = mode
        requestOrientation(mode)
        scheduleControlsHide()
    }

    private func requestOrientation(_ mode: PlayerOrientationMode) {
        let mask: UIInterfaceOrientationMask
        switch mode {
        case .portrait: mask = .portrait
        case .landscape: mask = [.landscapeLeft, .landscapeRight]
        case .automatic: mask = .allButUpsideDown
        }
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        if #available(iOS 16.0, *) {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { error in
                AppDiagnostics.shared.log("PLAYER", "方向切换失败：\(error.localizedDescription)")
            }
        }
    }

    private func scheduleControlsHide() {
        hideControlsTask?.cancel()
        // 面板（更多 / 方向 / 选集）还开着就不该自己消失：用户打开二级菜单说明他要操作。
        guard !showingMorePanel, !showingOrientationPanel, !showingEpisodePicker, !isLocked else { return }
        hideControlsTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(.easeOut(duration: 0.25)) {
                    controlsVisible = false
                }
            }
        }
    }

    private func setPlaybackRate(_ rate: Double) {
        playbackRate = rate
        guard let player else { return }
        if player.timeControlStatus == .playing {
            player.rate = Float(rate)
        } else {
            player.defaultRate = Float(rate)
        }
        scheduleControlsHide()
    }

    private func savePlaybackProgress() {
        guard let activePlayback else { return }
        let playerPosition = player?.currentTime().seconds ?? lastKnownPlaybackPosition
        let position = playerPosition.isFinite && playerPosition >= 0 ? playerPosition : lastKnownPlaybackPosition
        let playerDuration = player?.currentItem?.duration.seconds ?? lastKnownPlaybackDuration
        let duration = playerDuration.isFinite ? playerDuration : lastKnownPlaybackDuration
        onPlaybackProgress?(activePlayback, position, duration)
    }

    private func closePlayer() {
        savePlaybackProgress()
        requestOrientation(.automatic)
        hideControlsTask?.cancel()
        player?.pause()
        onClose()
    }
}
