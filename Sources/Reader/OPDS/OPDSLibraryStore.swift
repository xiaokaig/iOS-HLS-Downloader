import Foundation

struct LocalEPUBBook: Identifiable, Codable, Hashable {
    let id: String
    let title: String
    let author: String
    let fileName: String
    let addedAt: Date
}

/// 从 OPDS 下载下来的 epub 存在 Documents/reader/opds/books 下，索引写在 library.json。
@MainActor
final class OPDSLibraryStore: ObservableObject {
    static let shared = OPDSLibraryStore()

    @Published private(set) var books: [LocalEPUBBook] = []
    @Published private(set) var downloadingID: String?

    private let folder: URL
    private let indexURL: URL

    init() {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        folder = base.appendingPathComponent("reader/opds/books", isDirectory: true)
        indexURL = base.appendingPathComponent("reader/opds/library.json")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        load()
    }

    func localURL(for book: LocalEPUBBook) -> URL {
        folder.appendingPathComponent(book.fileName)
    }

    func isDownloaded(_ entry: OPDSEntry) -> LocalEPUBBook? {
        books.first { $0.id == entry.id }
    }

    func download(_ entry: OPDSEntry) async throws -> LocalEPUBBook {
        guard let url = URLSanitizer.make(entry.downloadURL) else { throw OPDSError.badURL }
        downloadingID = entry.id
        defer { downloadingID = nil }

        var request = URLRequest(url: url, timeoutInterval: 120)
        request.setValue("iOS-HLS-Downloader OPDS", forHTTPHeaderField: "User-Agent")
        // Komga 这类书库的下载链接也要认证，不然直接 403。
        if let username = entry.username, !username.isEmpty {
            let token = Data("\(username):\(entry.password ?? "")".utf8).base64EncodedString()
            request.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
        }
        let (tempURL, response) = try await URLSession.shared.download(for: request)
        guard let http = response as? HTTPURLResponse else { throw OPDSError.parse("没有响应") }
        guard (200..<300).contains(http.statusCode) else { throw OPDSError.http(http.statusCode) }

        let safeName = entry.id.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        let fileName = "\(safeName).epub"
        let destination = folder.appendingPathComponent(fileName)
        if FileManager.default.fileExists(atPath: destination.path) {
            try? FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.moveItem(at: tempURL, to: destination)

        let book = LocalEPUBBook(
            id: entry.id,
            title: entry.title,
            author: entry.author,
            fileName: fileName,
            addedAt: Date()
        )
        books.removeAll { $0.id == book.id }
        books.insert(book, at: 0)
        save()
        extractCover(for: book)
        AppDiagnostics.shared.log("OPDS", "下载完成 \(entry.title) → \(fileName)")
        return book
    }

    // MARK: 封面

    private var coverFolder: URL {
        folder.deletingLastPathComponent().appendingPathComponent("covers", isDirectory: true)
    }

    private func coverStem(_ id: String) -> String {
        id.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
    }

    /// 封面按书的 id 存成独立文件：文件不在就说明这本还没抽出来。
    func coverURL(for book: LocalEPUBBook) -> URL? {
        let stem = coverStem(book.id)
        for ext in ["jpg", "jpeg", "png", "webp", "gif"] {
            let candidate = coverFolder.appendingPathComponent(stem).appendingPathExtension(ext)
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    /// 老书没封面时补一次。整本解析太贵，这里只解压取封面图。
    @MainActor
    func ensureCovers() {
        for book in books where coverURL(for: book) == nil {
            extractCover(for: book)
        }
    }

    private func extractCover(for book: LocalEPUBBook) {
        guard coverURL(for: book) == nil else { return }
        let file = localURL(for: book)
        let targetFolder = coverFolder
        let stem = coverStem(book.id)
        Task.detached(priority: .utility) {
            guard let data = EPUBParser.coverDataOnly(fileURL: file), !data.isEmpty else { return }
            let ext = Self.imageExtension(for: data)
            try? FileManager.default.createDirectory(at: targetFolder, withIntermediateDirectories: true)
            let target = targetFolder.appendingPathComponent(stem).appendingPathExtension(ext)
            try? data.write(to: target, options: .atomic)
            await MainActor.run {
                OPDSLibraryStore.shared.objectWillChange.send()
            }
        }
    }

    nonisolated private static func imageExtension(for data: Data) -> String {
        let head = [UInt8](data.prefix(12))
        if head.starts(with: [0xFF, 0xD8, 0xFF]) { return "jpg" }
        if head.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "png" }
        if head.starts(with: [0x47, 0x49, 0x46]) { return "gif" }
        if head.count >= 12,
           Array(head[0...3]) == [0x52, 0x49, 0x46, 0x46],
           Array(head[8...11]) == [0x57, 0x45, 0x42, 0x50] { return "webp" }
        return "jpg"
    }

    func remove(_ book: LocalEPUBBook) {
        try? FileManager.default.removeItem(at: localURL(for: book))
        if let cover = coverURL(for: book) { try? FileManager.default.removeItem(at: cover) }
        books.removeAll { $0.id == book.id }
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([LocalEPUBBook].self, from: data) else { return }
        books = decoded.filter { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0.fileName).path) }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(books) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }
}
