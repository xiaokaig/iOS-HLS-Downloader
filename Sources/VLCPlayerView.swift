import SwiftUI
import AVFoundation
import VLCKit

struct VLCPlayerView: UIViewRepresentable {
    let url: URL
    var headers: [String: String] = [:]
    @Binding var isPlaying: Bool
    @Binding var seekRequest: Double?
    var onStatusChange: (String?) -> Void = { _ in }
    var onProgressChange: (Double, Double) -> Void = { _, _ in }
    var onEnded: () -> Void = {}
    func makeCoordinator() -> Coordinator { Coordinator(url: url, headers: headers, onStatusChange: onStatusChange, onProgressChange: onProgressChange, onEnded: onEnded) }
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        let audioSession = AVAudioSession.sharedInstance()
        try? audioSession.setCategory(.playback, mode: .moviePlayback, options: [.allowAirPlay])
        try? audioSession.setActive(true)
        context.coordinator.player.delegate = context.coordinator
        context.coordinator.player.drawable = view
        context.coordinator.player.media = context.coordinator.makeMedia(url: url)
        context.coordinator.player.play()
        context.coordinator.lastCommandedPlaying = true
        return view
    }
    func updateUIView(_ view: UIView, context: Context) {
        let coordinator = context.coordinator
        if coordinator.url != url {
            coordinator.player.stop()
            coordinator.url = url
            coordinator.didReportPlaybackStart = false
            coordinator.lastReportedSecond = -10
            coordinator.player.media = coordinator.makeMedia(url: url)
            coordinator.player.play()
            coordinator.lastCommandedPlaying = true
        }
        if coordinator.lastCommandedPlaying != isPlaying {
            coordinator.lastCommandedPlaying = isPlaying
            if isPlaying { coordinator.player.play() } else { coordinator.player.pause() }
        }
        if let target = seekRequest, coordinator.lastSeekRequest != target {
            coordinator.lastSeekRequest = target
            // Reset the progress baseline for both forward and backward seeks so
            // the first advancing timestamp after a seek can clear stale buffering UI.
            coordinator.lastReportedSecond = target - 0.5
            coordinator.player.time = VLCTime(int: Int32(max(0, min(target * 1000, Double(Int32.max)))))
        }
    }
    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) {
        coordinator.player.stop()
        coordinator.player.drawable = nil
    }
    final class Coordinator: NSObject, VLCMediaPlayerDelegate {
        let player = VLCMediaPlayer()
        var url: URL
        var headers: [String: String]
        let onStatusChange: (String?) -> Void
        let onProgressChange: (Double, Double) -> Void
        let onEnded: () -> Void
        fileprivate var lastReportedSecond = -10.0
        fileprivate var didReportPlaybackStart = false
        fileprivate var lastCommandedPlaying: Bool?
        fileprivate var lastSeekRequest: Double?
        init(url: URL, headers: [String: String], onStatusChange: @escaping (String?) -> Void, onProgressChange: @escaping (Double, Double) -> Void, onEnded: @escaping () -> Void) {
            self.url = url
            self.headers = headers
            self.onStatusChange = onStatusChange
            self.onProgressChange = onProgressChange
            self.onEnded = onEnded
        }
        func mediaPlayerStateChanged(_ notification: Notification!) {
            let currentState = player.state
            let message: String?
            switch currentState {
            case .opening: message = "正在连接视频源…"
            case .buffering: message = "正在缓冲视频…"
            case .playing: message = nil
            case .error: message = "播放失败：VLC 无法读取该视频地址。"
            case .ended: message = nil
            default: message = "正在加载视频源…"
            }
            DispatchQueue.main.async {
                self.onStatusChange(message)
                if currentState == .ended { self.onEnded() }
            }
        }
        func mediaPlayerTimeChanged(_ notification: Notification!) {
            let position = Double(player.time.intValue) / 1000
            let duration = Double(player.media?.length.intValue ?? 0) / 1000
            guard position.isFinite, position > 0 else { return }

            // VLC may keep reporting .buffering after a seek even though the
            // playback clock is advancing. Real time progress is authoritative:
            // dismiss the spinner on every resumed advance, not only at startup.
            if !didReportPlaybackStart {
                didReportPlaybackStart = true
            }
            if position > lastReportedSecond {
                DispatchQueue.main.async { self.onStatusChange(nil) }
            }

            guard position - lastReportedSecond >= 0.4 else { return }
            lastReportedSecond = position
            DispatchQueue.main.async { self.onProgressChange(position, duration.isFinite ? duration : 0) }
        }
        func makeMedia(url: URL) -> VLCMedia {
            let media = VLCMedia(url: url)
            var options: [String: Any] = [:]
            if let value = headers["Referer"] { options[":http-referrer"] = value }
            if let value = headers["Cookie"] { options[":http-cookie"] = value }
            if !options.isEmpty { media.addOptions(options) }
            return media
        }
    }
}

