import UIKit

/// 标签缩略图落盘。
///
/// Edge 那种「杀进程重开，标签页里还显示上次那一页」靠的就是这个：
/// 缩略图存一份到磁盘，重开后先从磁盘取出来填上，点进去仍然按原地址重新加载。
enum TabPreviewStore {
    private static var folderURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TabPreviews", isDirectory: true)
    }

    static func save(_ image: UIImage, for id: UUID) {
        let folder = folderURL
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let data = image.jpegData(compressionQuality: 0.72) else { return }
        try? data.write(to: fileURL(for: id), options: .atomic)
    }

    static func load(for id: UUID) -> UIImage? {
        guard let data = try? Data(contentsOf: fileURL(for: id)) else { return nil }
        return UIImage(data: data)
    }

    static func loadAll(for ids: [UUID]) -> [UUID: UIImage] {
        var result: [UUID: UIImage] = [:]
        for id in ids {
            if let image = load(for: id) {
                result[id] = image
            }
        }
        return result
    }

    /// 删掉已经不存在的标签的缩略图，别让缓存无限涨。
    static func prune(keeping ids: Set<UUID>) {
        let folder = folderURL
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else {
            return
        }
        let keep = Set(ids.map { $0.uuidString + ".jpg" })
        for file in files where !keep.contains(file.lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private static func fileURL(for id: UUID) -> URL {
        folderURL.appendingPathComponent(id.uuidString + ".jpg")
    }
}
