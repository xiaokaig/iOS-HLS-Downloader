import SwiftUI
import AVKit
import UIKit
import CoreMedia

private struct AVPlayerSurface: UIViewRepresentable {
    let player: AVPlayer?

    func makeUIView(context: Context) -> AVPlayerLayerContainer {
        let view = AVPlayerLayerContainer()
        view.playerLayer.videoGravity = .resizeAspect
        view.playerLayer.player = player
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
    @State private var showingEpisodePicker = false
    @State private var downloadFeedback: String?
    @AppStorage("hlsStripMarkedAds") private var stripMarkedAds = true
    @AppStorage("hlsDownloadStripMarkedAds") private var stripAdsOnDownload = true
    @AppStorage("hlsDeleteSourceAfterManualConvert") private var deleteSourceAfterManualConvert = false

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
    @State private var vlcStatusMessage: String? = "正在连接视频源…"
    @State private var filteredPlaylistURL: URL?
    @State private var filteredPlaylistSourceURL: URL?
    @State private var adFilterFailedSourceURL: URL?
    @State private var adFilterTask: Task<Void, Never>?
    @State private var isPreparingFilteredPlaylist = false
    @State private var filteredPlaybackWatchdog: Task<Void, Never>?
    @State private var vlcIsPlaying = true
    @State private var vlcSeekRequest: Double?
    @State private var player: AVPlayer?
    @State private var periodicTimeObserver: Any?
    @State private var resumeAppliedURL = ""
    @State private var resumePositionState = 0.0
    @State private var lastKnownPlaybackPosition = 0.0
    @State private var lastKnownPlaybackDuration = 0.0
    @State private var lastPersistedPlaybackPosition = 0.0
    @State private var playbackRate = 1.0
    @State private var dragOffset: CGFloat = 0
    @State private var controlsVisible = true
    @State private var isLocked = false
    @State private var pendingTapTask: Task<Void, Never>?
    @State private var lastDoubleTapDate = Date.distantPast
    @State private var hideControlsTask: Task<Void, Never>?
    @State private var seekFeedback: String?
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
                    .onEnded { value in
                        guard !isLocked else { return }
                        pendingTapTask?.cancel()
                        pendingTapTask = nil
                        lastDoubleTapDate = Date()
                        withAnimation(.easeInOut(duration: 0.18)) { controlsVisible = true }
                        jump(by: value.location.x < windowWidth / 2 ? -10 : 10)
                    }
            )
            .simultaneousGesture(
                DragGesture(minimumDistance: 28)
                    .onEnded { value in
                        guard !isLocked,
                              abs(value.translation.width) > 55,
                              abs(value.translation.width) > abs(value.translation.height) * 1.25 else { return }
                        seekBySwipe(value.translation.width)
                    }
            )