/// 用 MobileVLCKit 自己的 demuxer + muxer 把 TS 落地成 MP4。
/// AVFoundation 在 iOS 26 上直接打不开这类 TS（loadTracks 就抛 Cannot Open），
/// 而同一个文件 VLC 能播，所以这条路上让 VLC 自己完成解复用和封装。
@MainActor
final class VLCTSRemuxer: NSObject, VLCMediaPlayerDelegate {
    private let player = VLCMediaPlayer()
    private var continuation: CheckedContinuation<URL, Error>?
    private var destination: URL?
    private var finished = false
    private var finalizing = false

    func remux(source: URL, destination: URL, mux: String = "mp4", timeout: TimeInterval = 900) async throws -> URL {
        self.destination = destination
        self.finished = false
        self.finalizing = false
        try? FileManager.default.removeItem(at: destination)
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            Task { @MainActor in
                guard let self, !self.finished else { return }
                self.finish(.failure(NSError(domain: "VLCRemux", code: 3, userInfo: [
                    NSLocalizedDescriptionKey: "VLC 封装超时：\(Int(timeout)) 秒内没有跑完"
                ])))
                self.player.stop()
            }
        }
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            player.delegate = self
            let media = VLCMedia(url: source)
            media.addOption(":sout=#standard{access=file,mux=\(mux),dst=\(destination.path)}")
            media.addOption(":sout-keep")
            media.addOption(":no-video-title-show")
            player.media = media
            player.play()
        }
    }

    func mediaPlayerStateChanged(_ notification: Notification!) {
        guard !finished else { return }
        switch player.state {
        case .ended:
            // mp4 muxer 是在 stop 之后才写 moov 的：立刻读文件会拿到没有索引的半成品，
            // 上面再包一层 AVURLAsset 就是 -11829 FileFailedToParse。这里先等大小稳定。
            guard !finalizing else { return }
            finalizing = true
            player.stop()
            Task { @MainActor in await self.finishAfterSettle() }
        case .error:
            finish(.failure(NSError(domain: "VLCRemux", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "VLC 播不开这个 TS，sout 封装失败"
            ])))
            player.stop()
        default:
            break
        }
    }

    /// 等 mp4 落盘收尾：先等大小稳定，再等到 moov 真的出现。
    /// 大文件（800 MB 级）光 mdat 冲刷就要好几秒，只看大小稳定会抢跑，
    /// 拿到的是没有索引的半成品，外面就是 -11829 FileFailedToParse。
    private func finishAfterSettle() async {
        guard let destination else {
            finish(.failure(NSError(domain: "VLCRemux", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "VLC 封装没有目标路径"
            ])))
            return
        }
        var lastSize: Int64 = -1
        var stableTicks = 0
        var sawMoov = false
        for _ in 0..<200 {                      // 最多等 60 秒
            try? await Task.sleep(nanoseconds: 300_000_000)
            if finished { return }
            let size = ((try? FileManager.default.attributesOfItem(atPath: destination.path)[.size]) as? NSNumber)?.int64Value ?? 0
            if size > 0, size == lastSize { stableTicks += 1 } else { stableTicks = 0 }
            lastSize = size
            if stableTicks >= 4, Self.containsMoov(destination) { sawMoov = true; break }
        }
        guard lastSize > 0 else {
            finish(.failure(NSError(domain: "VLCRemux", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "VLC 没有写出有效文件：sout 模块可能没有编进这个 MobileVLCKit"
            ])))
            return
        }
        guard sawMoov else {
            finish(.failure(NSError(domain: "VLCRemux", code: 5, userInfo: [
                NSLocalizedDescriptionKey: "VLC 写出 \(lastSize) B 但 60 秒内没等到 moov，容器不完整"
            ])))
            return
        }
        finish(.success(destination))
    }

    /// 头部或尾部 8 MB 里出现 moov 就算索引已写完。
    /// VLC 有时把 moov 写在文件头（ftyp 紧跟 moov），只扫尾部会漏判成“容器不完整”。
    private static func containsMoov(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
        guard size > 0 else { return false }
        let window: Int64 = 8 * 1024 * 1024
        var windows: [(offset: UInt64, length: Int64)] = [(0, min(size, window))]
        if size > window { windows.append((UInt64(size - window), window)) }
        for range in windows {
            do {
                try handle.seek(toOffset: range.offset)
                if let chunk = try handle.read(upToCount: Int(range.length)),
                   chunk.range(of: Data("moov".utf8)) != nil {
                    return true
                }
            } catch {
                continue
            }
        }
        return false
    }

    private func finish(_ result: Result<URL, Error>) {
        guard !finished, let continuation else { return }
        finished = true
        self.continuation = nil
        player.delegate = nil
        continuation.resume(with: result)
    }

    deinit { player.stop() }
}
