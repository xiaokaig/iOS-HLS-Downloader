import Foundation
import Combine

struct BrowserBookmark: Identifiable, Codable, Equatable {
    var id = UUID()
    var title: String
    var url: String
    var createdAt = Date()
    /// 旧数据没有这个字段，解码时给 nil，自动归到「未分类」。
    var folderID: UUID? = nil
}

struct BrowserBookmarkFolder: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var createdAt = Date()
}

struct BrowsingHistoryEntry: Identifiable, Codable, Equatable {
    var id = UUID()
    var title: String
    var url: String
    var visitedAt = Date()
}

struct DownloadHistoryEntry: Identifiable, Codable, Equatable {
    var id = UUID()
    var fileName: String
    var fileURL: String
    var sourceURL: String?
    var completedAt = Date()
}

@MainActor
final class BrowserLibraryStore: ObservableObject {
    @Published private(set) var bookmarks: [BrowserBookmark] = []
    @Published private(set) var bookmarkFolders: [BrowserBookmarkFolder] = []
    @Published private(set) var browsingHistory: [BrowsingHistoryEntry] = []
    @Published private(set) var history: [DownloadHistoryEntry] = []

    private let bookmarksKey = "browserBookmarks.v1"
    private let bookmarkFoldersKey = "browserBookmarkFolders.v1"
    private let browsingHistoryKey = "browsingHistory.v1"
    private let historyKey = "downloadHistory.v1"

    init() {
        bookmarks = Self.load([BrowserBookmark].self, key: bookmarksKey, defaultValue: [])
        bookmarkFolders = Self.load([BrowserBookmarkFolder].self, key: bookmarkFoldersKey, defaultValue: [])
        browsingHistory = Self.load([BrowsingHistoryEntry].self, key: browsingHistoryKey, defaultValue: [])
        history = Self.load([DownloadHistoryEntry].self, key: historyKey, defaultValue: [])
    }

    func recordVisit(url: URL, title: String) {
        let value = url.absoluteString
        if let first = browsingHistory.first, first.url == value,
           Date().timeIntervalSince(first.visitedAt) < 3 {
            return
        }
        browsingHistory.insert(BrowsingHistoryEntry(title: title, url: value), at: 0)
        if browsingHistory.count > 500 { browsingHistory = Array(browsingHistory.prefix(500)) }
        persist(browsingHistory, key: browsingHistoryKey)
    }

    func removeBrowsingVisit(_ id: UUID) {
        browsingHistory.removeAll { $0.id == id }
        persist(browsingHistory, key: browsingHistoryKey)
    }

    func clearBrowsingHistory() {
        browsingHistory.removeAll()
        persist(browsingHistory, key: browsingHistoryKey)
    }

    func isBookmarked(_ url: URL) -> Bool {
        bookmarks.contains { $0.url == url.absoluteString }
    }

    func addBookmark(url: URL, title: String, folderID: UUID? = nil) {
        if let index = bookmarks.firstIndex(where: { $0.url == url.absoluteString }) {
            bookmarks[index].title = title
            if let folderID { bookmarks[index].folderID = folderID }
        } else {
            bookmarks.insert(
                BrowserBookmark(title: title, url: url.absoluteString, folderID: folderID),
                at: 0
            )
        }
        persist(bookmarks, key: bookmarksKey)
    }

    // MARK: - 文件夹

    @discardableResult
    func createFolder(name: String) -> BrowserBookmarkFolder {
        let folder = BrowserBookmarkFolder(name: name)
        bookmarkFolders.append(folder)
        persist(bookmarkFolders, key: bookmarkFoldersKey)
        return folder
    }

    func renameFolder(_ id: UUID, to name: String) {
        guard let index = bookmarkFolders.firstIndex(where: { $0.id == id }) else { return }
        bookmarkFolders[index].name = name
        persist(bookmarkFolders, key: bookmarkFoldersKey)
    }

    /// 删文件夹不删书签，里面的书签退回「未分类」。
    func deleteFolder(_ id: UUID) {
        bookmarkFolders.removeAll { $0.id == id }
        persist(bookmarkFolders, key: bookmarkFoldersKey)
        var touched = false
        for index in bookmarks.indices where bookmarks[index].folderID == id {
            bookmarks[index].folderID = nil
            touched = true
        }
        if touched { persist(bookmarks, key: bookmarksKey) }
    }

