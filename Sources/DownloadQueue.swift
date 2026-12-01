import Foundation
import SwiftUI
import Combine
import UserNotifications
import UIKit

enum DownloadFileCategory: String, CaseIterable, Identifiable {
    case all = "全部"
    case video = "视频"
    case apps = "应用"
    case audio = "音频"
    case archives = "压缩包"
    case documents = "文档"
    case other = "其他"

    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .video: return "film"
        case .apps: return "app"
        case .audio: return "music.note"
        case .archives: return "archivebox"
        case .documents: return "doc.text"
        case .other: return "doc"
        }
    }

    static func classify(_ url: URL) -> DownloadFileCategory {
        switch url.pathExtension.lowercased() {
        case "mp4", "m4v", "mov", "webm", "mkv", "avi", "ts", "m3u8": return .video
        case "apk", "ipa", "app", "xapk": return .apps
        case "mp3", "m4a", "aac", "wav", "flac", "ogg", "opus", "aiff": return .audio
        case "zip", "rar", "7z", "tar", "gz", "bz2", "xz": return .archives
        case "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "rtf", "md", "csv", "pages", "numbers", "key": return .documents
        default: return .other
        }
    }

    func includes(_ url: URL) -> Bool {
        self == .all || self == Self.classify(url)
    }
}

enum DownloadQueueState: String {
    case queued = "排队中"
    case downloading = "下载中"
    case paused = "已暂停"
    case completed = "已完成"
    case failed = "失败"
    case cancelled = "已取消"
}

enum DownloadQueueKind {
    case hls(URL, [HTTPCookie], String?, Bool)
    case direct(URL, [HTTPCookie], URL?, String?)

    var sourceURL: URL {
        switch self {
        case .hls(let url, _, _, _): return url
        case .direct(let url, _, _, _): return url
        }
    }

    var title: String {
        if case .hls(_, _, let customName, _) = self, let customName, !customName.isEmpty { return customName }
        if case .direct(_, _, _, let customName) = self, let customName, !customName.isEmpty { return customName }
        let name = sourceURL.lastPathComponent
        return name.isEmpty ? (sourceURL.host ?? "文件下载") : name
    }
}

@MainActor
final class DownloadQueueItem: ObservableObject, Identifiable {
    let id = UUID()
    var kind: DownloadQueueKind
    let hlsManager: HLSDownloadManager?
    let directManager: DirectVideoDownloadManager?

    @Published var state: DownloadQueueState = .queued
    @Published var progress = 0.0
    @Published var status = "等待开始"
    @Published var outputURL: URL?
    @Published var errorMessage: String?
    @Published var conversionWarning: String?
    /// 仅 HLS 任务有效：来自它自己的下载器，不会和别的任务混在一起。
    @Published var transferSpeed: Double = 0
    @Published var remainingSeconds: Double?

    var runner: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()

    init(kind: DownloadQueueKind) {
        self.kind = kind
        switch kind {
        case .hls(_, _, _, _):
            let manager = HLSDownloadManager()
            hlsManager = manager
            directManager = nil
            manager.$progress.receive(on: DispatchQueue.main).sink { [weak self] in
                guard self?.state == .downloading else { return }
                self?.progress = $0
            }.store(in: &cancellables)
            manager.$status.receive(on: DispatchQueue.main).sink { [weak self] in
                guard self?.state == .downloading else { return }
                self?.status = $0
            }.store(in: &cancellables)
            manager.$conversionWarning.receive(on: DispatchQueue.main).sink { [weak self] in
                self?.conversionWarning = $0
            }.store(in: &cancellables)
            manager.$transferSpeed.receive(on: DispatchQueue.main).sink { [weak self] in
                self?.transferSpeed = $0
            }.store(in: &cancellables)
            manager.$estimatedRemainingSeconds.receive(on: DispatchQueue.main).sink { [weak self] in
                self?.remainingSeconds = $0
            }.store(in: &cancellables)
        case .direct(_, _, _, _):
            let manager = DirectVideoDownloadManager()
            hlsManager = nil
            directManager = manager
            manager.$progress.receive(on: DispatchQueue.main).sink { [weak self] in
                guard self?.state == .downloading else { return }
                self?.progress = $0
            }.store(in: &cancellables)
            manager.$status.receive(on: DispatchQueue.main).sink { [weak self] in
                guard self?.state == .downloading else { return }
                self?.status = $0
            }.store(in: &cancellables)
        }
    }

    var sourceURL: URL { kind.sourceURL }
    var title: String { kind.title }
    var fileCategory: DownloadFileCategory {
        if case .hls = kind { return .video }
        return DownloadFileCategory.classify(outputURL ?? sourceURL)
    }
}

