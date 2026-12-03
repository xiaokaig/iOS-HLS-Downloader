import SwiftUI

/// 书库内的一个位置：catalog 是根地址（用来拼搜索），url 是当前这一页。
struct OPDSRoute: Hashable {
    let catalog: String
    let url: String
}

/// 在线书库入口：Kavita / Calibre-Web / Komga 的 OPDS 1.2。
/// 地址由用户自己添加，密钥只留在本机，不写进代码。
struct OPDSBrowserView: View {
    @ObservedObject private var library = OPDSLibraryStore.shared
    @ObservedObject private var catalogs = OPDSCatalogStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var path = NavigationPath()
    @State private var showingAdd = false

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    ForEach(catalogs.catalogs) { catalog in
                        NavigationLink(value: OPDSRoute(catalog: catalog.url, url: catalog.url)) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(catalog.name).font(.subheadline)
                                Text(hostOnly(catalog.url))
                                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                    Button {
                        showingAdd = true
                    } label: {
                        Label("添加书库", systemImage: "plus.circle")
                    }
                } header: {
                    Text("书库")
                } footer: {
                    Text("OPDS 地址一般自带密钥，等同于账号密码，只保存在这台设备上。")
                }

                if catalogs.catalogs.isEmpty {
                    Section {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("还没有书库").font(.subheadline)
                            Text("点「添加书库」，把 OPDS 地址粘进来。Kavita 的地址在「用户设置 → OPDS」里，形如 /api/opds/xxxx。")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                    }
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
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingAdd = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .navigationDestination(for: OPDSRoute.self) { route in
                OPDSFeedPage(route: route)
            }
            .navigationDestination(for: OPDSEntry.self) { entry in
                OPDSBookPage(entry: entry)
            }
            .sheet(isPresented: $showingAdd) {
                OPDSCatalogEditor { name, url in
                    catalogs.add(name: name, url: url)
                }
            }
        }
    }

    private func hostOnly(_ url: String) -> String {
        guard let host = URL(string: url)?.host else { return url }
        return host
    }
}

/// 添加书库：只填名称和地址。
struct OPDSCatalogEditor: View {
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var url = ""
    let onSave: (String, String) -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("名称（可留空）", text: $name)
                        .autocorrectionDisabled()
                    TextField("OPDS 地址，https://…/api/opds/…", text: $url)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } footer: {
                    Text("地址里带密钥，只存在这台设备上，不会同步到别处。")
                }
            }
            .navigationTitle("添加书库")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") {
                        onSave(name, url)
                        dismiss()
                    }
                    .disabled(url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

/// 一页 OPDS 目录：可能全是导航（资料库/分类），也可能是一串书。
struct OPDSFeedPage: View {
    let route: OPDSRoute

    @State private var entries: [OPDSEntry] = []
    @State private var title = ""
    @State private var nextURL = ""
    @State private var loading = true
    @State private var loadingMore = false
    @State private var error: String?
    @State private var keyword = ""

    private var isRootPage: Bool { route.url == route.catalog }

    var body: some View {
        List {
            if isRootPage {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("在书库里搜书名或作者", text: $keyword)
                            .submitLabel(.search)
                            .autocorrectionDisabled()
                    }
                    if !keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        NavigationLink(value: searchRoute()) {
                            Label("搜索「\(keyword.trimmingCharacters(in: .whitespacesAndNewlines))」", systemImage: "magnifyingglass")
                                .font(.subheadline)
                        }
                    }
                }
            }

            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            ForEach(entries) { entry in
                if entry.canDownload {
                    NavigationLink(value: entry) { row(entry) }
                } else if entry.canNavigate {
                    NavigationLink(value: OPDSRoute(catalog: route.catalog, url: entry.navURL)) { row(entry) }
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

    private func searchRoute() -> OPDSRoute {
        let text = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        return OPDSRoute(catalog: route.catalog, url: OPDSClient.searchURL(catalog: route.catalog, keyword: text))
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
                    Text(entry.summary.isEmpty ? "点进去看" : String(entry.summary.prefix(30)))
                        .font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                }
            }
        }
    }

    private func load() async {
        loading = true
        error = nil
        do {
            let feed = try await OPDSClient.load(route.url)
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
                        Label("内置阅读", systemImage: "book")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)

                    ShareLink(item: library.localURL(for: existing)) {
                        Label("用「图书」打开", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    Text("交给系统「图书」能保留 epub 的原版排版和图片；内置阅读只取正文，图多的书用前者。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else if entry.canDownload {
                    Button {
                        Task { await download() }
                    } label: {
                        HStack {
                            if library.downloadingID == entry.id {
                                ProgressView().controlSize(.small)
                            }
                            Text(library.downloadingID == entry.id ? "正在打开…" : "在线阅读")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(library.downloadingID == entry.id)

                    Text("点一下就会打开阅读器；第一次要拉完整本（通常 1 MB 上下），之后从本地秒开。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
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
