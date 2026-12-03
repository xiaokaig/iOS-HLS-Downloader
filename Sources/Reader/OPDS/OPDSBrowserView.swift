import SwiftUI

/// 在线书库入口：Kavita / Calibre-Web / Komga 的 OPDS 1.2。
struct OPDSBrowserView: View {
    @ObservedObject private var library = OPDSLibraryStore.shared
    @AppStorage("opds.catalog") private var catalog = OPDSClient.defaultCatalog

    @Environment(\.dismiss) private var dismiss
    @State private var path = NavigationPath()
    @State private var keyword = ""

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("搜索书库里的书名或作者", text: $keyword)
                            .submitLabel(.search)
                            .autocorrectionDisabled()
                            .onSubmit { search() }
                        if !keyword.isEmpty {
                            Button("搜索") { search() }
                                .font(.caption.weight(.medium))
                                .buttonStyle(.borderless)
                        }
                    }
                }

                Section {
                    NavigationLink(value: catalog) {
                        Label("浏览书库", systemImage: "books.vertical")
                    }
                } footer: {
                    Text(catalog)
                        .font(.caption2)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                if !library.books.isEmpty {
                    Section("已下载 · \(library.books.count) 本") {
                        ForEach(library.books) { book in
                            NavigationLink {
                                EpubReaderView(book: book)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(book.title).font(.subheadline).lineLimit(2)
                                    if !book.author.isEmpty {
                                        Text(book.author).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        .onDelete { offsets in
                            for index in offsets { library.remove(library.books[index]) }
                        }
                    }
                }
            }
            .navigationTitle("在线书库")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
            }
            .navigationDestination(for: String.self) { OPDSFeedPage(url: $0) }
            .navigationDestination(for: OPDSEntry.self) { OPDSBookPage(entry: $0) }
        }
    }

    private func search() {
        let text = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        path.append(OPDSClient.searchURL(catalog: catalog, keyword: text))
    }
}

/// 一页 OPDS 目录：可能全是导航（资料库/分类），也可能是一串书。
struct OPDSFeedPage: View {
    let url: String

    @State private var entries: [OPDSEntry] = []
    @State private var title = ""
    @State private var nextURL = ""
    @State private var loading = true
    @State private var loadingMore = false
    @State private var error: String?

    var body: some View {
        List {
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            ForEach(entries) { entry in
                if entry.canDownload {
                    NavigationLink(value: entry) { row(entry) }
                } else if entry.canNavigate {
                    NavigationLink(value: entry.navURL) { row(entry) }
                } else {
                    row(entry)
                }
            }
            if !nextURL.isEmpty {
                Button {
                    Task { await loadMore() }
                } label: {
                    HStack {
                        if loadingMore { ProgressView().controlSize(.small) }
                        Text(loadingMore ? "加载中…" : "加载更多")
                    }
                }
            }
            if loading {
                HStack { Spacer(); ProgressView(); Spacer() }
            }
        }
        .navigationTitle(title.isEmpty ? "书库" : title)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func row(_ entry: OPDSEntry) -> some View {
        HStack(spacing: 10) {
            AsyncImage(url: URLSanitizer.make(entry.coverURL)) { phase in
                if let image = phase.image {
                    image.resizable().scaledToFill()
                } else {
                    RoundedRectangle(cornerRadius: 4).fill(Color.secondary.opacity(0.15))
                        .overlay(Image(systemName: "book.closed").font(.caption).foregroundStyle(.secondary))
                }
            }
            .frame(width: 42, height: 60)
            .clipShape(RoundedRectangle(cornerRadius: 4))

            VStack(alignment: .leading, spacing: 3) {
                Text(entry.title).font(.subheadline).lineLimit(2)
                if !entry.author.isEmpty {
                    Text(entry.author).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                if entry.canNavigate && !entry.canDownload {
                    Text("分类 · \(entry.summary.isEmpty ? "点进去看" : String(entry.summary.prefix(30)))")
                        .font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                }
            }
        }
    }

    private func load() async {
        loading = true
        error = nil
        do {
            let feed = try await OPDSClient.load(url)
            entries = feed.entries
            title = feed.title
            nextURL = feed.nextURL
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }

    private func loadMore() async {
        guard !nextURL.isEmpty, !loadingMore else { return }
        loadingMore = true
        defer { loadingMore = false }
        do {
            let feed = try await OPDSClient.load(nextURL)
            let existing = Set(entries.map { $0.id })
            entries.append(contentsOf: feed.entries.filter { !existing.contains($0.id) })
            nextURL = feed.nextURL
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// 单本书：封面、简介、下载 / 打开。
struct OPDSBookPage: View {
    let entry: OPDSEntry

    @ObservedObject private var library = OPDSLibraryStore.shared
    @State private var error: String?
    @State private var opened: LocalEPUBBook?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top, spacing: 14) {
                    AsyncImage(url: URLSanitizer.make(entry.coverURL)) { phase in
                        if let image = phase.image {
                            image.resizable().scaledToFill()
                        } else {
                            RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.15))
                                .overlay(Image(systemName: "book.closed").foregroundStyle(.secondary))
                        }
                    }
                    .frame(width: 96, height: 136)
                    .clipShape(RoundedRectangle(cornerRadius: 6))

                    VStack(alignment: .leading, spacing: 6) {
                        Text(entry.title).font(.headline)
                        if !entry.author.isEmpty {
                            Text(entry.author).font(.subheadline).foregroundStyle(.secondary)
                        }
                        if !entry.sizeText.isEmpty {
                            Text(entry.sizeText).font(.caption).foregroundStyle(.tertiary)
                        }
                        Text(entry.format.isEmpty ? "EPUB" : entry.format)
                            .font(.caption2).foregroundStyle(.tertiary)
                    }
                    Spacer(minLength: 0)
                }

                if !entry.summary.isEmpty {
                    Text(entry.summary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                if let error {
                    Text(error).font(.caption).foregroundStyle(.red)
                }

                if let existing = library.isDownloaded(entry) {
                    Button {
                        opened = existing
                    } label: {
                        Label("开始阅读", systemImage: "book")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                } else if entry.canDownload {
                    Button {
                        Task { await download() }
                    } label: {
                        HStack {
                            if library.downloadingID == entry.id {
                                ProgressView().controlSize(.small)
                            }
                            Text(library.downloadingID == entry.id ? "下载中…" : "下载并阅读")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(library.downloadingID == entry.id)
                } else {
                    Text("这本没有可下载的 epub").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(16)
        }
        .navigationTitle(entry.title)
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(item: $opened) { book in
            EpubReaderView(book: book)
        }
    }

    private func download() async {
        error = nil
        do {
            let book = try await library.download(entry)
            opened = book
        } catch {
            self.error = error.localizedDescription
        }
    }
}

