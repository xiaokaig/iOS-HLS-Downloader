import Foundation

/// 队列快照：只存"任务是什么、停在哪、产出在哪"。
/// cookies 故意不落盘——里面常有会话 token，写明文不值当，而且恢复时大概率已经过期；
/// 恢复后空 cookies 先跑一遍，HLS 还能靠已缓存的分片续上，新分片 403 再提示重新嗅探。
struct PersistedQueueTask: Codable {
    var id: String
    var kind: String
    var url: String
    var fileName: String?
    var stripMarkedAds: Bool
    var referrer: String?
    var state: String
    var outputPath: String?
    var errorMessage: String?
    var createdAt: Double
}

/// 后台会话在 App 已经不在了的时候下完的文件，先登记在这里，
/// 下次队列恢复时把文件认领回对应任务（没有对应任务就单独登记为已完成）。
struct OrphanCompletion: Codable {
    var sourceURL: String
    var filePath: String
    var fileName: String
    var finishedAt: Double
}

enum DownloadQueueStore {
    private static let queueFileName = "download-queue.json"
    private static let orphanFileName = "background-completions.json"
    private static let orphanDirectoryName = "BackgroundCompletions"
    /// 完成/失败/取消的任务只留最近这么多条，别让快照无限长。
    static let maxFinishedRecords = 20

    static var rootDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("DownloadQueue", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var orphanDirectory: URL {
        let dir = rootDirectory.appendingPathComponent(orphanDirectoryName, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func fileURL(_ name: String) -> URL {
        rootDirectory.appendingPathComponent(name)
    }

    // MARK: - 队列快照

    static func loadTasks() -> [PersistedQueueTask] {
        guard let data = try? Data(contentsOf: fileURL(queueFileName)) else { return [] }
        guard let tasks = try? JSONDecoder().decode([PersistedQueueTask].self, from: data) else {
            // 快照坏了就当没有，别让一个解析错误把整个队列卡死。
            try? FileManager.default.removeItem(at: fileURL(queueFileName))
            return []
        }
        return tasks
    }

    static func saveTasks(_ tasks: [PersistedQueueTask]) {
        guard let data = try? JSONEncoder().encode(tasks) else { return }
        try? data.write(to: fileURL(queueFileName), options: .atomic)
    }

    // MARK: - 后台完成的孤儿文件

    static func appendOrphan(_ completion: OrphanCompletion) {
        var list = loadOrphans()
        list.append(completion)
        guard let data = try? JSONEncoder().encode(list) else { return }
        try? data.write(to: fileURL(orphanFileName), options: .atomic)
    }

    /// 读一次就清空：调用方负责把条目落到位，重复认领会把文件搬两次。
    static func drainOrphans() -> [OrphanCompletion] {
        let list = loadOrphans()
        if !list.isEmpty { try? FileManager.default.removeItem(at: fileURL(orphanFileName)) }
        return list
    }

    private static func loadOrphans() -> [OrphanCompletion] {
        guard let data = try? Data(contentsOf: fileURL(orphanFileName)) else { return [] }
        return (try? JSONDecoder().decode([OrphanCompletion].self, from: data)) ?? []
    }
}