    func moveBookmark(_ id: UUID, to folderID: UUID?) {
        guard let index = bookmarks.firstIndex(where: { $0.id == id }) else { return }
        bookmarks[index].folderID = folderID
        persist(bookmarks, key: bookmarksKey)
    }

    /// 导入书签：按 URL 去重，文件夹按名字复用，没有就新建。
    func importBookmarks(_ items: [(title: String, url: String, folder: String?)]) -> (added: Int, skipped: Int, folders: Int) {
        var existingURLs = Set(bookmarks.map { $0.url })
        var folderIDsByName: [String: UUID] = [:]
        for folder in bookmarkFolders { folderIDsByName[folder.name] = folder.id }
        var added = 0
        var skipped = 0
        var createdFolders = 0
        var imported: [BrowserBookmark] = []
        for item in items {
            let trimmedURL = item.url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedURL.isEmpty, URL(string: trimmedURL) != nil else { skipped += 1; continue }
            guard !existingURLs.contains(trimmedURL) else { skipped += 1; continue }
            existingURLs.insert(trimmedURL)
            var folderID: UUID?
            if let name = item.folder?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                if let existing = folderIDsByName[name] {
                    folderID = existing
                } else {
                    let folder = BrowserBookmarkFolder(name: name)
                    bookmarkFolders.append(folder)
                    folderIDsByName[name] = folder.id
                    folderID = folder.id
                    createdFolders += 1
                }
            }
            imported.append(
                BrowserBookmark(
                    title: item.title.isEmpty ? trimmedURL : item.title,
                    url: trimmedURL,
                    folderID: folderID
                )
            )
            added += 1
        }
        if !imported.isEmpty {
            bookmarks.insert(contentsOf: imported, at: 0)
            persist(bookmarks, key: bookmarksKey)
        }
        if createdFolders > 0 { persist(bookmarkFolders, key: bookmarkFoldersKey) }
        return (added, skipped, createdFolders)
    }

    func removeBookmark(_ id: UUID) {
        bookmarks.removeAll { $0.id == id }
        persist(bookmarks, key: bookmarksKey)
    }

    func recordDownload(fileURL: URL, sourceURL: URL?) {
        let path = fileURL.absoluteString
        history.removeAll { $0.fileURL == path }
        history.insert(
            DownloadHistoryEntry(
                fileName: fileURL.lastPathComponent,
                fileURL: path,
                sourceURL: sourceURL?.absoluteString
            ),
            at: 0
        )
        if history.count > 200 { history = Array(history.prefix(200)) }
        persist(history, key: historyKey)
    }

    func removeHistory(_ id: UUID) {
        history.removeAll { $0.id == id }
        persist(history, key: historyKey)
    }

    func reconcileDownloadHistory(existingFileURLs: Set<String>) {
        let reconciled = history.filter { existingFileURLs.contains($0.fileURL) }
        guard reconciled.count != history.count else { return }
        history = reconciled
        persist(history, key: historyKey)
    }

    private static func load<T: Decodable>(_ type: T.Type, key: String, defaultValue: T) -> T {
        guard let data = UserDefaults.standard.data(forKey: key),
              let value = try? JSONDecoder().decode(type, from: data) else { return defaultValue }
        return value
    }

    private func persist<T: Encodable>(_ value: T, key: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}

final class DirectVideoDownloadManager: NSObject, ObservableObject, URLSessionDownloadDelegate {
    @Published private(set) var progress: Double = 0
    @Published private(set) var status = "等待下载"
    @Published private(set) var outputURL: URL?
    @Published private(set) var isDownloading = false
    @Published private(set) var isPaused = false
    var onCompletion: ((Result<URL, Error>) -> Void)?

    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var preferredFileName: String?
    /// 后台会话任务的稳定标记，和队列条目 id 一致，App 重启后靠它把任务认回来。
    private var backgroundTaskID: UUID?
    /// 这个任务是不是跑在系统后台会话里：是的话本地后台时间到期也不该暂停它。
    var usesBackgroundSession: Bool { backgroundTaskID != nil }

