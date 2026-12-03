import SwiftUI

/// 书库内的一个位置：catalog 是根地址（用来拼搜索），url 是当前这一页。
struct OPDSRoute: Hashable {
    let catalog: String
    let url: String
    var username: String?
    var password: String?
}

/// 某个类型的书库列表：书（epub）和漫画（图片流）用同一套，只是筛的 kind 不同。
struct OPDSCatalogListView: View {
    let kind: String

    @ObservedObject private var catalogs = OPDSCatalogStore.shared
    @State private var showingAdd = false
    @State private var editing: OPDSCatalog?

    private var items: [OPDSCatalog] { catalogs.catalogs(of: kind) }
    private var title: String { kind == "comic" ? "漫画" : "书库" }

    var body: some View {
        List {
            ForEach(items) { catalog in
                NavigationLink {
                    OPDSFeedPage(route: OPDSRoute(
                        catalog: catalog.url,
                        url: catalog.url,
                        username: catalog.username,
                        password: catalog.password
                    ))
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(catalog.name).font(.subheadline)
                        Text(hostOnly(catalog.url))
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) {
                        catalogs.remove(catalog)
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                    Button {
                        editing = catalog
                    } label: {
                        Label("编辑", systemImage: "pencil")
                    }
                }
            }

            Button {
                showingAdd = true
            } label: {
                Label("添加\(title)", systemImage: "plus.circle")
            }

            if items.isEmpty {
                Section {
                    Text(emptyHint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showingAdd) {
            OPDSCatalogEditor(kind: kind) { name, url, user, password in
                catalogs.add(name: name, url: url, kind: kind, username: user, password: password)
            }
        }
        .sheet(item: $editing) { catalog in
            OPDSCatalogEditor(kind: kind, existing: catalog) { name, url, user, password in
                catalogs.add(name: name, url: url, kind: kind, username: user, password: password)
            }
        }
    }

    private var emptyHint: String {
        if kind == "comic" {
            return "还没有漫画库。Komga 的 OPDS 地址一般是 https://你的地址/opds/v1.2/catalog，需要填账号密码。"
        }
        return "还没有书库。Kavita 的地址在「用户设置 → OPDS」里，形如 /api/opds/xxxx。"
    }

    private func hostOnly(_ url: String) -> String {
        guard let host = URL(string: url)?.host else { return url }
        return host
    }
}

/// 添加 / 编辑书库。
struct OPDSCatalogEditor: View {
    @Environment(\.dismiss) private var dismiss

    let kind: String
    let existing: OPDSCatalog?
    let onSave: (String, String, String, String) -> Void

    @State private var name: String
    @State private var url: String
    @State private var username: String
    @State private var password: String

    init(kind: String, existing: OPDSCatalog? = nil, onSave: @escaping (String, String, String, String) -> Void) {
        self.kind = kind
        self.existing = existing
        self.onSave = onSave
        _name = State(initialValue: existing?.name ?? "")
        _url = State(initialValue: existing?.url ?? "")
        _username = State(initialValue: existing?.username ?? "")
        _password = State(initialValue: existing?.password ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("名称（可留空）", text: $name)
                        .autocorrectionDisabled()
                    TextField("OPDS 地址", text: $url)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } footer: {
                    Text(kind == "comic"
                         ? "Komga：https://地址/opds/v1.2/catalog"
                         : "Kavita：https://地址/api/opds/密钥")
                }

                Section {
                    TextField("用户名（可留空）", text: $username)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    SecureField("密码（可留空）", text: $password)
                } footer: {
                    Text("Komga 的 OPDS 需要账号密码；Kavita 用地址里自带的密钥，这里留空。账号密码只存在这台设备上。")
                }
            }
            .navigationTitle(existing == nil ? "添加\(kind == "comic" ? "漫画库" : "书库")" : "编辑")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") {
                        onSave(name, url, username, password)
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
                        TextField("搜书名或作者", text: $keyword)
                            .submitLabel(.search)
                            .autocorrectionDisabled()
                    }
                    if !keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        NavigationLink {
                            OPDSFeedPage(route: searchRoute())
                        } label: {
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
                if entry.canDownload || entry.isComic {
                    NavigationLink {
                        OPDSBookPage(entry: entry)
                    } label: {
                        row(entry)
                    }
                } else if entry.canNavigate {
                    NavigationLink {
                        OPDSFeedPage(route: OPDSRoute(
                            catalog: route.catalog,
                            url: entry.navURL,
                            username: route.username,
                            password: route.password
                        ))
                    } label: {
                        row(entry)
                    }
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
        return OPDSRoute(
            catalog: route.catalog,
            url: OPDSClient.searchURL(catalog: route.catalog, keyword: text),
            username: route.username,
            password: route.password
        )
    }

    private func row(_ entry: OPDSEntry) -> some View {
        HStack(spacing: 10) {
            AsyncImage(url: URLSanitizer.make(entry.coverURL)) { phase in
                if let image = phase.image {
                    image.resizable().scaledToFill()
                } else {
                    RoundedRectangle(cornerRadius: 4).fill(Color.secondary.opacity(0.15))
                        .overlay(Image(systemName: entry.isComic ? "book.pages" : "book.closed")
                            .font(.caption).foregroundStyle(.secondary))
                }
            }
            .frame(width: 42, height: 60)
            .clipShape(RoundedRectangle(cornerRadius: 4))

            VStack(alignment: .leading, spacing: 3) {
                Text(entry.title).font(.subheadline).lineLimit(2)
                if !entry.author.isEmpty {
                    Text(entry.author).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                if entry.isComic {
                    Text("\(entry.pageCount) 页").font(.caption2).foregroundStyle(.tertiary)
                } else if entry.canNavigate && !entry.canDownload {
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
            let feed = try await OPDSClient.load(route.url, username: route.username, password: route.password)
            entries = feed.entries.map { item in
                var copy = item
                copy.username = route.username
                copy.password = route.password
                return copy
            }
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
            let feed = try await OPDSClient.load(nextURL, username: route.username, password: route.password)
            let existing = Set(entries.map { $0.id })
            entries.append(contentsOf: feed.entries.filter { !existing.contains($0.id) })
            nextURL = feed.nextURL
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// 单本书 / 单本漫画：封面、简介、阅读入口。
struct OPDSBookPage: View {
    let entry: OPDSEntry

    @ObservedObject private var library = OPDSLibraryStore.shared
    @State private var error: String?
    @State private var opened: LocalEPUBBook?
    @State private var showingComic = false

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
                        if entry.isComic {
                            Text("\(entry.pageCount) 页").font(.caption).foregroundStyle(.tertiary)
                        }
                        if !entry.sizeText.isEmpty {
                            Text(entry.sizeText).font(.caption).foregroundStyle(.tertiary)
                        }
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

                if entry.isComic {
                    Button {
                        showingComic = true
                    } label: {
                        Label("开始阅读", systemImage: "book.pages")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    Text("图片按页流式加载，不占本地空间。")
                        .font(.caption2).foregroundStyle(.secondary)
                } else if let existing = library.isDownloaded(entry) {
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
                } else if entry.format.lowercased().contains("zip") {
                    Text("这本是压缩包（cbz），暂时不支持在线阅读。")
                        .font(.caption).foregroundStyle(.secondary)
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
        .fullScreenCover(isPresented: $showingComic) {
            ComicReaderView(entry: entry)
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
