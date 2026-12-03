import Foundation
import Combine

// MARK: - 展示模型

struct BookCandidate: Identifiable, Hashable {
    var id: String { "\(sourceID)|\(bookURL)|\(name)" }
    var name: String
    var author: String
    var coverURL: String
    var intro: String
    var kind: String
    var lastChapter: String
    var bookURL: String
    var sourceID: String
    var sourceName: String
}

struct BookChapter: Identifiable, Codable, Hashable {
    var id: String { "\(url)|\(title)" }
    var title: String
    var url: String
}

struct BookDetail {
    var name: String
    var author: String
    var intro: String
    var coverURL: String
    var kind: String
    var lastChapter: String
    var tocURL: String
    var chapters: [BookChapter]
}

/// 书架条目：记下看到第几章、滚到哪儿，换标签页 / 冷启动都能接着读。
struct ShelfBook: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var author: String
    var coverURL: String
    var intro: String
    var sourceID: String
    var sourceName: String
    var bookURL: String
    var lastChapterTitle: String
    var addedAt: Date
    var lastReadAt: Date?
    var chapterIndex: Int
    var chapterTitle: String
    var readOffset: Double
}

// MARK: - 书源库

@MainActor
final class BookSourceStore: ObservableObject {
    static let shared = BookSourceStore()

    @Published private(set) var sources: [BookSource] = []
    @Published private(set) var shelf: [ShelfBook] = []
    @Published var lastError: String?

    private let directory: URL
    private let sourcesURL: URL
    private let shelfURL: URL

    private init() {
        let base = (FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory()))
            .appendingPathComponent("reader", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        directory = base
        sourcesURL = base.appendingPathComponent("sources.json")
        shelfURL = base.appendingPathComponent("shelf.json")
        load()
    }

    var enabledSources: [BookSource] { sources.filter(\.enabled) }

    // MARK: 导入

    /// 支持粘贴 JSON、粘贴下载链接、粘贴网页地址（从网页里找 JSON）。返回新增与更新条数。
    @discardableResult
    func importText(_ text: String) async throws -> (added: Int, updated: Int) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw BookSourceError.emptyImport }

        var payload = trimmed
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            guard let url = URL(string: trimmed) else { throw BookSourceError.invalidURL }
            let result = try await ReaderNetwork.fetch(url, headers: [:])
            payload = result.html
        }
        // 网页里贴的可能是带外框的页面，兜底从第一个 [ 或 { 开始截取。
        guard let data = extractJSON(payload)?.data(using: .utf8) else { throw BookSourceError.emptyImport }
        let imported = try BookSource.parseList(from: data)
        let result = merge(imported)
        save()
        return result
    }

    func remove(id: String) {
        sources.removeAll { $0.id == id }
        save()
    }

    func setEnabled(id: String, enabled: Bool) {
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
        sources[index].enabled = enabled
        save()
    }

    func move(from offsets: IndexSet, to destination: Int) {
        sources.move(fromOffsets: offsets, toOffset: destination)
        save()
    }

    func updateCheck(id: String, ok: Bool, message: String) {
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
        sources[index].lastCheckAt = Date()
        sources[index].lastCheckOK = ok
        sources[index].lastCheckMessage = message
        save()
    }

    private func merge(_ incoming: [BookSource]) -> (added: Int, updated: Int) {
        var added = 0
        var updated = 0
        for var source in incoming {
            if let index = sources.firstIndex(where: { $0.id == source.id }) {
                // 保留本地的启用状态和检测结果，其余按新导入覆盖。
                source.enabled = sources[index].enabled
                source.lastCheckAt = sources[index].lastCheckAt
                source.lastCheckOK = sources[index].lastCheckOK
                source.lastCheckMessage = sources[index].lastCheckMessage
                sources[index] = source
                updated += 1
            } else {
                sources.append(source)
                added += 1
            }
        }
        return (added, updated)
    }

    private func extractJSON(_ text: String) -> String? {
        if text.hasPrefix("[") || text.hasPrefix("{") { return text }
        guard let start = text.firstIndex(where: { $0 == "[" || $0 == "{" }) else { return nil }
        let suffix = text[start...]
        return String(suffix)
    }

    // MARK: 书架

    func addToShelf(_ candidate: BookCandidate) {
        if let index = shelf.firstIndex(where: { $0.bookURL == candidate.bookURL && $0.sourceID == candidate.sourceID }) {
            shelf[index].lastReadAt = Date()
            saveShelf()
            return
        }
        let book = ShelfBook(
            id: "\(candidate.sourceID)|\(candidate.bookURL)".stableHash,
            name: candidate.name,
            author: candidate.author,
            coverURL: candidate.coverURL,
            intro: candidate.intro,
            sourceID: candidate.sourceID,
            sourceName: candidate.sourceName,
            bookURL: candidate.bookURL,
            lastChapterTitle: candidate.lastChapter,
            addedAt: Date(),
            lastReadAt: Date(),
            chapterIndex: 0,
            chapterTitle: "",
            readOffset: 0
        )
        shelf.insert(book, at: 0)
        saveShelf()
    }

    func removeFromShelf(id: String) {
        shelf.removeAll { $0.id == id }
        saveShelf()
    }

    func updateProgress(id: String, chapterIndex: Int, chapterTitle: String, offset: Double) {
        guard let index = shelf.firstIndex(where: { $0.id == id }) else { return }
        shelf[index].chapterIndex = chapterIndex
        shelf[index].chapterTitle = chapterTitle
        shelf[index].readOffset = offset
        shelf[index].lastReadAt = Date()
        saveShelf()
    }

    func shelfBook(id: String) -> ShelfBook? { shelf.first { $0.id == id } }

    func isOnShelf(bookURL: String, sourceID: String) -> Bool {
        shelf.contains { $0.bookURL == bookURL && $0.sourceID == sourceID }
    }

    // MARK: 持久化

    private func load() {
        if let data = try? Data(contentsOf: sourcesURL),
           let decoded = try? JSONDecoder().decode([BookSource].self, from: data) {
            sources = decoded
        }
        if let data = try? Data(contentsOf: shelfURL),
           let decoded = try? JSONDecoder().decode([ShelfBook].self, from: data) {
            shelf = decoded
        }
    }

    private func save() {
        do {
            let data = try JSONEncoder().encode(sources)
            try data.write(to: sourcesURL, options: .atomic)
        } catch {
            lastError = "书源保存失败：\(error.localizedDescription)"
        }
    }

    private func saveShelf() {
        do {
            let data = try JSONEncoder().encode(shelf)
            try data.write(to: shelfURL, options: .atomic)
        } catch {
            lastError = "书架保存失败：\(error.localizedDescription)"
        }
    }
}