    func start(url: URL, cookies: [HTTPCookie], referrer: URL?, fileName: String? = nil, taskID: UUID = UUID()) {
        guard !isDownloading else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 180
        if let host = url.host?.lowercased() {
            let matching = cookies.filter { cookie in
                let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                let domainMatches = host == domain || host.hasSuffix("." + domain)
                let pathMatches = url.path.hasPrefix(cookie.path)
                let secureMatches = !cookie.isSecure || url.scheme?.lowercased() == "https"
                return domainMatches && pathMatches && secureMatches
            }
            for (name, value) in HTTPCookie.requestHeaderFields(with: matching) {
                request.setValue(value, forHTTPHeaderField: name)
            }
        }
        if let referrer { request.setValue(referrer.absoluteString, forHTTPHeaderField: "Referer") }

        preferredFileName = fileName
        progress = 0
        outputURL = nil
        isDownloading = true
        isPaused = false

        // https 走系统后台会话：App 挂起甚至被系统回收，下载仍在系统进程里继续。
        // http 的后台会话不可靠（ATS 默认也拦），继续用前台会话 + 30 秒兜底。
        if url.scheme?.lowercased() == "https" {
            status = "正在下载文件（后台会话）…"
            let newTask = BackgroundDownloadCenter.shared.makeTask(for: request, taskID: taskID)
            backgroundTaskID = taskID
            BackgroundDownloadCenter.shared.attach(self, to: newTask)
            task = newTask
            newTask.resume()
        } else {
            status = "正在下载文件…"
            let newSession = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
            session = newSession
            let newTask = newSession.downloadTask(with: request)
            task = newTask
            newTask.resume()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        DispatchQueue.main.async {
            if totalBytesExpectedToWrite > 0 {
                self.progress = min(1, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
                self.status = "正在下载文件…"
            } else {
                self.status = "正在下载（服务器未提供总大小）…"
            }
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let response = downloadTask.response as? HTTPURLResponse,
              (200..<300).contains(response.statusCode) else {
            let code = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? -1
            finishWithError("服务器返回 HTTP \(code)")
            return
        }

        let rawName = response.suggestedFilename
            ?? downloadTask.originalRequest?.url?.lastPathComponent
            ?? "video"
        let mime = (response.mimeType ?? "").lowercased()
        let inferredExtension: String
        switch mime.split(separator: ";", maxSplits: 1).first.map(String.init) ?? mime {
        case "video/webm": inferredExtension = "webm"
        case "video/quicktime": inferredExtension = "mov"
        case "video/x-m4v": inferredExtension = "m4v"
        case "video/x-matroska": inferredExtension = "mkv"
        case "video/x-msvideo": inferredExtension = "avi"
        case "audio/mpeg": inferredExtension = "mp3"
        case "audio/mp4", "audio/x-m4a": inferredExtension = "m4a"
        case "audio/aac": inferredExtension = "aac"
        case "audio/wav", "audio/x-wav": inferredExtension = "wav"
        case "application/pdf": inferredExtension = "pdf"
        case "application/zip", "application/x-zip-compressed": inferredExtension = "zip"
        case "application/x-rar-compressed", "application/vnd.rar": inferredExtension = "rar"
        case "application/x-7z-compressed": inferredExtension = "7z"
        case "application/vnd.android.package-archive": inferredExtension = "apk"
        case "application/octet-stream":
            let sourceExtension = downloadTask.originalRequest?.url?.pathExtension ?? ""
            inferredExtension = sourceExtension.isEmpty ? "bin" : sourceExtension
        default: inferredExtension = "bin"
        }
        let responseExtension = URL(fileURLWithPath: rawName).pathExtension.isEmpty
            ? inferredExtension : URL(fileURLWithPath: rawName).pathExtension
        let suggested: String
        if let preferredFileName, !preferredFileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let preferredURL = URL(fileURLWithPath: preferredFileName)
            let stem = preferredURL.deletingPathExtension().lastPathComponent
            let ext = preferredURL.pathExtension.isEmpty ? responseExtension : preferredURL.pathExtension
            suggested = stem + "." + ext
        } else {
            suggested = URL(fileURLWithPath: rawName).pathExtension.isEmpty ? rawName + "." + inferredExtension : rawName
        }
        let safeName = Self.safeFilename(suggested)
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        var destination = documents.appendingPathComponent(safeName)
        if FileManager.default.fileExists(atPath: destination.path) {
            // 同名文件已在：用「主名 (1)」这种一眼看得懂的序号，别塞 UUID。
            let stem = destination.deletingPathExtension().lastPathComponent
            let ext = destination.pathExtension
            var index = 1
            while index < 1000 {
                let candidate = ext.isEmpty ? "\(stem) (\(index))" : "\(stem) (\(index)).\(ext)"
                let url = documents.appendingPathComponent(candidate)
                if !FileManager.default.fileExists(atPath: url.path) {
                    destination = url
                    break
                }
                index += 1
            }
        }

        do {
            try FileManager.default.moveItem(at: location, to: destination)
            DispatchQueue.main.async {
                self.outputURL = destination
                self.progress = 1
                self.status = "文件下载完成"
                self.isDownloading = false
                self.isPaused = false
                self.onCompletion?(.success(destination))
                self.task = nil
                BackgroundDownloadCenter.shared.detach(self)
                self.session?.finishTasksAndInvalidate()
                self.session = nil
            }
        } catch {
            finishWithError("保存文件失败：\(error.localizedDescription)")
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { finishWithError(error.localizedDescription) }
    }

    // MARK: - 后台会话回调

    /// 后台会话的进度回调，直接复用前台那套 UI 更新。
    func receiveBackgroundProgress(totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let currentTask = task else { return }
        urlSession(BackgroundDownloadCenter.shared.underlyingSession,
                   downloadTask: currentTask,
                   didWriteData: 0,
                   totalBytesWritten: totalBytesWritten,
                   totalBytesExpectedToWrite: totalBytesExpectedToWrite)
    }

    /// 后台会话下完的文件，交给原来的保存逻辑处理（搬文件在委托返回前同步完成）。
    func receiveBackgroundFile(at location: URL, task downloadTask: URLSessionDownloadTask) {
        urlSession(BackgroundDownloadCenter.shared.underlyingSession,
                   downloadTask: downloadTask,
                   didFinishDownloadingTo: location)
    }

    func receiveBackgroundError(_ message: String) {
        DispatchQueue.main.async {
            guard self.isDownloading else { return }
            self.finishWithError(message)
        }
    }

    /// App 重启后系统会话里还在跑的任务，接回这个管理器继续显示进度。
    func adoptBackgroundTask(_ task: URLSessionDownloadTask, preferredFileName: String? = nil) {
        if let preferredFileName, !preferredFileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.preferredFileName = preferredFileName
        }
        if let description = task.taskDescription, let id = UUID(uuidString: description) {
            backgroundTaskID = id
        }
        self.task = task
        progress = 0
        status = "后台继续下载中…"
        isDownloading = true
        isPaused = false
    }

    func pause() {
        guard isDownloading, !isPaused else { return }
        task?.suspend()
        isPaused = true
        status = "已暂停"
    }

    func resume() {
        guard isDownloading, isPaused else { return }
        isPaused = false
        status = "正在继续下载…"
        task?.resume()
    }

    func cancel() {
        guard isDownloading else { return }
        onCompletion = nil
        task?.cancel()
        BackgroundDownloadCenter.shared.detach(self)
        task = nil
        session?.invalidateAndCancel()
        session = nil
        isDownloading = false
        isPaused = false
        status = "已取消"
    }

    private func finishWithError(_ message: String) {
        DispatchQueue.main.async {
            self.status = "下载失败：\(message)"
            self.isDownloading = false
            self.isPaused = false
            self.onCompletion?(.failure(NSError(domain: "DirectVideoDownload", code: -1, userInfo: [NSLocalizedDescriptionKey: message])))
            self.task = nil
            BackgroundDownloadCenter.shared.detach(self)
            self.session?.invalidateAndCancel()
            self.session = nil
        }
    }

    private static func safeFilename(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " ._-()"))
        let cleaned = String(value.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "download.bin" : cleaned
    }
}