@MainActor
final class DownloadQueueManager: ObservableObject {
    @Published private(set) var items: [DownloadQueueItem] = []
    private var activeIDs = Set<UUID>()
    private var activeURLs = Set<String>()
    private let maximumConcurrent = 3
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var backgroundExpired = false
    var onCompleted: ((URL, URL?) -> Void)?

    var activeCount: Int { activeIDs.count }
    var queuedCount: Int { items.filter { $0.state == .queued }.count }

    /// 入队时就把重名处理掉：同名任务或同名文件已存在时补「(1)」「(2)」。
    /// 队列里一眼就能看出这是第几份，不用等下载完去文件列表里发现多出来一个。
    func proposedFileName(_ requested: String) -> String {
        let trimmed = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return requested }
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let pathURL = URL(fileURLWithPath: trimmed)
        let ext = pathURL.pathExtension
        let stem = pathURL.deletingPathExtension().lastPathComponent

        func isTaken(_ candidate: String) -> Bool {
            let conflict = items.contains { item in
                guard item.state != .cancelled, item.title == candidate else { return false }
                // 已完成且文件已被删掉的名字可以继续用
                if item.state == .completed, let output = item.outputURL,
                   !FileManager.default.fileExists(atPath: output.path) {
                    return false
                }
                return true
            }
            if conflict { return true }
            return FileManager.default.fileExists(atPath: documents.appendingPathComponent(candidate).path)
        }

        guard isTaken(trimmed) else { return trimmed }

