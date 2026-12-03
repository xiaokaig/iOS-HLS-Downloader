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
        AppDiagnostics.shared.log("OPDS", "下载完成 \(entry.title) → \(fileName)")
        return book
    }

    func remove(_ book: LocalEPUBBook) {
        try? FileManager.default.removeItem(at: localURL(for: book))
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
