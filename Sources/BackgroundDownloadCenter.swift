import Foundation

/// 直链下载的统一后台会话。
///
/// App 进后台后系统会给约 30 秒的 beginBackgroundTask 余量，之后进程挂起下载就断了。
/// 换成 background URLSession 以后，下载跑在系统进程里，App 挂起甚至被系统回收都能继续，
/// 完成后再唤醒 App 回调到这里。
///
/// 一个 identifier 在进程内只能有一个 session 实例，所以所有直链任务共用这个单例，
/// 由它把回调按 taskIdentifier 分发回各自的 DirectVideoDownloadManager。
final class BackgroundDownloadCenter: NSObject {
    static let shared = BackgroundDownloadCenter()
    static let sessionIdentifier = "app.giraffe8913.agate4338.direct"

    private var session: URLSession!
    /// 弱引用：管理器归队列所有，会话中心只是帮忙把回调转回去，不该把它吊着不放。
    private final class WeakManager {
        weak var value: DirectVideoDownloadManager?
        init(_ value: DirectVideoDownloadManager) { self.value = value }
    }
    private var managers: [Int: WeakManager] = [:]
    private var pendingEventsCompletionHandler: (() -> Void)?
    private let lock = NSLock()

    private override init() {
        super.init()
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        // 不等系统挑时间，点了下载就下。
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        configuration.timeoutIntervalForRequest = 180
        configuration.timeoutIntervalForResource = 60 * 60 * 12
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    var underlyingSession: URLSession { session }

    func makeTask(for request: URLRequest, taskID: UUID) -> URLSessionDownloadTask {
        let task = session.downloadTask(with: request)
        // 用队列里的稳定 id 做标记：App 重启后靠它把任务认回队列条目。
        task.taskDescription = taskID.uuidString
        return task
    }

    func attach(_ manager: DirectVideoDownloadManager, to task: URLSessionDownloadTask) {
        lock.lock()
        managers[task.taskIdentifier] = WeakManager(manager)
        lock.unlock()
    }

    func detach(_ manager: DirectVideoDownloadManager) {
        lock.lock()
        managers = managers.filter { $0.value.value !== manager }
        lock.unlock()
    }

    func runningTasks(_ handler: @escaping ([URLSessionDownloadTask]) -> Void) {
        session.getAllTasks { tasks in
            handler(tasks.compactMap { $0 as? URLSessionDownloadTask })
        }
    }

    func handleEvents(completionHandler: @escaping () -> Void) {
        lock.lock()
        pendingEventsCompletionHandler = completionHandler
        lock.unlock()
    }

    private func manager(for task: URLSessionTask) -> DirectVideoDownloadManager? {
        lock.lock()
        defer { lock.unlock() }
        return managers[task.taskIdentifier]?.value
    }

    private func releaseManager(for task: URLSessionTask) {
        lock.lock()
        managers.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
    }

    /// 没有 manager 认领的完成文件（App 被杀后系统替我们下完的）。
    /// 必须在委托返回前搬走，否则系统会把临时文件删掉。
    private static func stashOrphan(_ location: URL, task: URLSessionDownloadTask) {
        let response = task.response
        let rawName = response?.suggestedFilename
            ?? task.originalRequest?.url?.lastPathComponent
            ?? "download.bin"
        let name = safeFileName(inferringExtensionIfNeeded(name: rawName, response: response))
        let folder = DownloadQueueStore.orphanDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let destination = folder.appendingPathComponent(name)
            try FileManager.default.moveItem(at: location, to: destination)
            if let source = task.originalRequest?.url?.absoluteString {
                DownloadQueueStore.appendOrphan(OrphanCompletion(
                    sourceURL: source,
                    filePath: destination.path,
                    fileName: name,
                    finishedAt: Date().timeIntervalSince1970
                ))
            }
            Task { @MainActor in
                AppDiagnostics.shared.log("DOWNLOAD", "后台会话完成但队列条目已不在，已暂存待认领 文件=\(name)")
            }
        } catch {
            let message = error.localizedDescription
            Task { @MainActor in
                AppDiagnostics.shared.log("DOWNLOAD", "后台会话完成文件暂存失败：\(message)")
            }
        }
    }

    private static func inferringExtensionIfNeeded(name: String, response: URLResponse?) -> String {
        guard URL(fileURLWithPath: name).pathExtension.isEmpty else { return name }
        let mime = (response?.mimeType ?? "").lowercased()
            .split(separator: ";", maxSplits: 1).first.map(String.init) ?? ""
        let ext: String
        switch mime {
        case "video/mp4": ext = "mp4"
        case "video/webm": ext = "webm"
        case "video/quicktime": ext = "mov"
        case "video/x-matroska": ext = "mkv"
        case "video/x-msvideo": ext = "avi"
        case "audio/mpeg": ext = "mp3"
        case "audio/mp4": ext = "m4a"
        case "application/zip": ext = "zip"
        case "application/pdf": ext = "pdf"
        default: ext = "bin"
        }
        return name + "." + ext
    }

    private static func safeFileName(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " ._-()"))
        let cleaned = String(value.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "download.bin" : cleaned
    }
}

extension BackgroundDownloadCenter: URLSessionDownloadDelegate {
    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        manager(for: downloadTask)?.receiveBackgroundProgress(
            totalBytesWritten: totalBytesWritten,
            totalBytesExpectedToWrite: totalBytesExpectedToWrite
        )
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let manager = manager(for: downloadTask) {
            manager.receiveBackgroundFile(at: location, task: downloadTask)
        } else {
            Self.stashOrphan(location, task: downloadTask)
        }
        releaseManager(for: downloadTask)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let downloadTask = task as? URLSessionDownloadTask else { return }
        if let error, let manager = manager(for: downloadTask) {
            manager.receiveBackgroundError(error.localizedDescription)
            releaseManager(for: downloadTask)
            return
        }
        // 取消 / 成功都会走到这里，成功路径已经由 didFinishDownloadingTo 处理过了。
        releaseManager(for: downloadTask)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        lock.lock()
        let handler = pendingEventsCompletionHandler
        pendingEventsCompletionHandler = nil
        lock.unlock()
        handler?()
    }
}
