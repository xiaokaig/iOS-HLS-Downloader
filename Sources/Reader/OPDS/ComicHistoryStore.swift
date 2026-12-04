import Foundation

/// 漫画最近阅读：只留最近一本 + 页码，够首页「继续阅读」用。
/// 条目的整份信息存在本地，首页不依赖回书库拉一次 feed 才能开。
struct ComicRecent: Codable {
    var entry: OPDSEntry
    var page: Int
    var updatedAt: Date
}

@MainActor
final class ComicHistoryStore: ObservableObject {
    static let shared = ComicHistoryStore()

    private let key = "reader.comic.recent"
    @Published private(set) var recent: ComicRecent?

    private init() {
        recent = Self.load()
    }

    func touch(_ entry: OPDSEntry, page: Int) {
        let record = ComicRecent(entry: entry, page: page, updatedAt: Date())
        recent = record
        if let data = try? JSONEncoder().encode(record) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    /// 重开同一本时接着上次那页。
    func page(for id: String) -> Int? {
        guard let recent, recent.entry.id == id else { return nil }
        return recent.page
    }

    func clear() {
        recent = nil
        UserDefaults.standard.removeObject(forKey: key)
    }

    private static func load() -> ComicRecent? {
        guard let data = UserDefaults.standard.data(forKey: "reader.comic.recent") else { return nil }
        return try? JSONDecoder().decode(ComicRecent.self, from: data)
    }
}