        // 名字本身已经带「(n)」且被占了，就接着往后数：X (1).zip → X (2).zip，
        // 不要叠成 X (1) (1).zip。
        var baseStem = stem
        var index = 1
        if stem.hasSuffix(")"), let open = stem.lastIndex(of: "("),
           let existing = Int(stem[stem.index(after: open)..<stem.index(before: stem.endIndex)]) {
            let prefix = String(stem[..<open]).trimmingCharacters(in: .whitespaces)
            if !prefix.isEmpty {
                baseStem = prefix
                index = existing + 1
            }
        }
        while index < 1000 {
            let candidate = ext.isEmpty ? "\(baseStem) (\(index))" : "\(baseStem) (\(index)).\(ext)"
            if !isTaken(candidate) { return candidate }
            index += 1
        }
        return trimmed
    }

    @discardableResult
    func enqueueHLS(_ url: URL, cookies: [HTTPCookie] = [], fileName: String? = nil, stripMarkedAds: Bool = true) -> DownloadQueueItem {
        if let existing = items.first(where: { $0.sourceURL == url && [.queued, .downloading, .paused].contains($0.state) }) {
            if existing.state == .queued, let fileName, !fileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                switch existing.kind {
                case .hls:
                    existing.kind = .hls(url, cookies, fileName, stripMarkedAds)
                case .direct(_, let existingCookies, let existingReferrer, _):
                    existing.kind = .direct(url, existingCookies, existingReferrer, fileName)
                }
            }
            return existing
        }
        let item = DownloadQueueItem(kind: .hls(url, cookies, fileName.map { proposedFileName($0) }, stripMarkedAds))
        items.insert(item, at: 0)
        pump()
        return item
    }

    @discardableResult
    func enqueueDirect(_ url: URL, cookies: [HTTPCookie] = [], referrer: URL? = nil, fileName: String? = nil) -> DownloadQueueItem {
        if let existing = items.first(where: { $0.sourceURL == url && [.queued, .downloading, .paused].contains($0.state) }) {
            if existing.state == .queued, let fileName, !fileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                switch existing.kind {
                case .hls(_, let existingCookies, _, let existingStripMarkedAds):
                    existing.kind = .hls(url, existingCookies, fileName, existingStripMarkedAds)
                case .direct:
                    existing.kind = .direct(url, cookies, referrer, fileName)
                }
            }
            return existing
        }
        let item = DownloadQueueItem(kind: .direct(url, cookies, referrer, fileName.map { proposedFileName($0) }))
        items.insert(item, at: 0)
        pump()
        return item
    }

    func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    func applicationDidBecomeActive() {
        backgroundExpired = false
        for item in items where item.state == .paused && item.status == "系统后台时间到期，已暂停" {
            item.state = .queued
        }
        pump()
    }

    func pause(_ item: DownloadQueueItem) {
        guard item.state == .downloading else { return }
        item.state = .paused
        item.status = "已暂停"
        if let direct = item.directManager {
            direct.pause()
            activeIDs.remove(item.id)
            activeURLs.remove(item.sourceURL.absoluteString)
            finishBackgroundTaskIfIdle()
            pump()
        } else {
            item.runner?.cancel()
        }
    }

    func resume(_ item: DownloadQueueItem) {
        guard item.state == .paused else { return }
        item.state = .queued
        item.status = "等待继续"
        pump()
    }

    func cancel(_ item: DownloadQueueItem) {
        guard item.state == .downloading || item.state == .queued || item.state == .paused else { return }
        let wasDownloading = item.state == .downloading
        item.state = .cancelled
        item.runner?.cancel()
        item.directManager?.cancel()
        if item.directManager != nil || !wasDownloading {
            activeIDs.remove(item.id)
            activeURLs.remove(item.sourceURL.absoluteString)
        }
        item.status = "已取消"
        finishBackgroundTaskIfIdle()
        pump()
    }

    func retry(_ item: DownloadQueueItem) {
        guard item.state == .failed || item.state == .cancelled else { return }
        item.errorMessage = nil
        // 进度保留：续跑会立刻把已完成的分片算回去，先清 0 会闪一下再跳回来。
        item.state = .queued
        item.status = "等待重试"
        pump()
    }

    func remove(_ item: DownloadQueueItem) {
        if item.state == .downloading || item.state == .queued || item.state == .paused {
            cancel(item)
        }
        items.removeAll { $0.id == item.id }
    }

    func clearFinished() {
        items.removeAll { $0.state == .completed || $0.state == .failed || $0.state == .cancelled }
    }

    private func pump() {
        guard !backgroundExpired else { return }
        while activeIDs.count < maximumConcurrent,
              let next = items.reversed().first(where: { $0.state == .queued && !activeIDs.contains($0.id) && !activeURLs.contains($0.sourceURL.absoluteString) }) {
            start(next)
        }
        objectWillChange.send()
    }

    private func start(_ item: DownloadQueueItem) {
        beginBackgroundTaskIfNeeded()
        guard activeIDs.insert(item.id).inserted else { return }
        activeURLs.insert(item.sourceURL.absoluteString)
        item.state = .downloading
        item.errorMessage = nil

        if let hls = item.hlsManager, case .hls(let url, let cookies, let fileName, let stripMarkedAds) = item.kind {
            item.runner = Task { [weak self, weak item] in
                guard let item else { return }
                do {
                    let output = try await hls.start(url: url, cookies: cookies, fileName: fileName, stripMarkedAds: stripMarkedAds)
                    self?.finish(item, output: output)
                } catch {
                    if error is CancellationError || Task.isCancelled {
                        self?.activeIDs.remove(item.id)
                        self?.activeURLs.remove(item.sourceURL.absoluteString)
                        if item.state == .paused && self?.backgroundExpired != true { item.status = "已暂停" }
                        self?.finishBackgroundTaskIfIdle()
                        self?.pump()
                    } else {
                        self?.finishWithError(item, error: error)
                    }
                }
            }
        } else if let direct = item.directManager, case .direct(let url, let cookies, let referrer, let fileName) = item.kind {
            direct.onCompletion = { [weak self, weak item] result in
                Task { @MainActor in
                    guard let self, let item else { return }
                    switch result {
                    case .success(let output): self.finish(item, output: output)
                    case .failure(let error): self.finishWithError(item, error: error)
                    }
                }
            }
            if direct.isPaused {
                direct.resume()
            } else {
                direct.start(url: url, cookies: cookies, referrer: referrer, fileName: fileName)
            }
        }
    }

    private func finish(_ item: DownloadQueueItem, output: URL) {
        activeIDs.remove(item.id)
        activeURLs.remove(item.sourceURL.absoluteString)
        item.outputURL = output
        item.progress = 1
        item.state = .completed
        item.status = item.hlsManager?.status ?? "下载完成"
        onCompleted?(output, item.sourceURL)
        notifyCompletion(item.title)
        finishBackgroundTaskIfIdle()
        pump()
    }

    private func finishWithError(_ item: DownloadQueueItem, error: Error) {
        activeIDs.remove(item.id)
        activeURLs.remove(item.sourceURL.absoluteString)
        if item.state != .paused && item.state != .cancelled {
            item.state = .failed
            item.errorMessage = error.localizedDescription
            item.status = "下载失败：\(error.localizedDescription)"
        }
        finishBackgroundTaskIfIdle()
        pump()
    }

    private func beginBackgroundTaskIfNeeded() {
        guard backgroundTaskID == .invalid else { return }
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "VideoDownloads") { [weak self] in
            Task { @MainActor in self?.expireBackgroundExecution() }
        }
    }

    private func finishBackgroundTaskIfIdle() {
        guard activeIDs.isEmpty, backgroundTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTaskID)
        backgroundTaskID = .invalid
    }

    private func expireBackgroundExecution() {
        backgroundExpired = true
        for item in items where item.state == .downloading {
            item.state = .paused
            item.status = "系统后台时间到期，已暂停"
            item.runner?.cancel()
            if let direct = item.directManager {
                direct.pause()
            }
            // 不管挂的是哪种下载器，都要把占位放开；以前只有直链分支释放，
            // HLS 的 id 会一直挂在 activeIDs 里，回前台后 pump() 认为它还在跑，
            // 队列就永久卡在“排队中”。
            activeIDs.remove(item.id)
            activeURLs.remove(item.sourceURL.absoluteString)
        }
        if backgroundTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTaskID)
            backgroundTaskID = .invalid
        }
        objectWillChange.send()
    }

    private func notifyCompletion(_ title: String) {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.title = "下载完成"
            content.body = title
            let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            UNUserNotificationCenter.current().add(request)
        }
    }
}