            if isPreparingFilteredPlaylist {
                VStack(spacing: 12) {
                    ProgressView().tint(.white).scaleEffect(1.2)
                    Text("正在检查播放列表广告片段…")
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
            } else if !usesVLC, playerErrorMessage == nil && (playerItemStatus != .readyToPlay || isBuffering) {
                VStack(spacing: 12) {
                    ProgressView().tint(.white).scaleEffect(1.2)
                    Text(playerItemStatus == .readyToPlay ? "正在缓冲视频…" : "正在加载视频源…")
                        .font(.footnote).foregroundStyle(.white.opacity(0.85))
                }
                .padding(18)
                .background(.black.opacity(0.48), in: RoundedRectangle(cornerRadius: 14))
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
                        }
                )
                .transition(.opacity)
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
                          value.translation.height > 0,
                          abs(value.translation.height) > abs(value.translation.width) * 1.2 else { return }
                    dragOffset = min(value.translation.height, 260)
                }
                .onEnded { value in
                    guard !isLocked else {
                        withAnimation(.interactiveSpring(response: 0.32, dampingFraction: 0.82)) { dragOffset = 0 }
                        return
                    }
                    let isDownward = value.translation.height > 0 &&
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
            if activePlayback != nil { configureCurrentPlayback() }
        }
        .onChange(of: currentURL) { _ in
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
            requestOrientation(.automatic)
            itemObservation = nil
            timeControlObservation = nil
            hideControlsTask?.cancel()
            adFilterTask?.cancel()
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
        Menu {
            Button { setOrientation(.portrait) } label: {
                Label("竖屏", systemImage: orientationMode == .portrait ? "checkmark" : "iphone")
            }
            Button { setOrientation(.landscape) } label: {
                Label("横屏", systemImage: orientationMode == .landscape ? "checkmark" : "iphone.landscape")
            }
            Button { setOrientation(.automatic) } label: {
                Label("跟随系统旋转", systemImage: orientationMode == .automatic ? "checkmark" : "arrow.triangle.2.circlepath")
            }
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
        Menu {
            if activePlayback != nil {
                Button {
                    withAnimation(.easeInOut(duration: 0.22)) { showingEpisodePicker = true }
                } label: {
                    Label("选集与线路", systemImage: "list.bullet")
                }
            }
            if canDownloadCurrent {
                Button(action: downloadCurrent) {
                    Label("下载当前视频", systemImage: "arrow.down.to.line")
                }
            }
            if !usesVLC {
                Menu("播放速度") {
                    ForEach([0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { value in
                        Button {
                            setPlaybackRate(value)
                        } label: {
                            if abs(playbackRate - value) < 0.001 {
                                Label(rateText(value), systemImage: "checkmark")
                            } else {
                                Text(rateText(value))
                            }
                        }
                    }
                }
            }
            Toggle("播放时跳过广告片段", isOn: $stripMarkedAds)
            Toggle("下载时跳过广告分片", isOn: $stripAdsOnDownload)
            Toggle("转换后删除源 TS", isOn: $deleteSourceAfterManualConvert)
            Divider()
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { fillScreen.toggle() }
                scheduleControlsHide()
            } label: {
                Label(fillScreen ? "还原画面" : "填充画面",
                      systemImage: fillScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 21, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("更多")
    }

    private func seekBySwipe(_ translation: CGFloat) {
        let delta = Double(translation) * 0.25
        let target = seek(to: currentPosition + delta)
        let signed = delta >= 0 ? "+" : "−"
        seekFeedback = "\(signed)\(formattedPlaybackTime(abs(delta)))  ·  \(formattedPlaybackTime(target))"
        withAnimation(.easeInOut(duration: 0.18)) { controlsVisible = true }
        scheduleControlsHide()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) { seekFeedback = nil }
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
        savePlaybackProgress()
        resumeAppliedURL = ""
        resumePositionState = 0
        lastKnownPlaybackPosition = 0
        lastKnownPlaybackDuration = 0
        lastPersistedPlaybackPosition = 0
        activePlayback = TVBoxPlayback(
            videoTitle: playback.videoTitle,
            sourceName: source.name,
            episodeName: episode.name,
            url: nextURL,
            playSources: playback.playSources,
            selectedSourceID: source.id,
            selectedEpisodeID: episode.id
        )
        showingEpisodePicker = false
        scheduleControlsHide()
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

        guard stripMarkedAds,
              let activePlayback,
              activePlayback.url.pathExtension.lowercased() == "m3u8" else {
            isPreparingFilteredPlaylist = false
            configureAVPlayer()
            return
        }

        adFilterTask?.cancel()
        isPreparingFilteredPlaylist = true
        adFilterTask = Task {
            do {
                let result = try await HLSPlaybackAdFilter.prepare(url: activePlayback.url, headers: headers)
                await MainActor.run {
                    guard self.activePlayback?.url == activePlayback.url else { return }
                    if let result {
                        filteredPlaylistURL = result.playlistURL
                        filteredPlaylistSourceURL = activePlayback.url
                        AppDiagnostics.shared.log("TVBOX", "播放前过滤广告分片：\(result.removedSegmentCount) 个")
                        isPreparingFilteredPlaylist = false
                        configureAVPlayer()
                    } else {
                        AppDiagnostics.shared.log("TVBOX", "播放列表未检测到可安全过滤的广告分片")
                        isPreparingFilteredPlaylist = false
                        configureAVPlayer()
                    }
                }
            } catch {
                if Task.isCancelled { return }
                await MainActor.run {
                    guard self.activePlayback?.url == activePlayback.url else { return }
                    isPreparingFilteredPlaylist = false
                    adFilterFailedSourceURL = activePlayback.url
                    AppDiagnostics.shared.log("TVBOX", "广告过滤失败，回退原始播放列表：\(error.localizedDescription)")
                    configureAVPlayer()
                }
            }
        }
    }

    @MainActor
    private func configureAVPlayer() {
        guard !usesVLC else { return }
        itemObservation = nil
        timeControlObservation = nil
        player?.pause()
        playerItemStatus = .unknown
        isBuffering = true
        playbackInfoText = nil
        let asset: AVURLAsset
        if let activePlayback,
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
        // 过滤后的播放列表是本地文件，某些源（AES-128 密钥在远端）AVPlayer 会一直停在
        // unknown 不给 failed，这里兜底：12 秒还不 ready 就退回原始列表，绝不无限转圈。
        filteredPlaybackWatchdog?.cancel()
        if let activePlayback,
           filteredPlaylistSourceURL == activePlayback.url,
           filteredPlaylistURL != nil {
            filteredPlaybackWatchdog = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 12_000_000_000)
                guard !Task.isCancelled else { return }
                let current = activePlayback.url
                guard filteredPlaylistSourceURL == current,
                      playerItemStatus != .readyToPlay else { return }
                AppDiagnostics.shared.log("TVBOX", "过滤后播放列表 12 秒未就绪（status=\(playerItemStatus.rawValue)），回退原始列表")
                adFilterFailedSourceURL = current
                if let stale = filteredPlaylistURL { try? FileManager.default.removeItem(at: stale) }
                filteredPlaylistURL = nil
                filteredPlaylistSourceURL = nil
                playerErrorMessage = nil
                configureAVPlayer()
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
                if observed.status == .failed,
                   let filteredPlaylistURL,
                   let activePlayback,
                   filteredPlaylistSourceURL == activePlayback.url {
                    AppDiagnostics.shared.log("TVBOX", "过滤后播放列表无法播放，回退原始列表")
                    adFilterFailedSourceURL = activePlayback.url
                    try? FileManager.default.removeItem(at: filteredPlaylistURL)
                    self.filteredPlaylistURL = nil
                    filteredPlaylistSourceURL = nil
                    playerErrorMessage = nil
                    configureAVPlayer()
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
            player.replaceCurrentItem(with: item)
            timeControlObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) { observed, _ in
                DispatchQueue.main.async {
                    isBuffering = observed.timeControlStatus == .waitingToPlayAtSpecifiedRate
                }
            }
            player.play()
            avIsPlaying = true
        } else {
            let newPlayer = AVPlayer(playerItem: item)
            timeControlObservation = newPlayer.observe(\.timeControlStatus, options: [.initial, .new]) { observed, _ in
                DispatchQueue.main.async {
                    isBuffering = observed.timeControlStatus == .waitingToPlayAtSpecifiedRate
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
        withAnimation(.easeInOut(duration: 0.18)) { controlsVisible.toggle() }
        if controlsVisible { scheduleControlsHide() } else { hideControlsTask?.cancel() }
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
            player?.seek(to: CMTime(seconds: clamped, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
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
