import SwiftUI

/// 播放器屏幕方向模式（AVPlayer / VLC 两种内核共用）。
enum PlayerOrientationMode {
    case portrait, landscape, automatic
}

/// 播放器底部控制层：时间 + 细进度条 + 一行图标，不加任何底板，
/// 全部直接压画面（参考设计：底部只有时间和一颗播放键，其余靠留白）。
/// AVPlayer 和 VLC 两条路径共用这一套，改样式只改这里。
struct PlayerControlBar: View {
    let isPlaying: Bool
    let position: Double
    let duration: Double
    /// 左下角那行编码信息，取不到就传 nil（VLC 路径没有）。
    let infoLine: String?
    let canPrev: Bool
    let canNext: Bool
    let hasEpisodes: Bool
    /// 已缓冲/已缓存的时间段，进度条上画成浅色底条（VLC 路径传空）。
    var bufferedRanges: [ClosedRange<Double>] = []

    let onTogglePlay: () -> Void
    let onPrev: () -> Void
    let onNext: () -> Void
    /// 拖完进度条松手时回调，单位秒。
    let onSeek: (Double) -> Void
    let onLock: () -> Void
    let onShowEpisodes: () -> Void

    @State private var isScrubbing = false
    @State private var scrubValue: Double = 0

    private var safeDuration: Double {
        duration.isFinite && duration > 0 ? duration : 0
    }

    private var shownPosition: Double {
        isScrubbing ? scrubValue : position
    }

    private var progress: Double {
        guard safeDuration > 0 else { return 0 }
        return min(max(shownPosition / safeDuration, 0), 1)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let infoLine, !infoLine.isEmpty {
                Text(infoLine)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.42))
                    .lineLimit(1)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 2)
            }

            HStack(spacing: 12) {
                Text(clock(shownPosition))
                scrubber
                Text(clock(safeDuration))
            }
            .font(.system(size: 13, weight: .semibold, design: .rounded).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 20)

            HStack(spacing: 0) {
                Button(action: onLock) {
                    Image(systemName: "lock.open")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("锁定控制")

                Spacer(minLength: 0)

                if canPrev {
                    Button(action: onPrev) {
                        Image(systemName: "backward.end.fill")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 52, height: 52)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("上一集")
                }

                Button(action: onTogglePlay) {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 34, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(width: 64, height: 56)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isPlaying ? "暂停" : "播放")

                if canNext {
                    Button(action: onNext) {
                        Image(systemName: "forward.end.fill")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 52, height: 52)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("下一集")
                }

                Spacer(minLength: 0)

                Button(action: onShowEpisodes) {
                    Image(systemName: "list.bullet")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(hasEpisodes ? Color.white : Color.white.opacity(0.35))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!hasEpisodes)
                .accessibilityLabel("选集")
            }
            .padding(.horizontal, 12)
        }
        .shadow(color: .black.opacity(0.45), radius: 7, x: 0, y: 1)
    }

    // MARK: - 进度条

    private var scrubber: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            let trackHeight: CGFloat = 3
            let knob: CGFloat = isScrubbing ? 15 : 7
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(.white.opacity(0.30))
                    .frame(height: trackHeight)
                // 已缓冲段：像别的播放器那样，能拖到哪儿一眼可见。
                ForEach(Array(bufferedRanges.enumerated()), id: \.offset) { _, range in
                    if safeDuration > 0 {
                        let start = min(max(range.lowerBound, 0), safeDuration)
                        let end = min(max(range.upperBound, 0), safeDuration)
                        if end > start {
                            Capsule()
                                .fill(.white.opacity(0.55))
                                .frame(
                                    width: max(2, width * CGFloat((end - start) / safeDuration)),
                                    height: trackHeight + 2
                                )
                                .offset(x: width * CGFloat(start / safeDuration))
                        }
                    }
                }
                Capsule()
                    .fill(.white)
                    .frame(width: max(trackHeight, width * progress), height: trackHeight)
                Circle()
                    .fill(.white)
                    .frame(width: knob, height: knob)
                    .offset(x: min(max(0, width * progress - knob / 2), width - knob))
            }
            .frame(height: 24)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard safeDuration > 0 else { return }
                        let ratio = min(max(value.location.x / width, 0), 1)
                        if !isScrubbing {
                            withAnimation(.easeOut(duration: 0.12)) { isScrubbing = true }
                        }
                        // 拖动中只走本地预览，松手才 seek，避免一路解复用把画面拖卡。
                        scrubValue = ratio * safeDuration
                    }
                    .onEnded { value in
                        guard safeDuration > 0 else { return }
                        let ratio = min(max(value.location.x / width, 0), 1)
                        onSeek(ratio * safeDuration)
                        withAnimation(.easeOut(duration: 0.12)) { isScrubbing = false }
                    }
            )
        }
        .frame(height: 24)
    }

    private func clock(_ value: Double) -> String {
        guard value.isFinite, value >= 0 else { return "00:00" }
        let total = Int(value.rounded())
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
            : String(format: "%02d:%02d", minutes, seconds)
    }
}