struct DownloadQueueRow: View {
    @ObservedObject var item: DownloadQueueItem
    let onPause: () -> Void
    let onResume: () -> Void
    let onCancel: () -> Void
    let onRetry: () -> Void
    let onRemove: () -> Void

    private var speedText: String {
        let bytes = item.transferSpeed
        if bytes >= 1024 * 1024 * 1024 { return String(format: "%.1f GB/s", bytes / 1024 / 1024 / 1024) }
        if bytes >= 1024 * 1024 { return String(format: "%.1f MB/s", bytes / 1024 / 1024) }
        if bytes >= 1024 { return String(format: "%.0f KB/s", bytes / 1024) }
        return String(format: "%.0f B/s", bytes)
    }

    private var etaText: String {
        guard let seconds = item.remainingSeconds, seconds.isFinite, seconds > 0 else { return "" }
        let total = Int(seconds.rounded())
        if total >= 3600 {
            return String(format: "剩余 %d 小时 %d 分", total / 3600, (total % 3600) / 60)
        }
        if total >= 60 {
            return String(format: "剩余 %d 分 %d 秒", total / 60, total % 60)
        }
        return String(format: "剩余 %d 秒", total)
    }

    /// 和「已下载」共用一套外观：分类色图标 + 两行标题 + 状态。
    private var stateColor: Color {
        switch item.state {
        case .completed: return .green
        case .failed: return .red
        case .cancelled: return .gray
        case .paused: return .orange
        default: return .blue
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .top, spacing: 12) {
                FileTypeIcon(fileName: item.title)
                    .frame(width: 50, height: 50)

                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    HStack(spacing: 6) {
                        Text(item.fileCategory.rawValue)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(item.fileCategory.accent)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(
                                item.fileCategory.accent.opacity(0.14),
                                in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                            )
                        Text(item.status)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    if item.state == .downloading || item.state == .paused {
                        ProgressView(value: item.progress)
                            .tint(stateColor)
                        HStack(spacing: 6) {
                            Text(item.progress, format: .percent.precision(.fractionLength(0)))
                            if item.state == .downloading, item.transferSpeed > 0 {
                                Text(speedText)
                                if !etaText.isEmpty {
                                    Text(etaText)
                                }
                            }
                        }
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(item.state.rawValue)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(stateColor)
            }

            if let warning = item.conversionWarning {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .contextMenu {
                        Button {
                            UIPasteboard.general.string = warning
                        } label: {
                            Label("复制错误信息", systemImage: "doc.on.doc")
                        }
                    }
            }

            HStack(spacing: 14) {
                if item.state == .downloading {
                    Button(action: onPause) { Label("暂停", systemImage: "pause.fill") }
                    Button(action: onCancel) { Label("取消", systemImage: "xmark") }.foregroundStyle(.red)
                } else if item.state == .paused {
                    Button(action: onResume) { Label("继续", systemImage: "play.fill") }
                    Button(action: onCancel) { Label("取消", systemImage: "xmark") }.foregroundStyle(.red)
                } else if item.state == .failed || item.state == .cancelled {
                    Button(action: onRetry) { Label("重试", systemImage: "arrow.clockwise") }
                    Button(action: onRemove) { Label("移除", systemImage: "trash") }.foregroundStyle(.red)
                } else if item.state == .completed {
                    if let output = item.outputURL {
                        ShareLink(item: output) { Label("分享", systemImage: "square.and.arrow.up") }
                    }
                    Button(action: onRemove) { Label("移除记录", systemImage: "trash") }.foregroundStyle(.red)
                } else {
                    Button(action: onCancel) { Label("取消排队", systemImage: "xmark") }.foregroundStyle(.red)
                }
                Spacer(minLength: 0)
            }
            .font(.caption)
            .buttonStyle(.plain)
        }
        .padding(.vertical, 11)
        .padding(.horizontal, 12)
        .contentShape(Rectangle())
        .contextMenu {
            Button {
                UIPasteboard.general.string = item.sourceURL.absoluteString
            } label: {
                Label("复制源地址", systemImage: "link")
            }
            Button {
                UIPasteboard.general.string = item.title
            } label: {
                Label("复制文件名", systemImage: "doc.on.doc")
            }
        }
    }
}
