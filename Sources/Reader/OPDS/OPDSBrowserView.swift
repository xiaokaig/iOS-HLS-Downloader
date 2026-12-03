import SwiftUI
import UIKit

/// 书库内的一个位置：catalog 是根地址（用来拼搜索），url 是当前这一页。
struct OPDSRoute: Hashable {
    let catalog: String
    let url: String
    var username: String?
    var password: String?
}

/// 某个类型的书库列表。首页已改成两 tab，这里保留给"书库设置"用。
struct OPDSCatalogListView: View {
    let kind: String

    @ObservedObject private var catalogs = OPDSCatalogStore.shared
    @State private var showingAdd = false
    @State private var editing: OPDSCatalog?

    private var items: [OPDSCatalog] { catalogs.catalogs(of: kind) }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(items) { catalog in
                    HStack(spacing: 12) {
                        Button {
                            editing = catalog
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(catalog.name)
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(ReaderTheme.ink)
                                Text(hostOnly(catalog.url))
                                    .font(.system(size: 11))
                                    .foregroundStyle(ReaderTheme.dim)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)

                        Button {
                            catalogs.remove(catalog)
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 12))
                                .foregroundStyle(ReaderTheme.faint)
                                .frame(width: 30, height: 30)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 22)
                    .padding(.vertical, 15)
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(ReaderTheme.hairlineSoft).frame(height: 1).padding(.leading, 22)
                    }
                }

                Button {
                    showingAdd = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "plus").font(.system(size: 12, weight: .semibold))
                        Text(kind == "comic" ? "添加漫画库" : "添加书库")
                            .font(.system(size: 14))
                    }
                    .foregroundStyle(ReaderTheme.accent)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 18)
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 8)
        }
        .readerPaperBackground()
        .navigationTitle(kind == "comic" ? "漫画库" : "书库")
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

    private func hostOnly(_ url: String) -> String {
        URL(string: url)?.host ?? url
    }
}

/// 一页 OPDS 目录：导航项走一行，作品走封面网格。
/// embedded = true 时作为"漫画"tab 的主体直接铺开，顶栏只留标题和关闭。
struct OPDSFeedPage: View {
    let route: OPDSRoute
    var embedded: Bool = false
    var bottomInset: CGFloat = 0
    var onClose: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var entries: [OPDSEntry] = []
    @State private var title = ""
    @State private var nextURL = ""
    @State private var loading = true
    @State private var loadingMore = false
    @State private var error: String?
    @State private var keyword = ""
    @State private var opened: OPDSEntry?

    private var isRootPage: Bool { route.url == route.catalog }
    private var works: [OPDSEntry] { entries.filter { $0.canDownload || $0.isComic } }
    private var navs: [OPDSEntry] {
        entries.filter { !($0.canDownload || $0.isComic) && $0.canNavigate }
    }

    private let columns = [
        GridItem(.flexible(), spacing: 16),
        GridItem(.flexible(), spacing: 16)
    ]

    var body: some View {
        ZStack(alignment: .top) {
            ReaderTheme.paper.ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: 54)

                    if isRootPage {
                        searchField.padding(.horizontal, 22).padding(.top, 6)
                    }

                    if let error {
                        Text(error)
                            .font(.system(size: 11.5))
                            .foregroundStyle(ReaderTheme.accent)
                            .padding(.horizontal, 22)
                            .padding(.top, 14)
                    }

                    if !navs.isEmpty {
                        VStack(spacing: 0) {
                            ForEach(navs) { entry in
                                NavigationLink {
                                    OPDSFeedPage(route: OPDSRoute(
                                        catalog: route.catalog,
                                        url: entry.navURL,
                                        username: route.username,
                                        password: route.password
                                    ))
                                } label: {
                                    ReaderNavRow(title: entry.title, subtitle: entry.summary)
                                }
                                .buttonStyle(.plain)
                                .overlay(alignment: .bottom) {
                                    Rectangle().fill(ReaderTheme.hairlineSoft).frame(height: 1)
                                }
                            }
                        }
                        .padding(.horizontal, 22)
                        .padding(.top, 10)
                    }

                    if !works.isEmpty {
                        LazyVGrid(columns: columns, spacing: 22) {
                            ForEach(works) { entry in
                                Button {
                                    opened = entry
                                } label: {
                                    tile(entry)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 22)
                        .padding(.top, navs.isEmpty ? 10 : 26)
                    }

                    if loading {
                        HStack { Spacer(); ProgressView().tint(ReaderTheme.dim); Spacer() }
                            .padding(.top, 40)
                    }

                    if !nextURL.isEmpty {
                        Button {
                            Task { await loadMore() }
                        } label: {
                            HStack(spacing: 8) {
                                if loadingMore {
                                    ProgressView().controlSize(.small).tint(ReaderTheme.dim)
                                }
                                Text(loadingMore ? "加载中…" : "加载更多")
                                    .font(.system(size: 13))
                                    .foregroundStyle(ReaderTheme.dim)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 18)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.bottom, 40 + bottomInset)
            }

            navBar
        }
        .navigationBarHidden(true)
        .task { await load() }
        .fullScreenCover(item: $opened) { entry in
            OPDSBookPage(entry: entry)
        }
        .readerEdgeSwipeBack {
            if embedded && isRootPage {
                onClose?()
            } else {
                dismiss()
            }
        }
    }

    private var navBar: some View {
        HStack(spacing: 12) {
            if embedded && isRootPage {
                Text(title.isEmpty ? "目录" : title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(ReaderTheme.ink)
                    .lineLimit(1)
                Spacer(minLength: 8)
                ReaderIconButton(systemImage: "xmark", size: 32) { onClose?() }
            } else {
                ReaderIconButton(systemImage: "chevron.left", size: 32) { dismiss() }
                Text(title.isEmpty ? "书库" : title)
                    .font(.system(size: 12.5))
                    .foregroundStyle(ReaderTheme.dim)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .center)
                ReaderIconButton(systemImage: "xmark", size: 32) {
                    if embedded { onClose?() }
                }
                .opacity(embedded ? 1 : 0)
                .disabled(!embedded)
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 6)
        .padding(.bottom, 6)
        .background(ReaderTheme.paper)
    }

    private var searchField: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(ReaderTheme.faint)
                TextField("搜书名或作者", text: $keyword)
                    .font(.system(size: 13.5))
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .foregroundStyle(ReaderTheme.ink)
            }
            .padding(.vertical, 9)
            .overlay(alignment: .bottom) {
                Rectangle().fill(ReaderTheme.hairline).frame(height: 1)
            }

            let text = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                NavigationLink {
                    OPDSFeedPage(route: OPDSRoute(
                        catalog: route.catalog,
                        url: OPDSClient.searchURL(catalog: route.catalog, keyword: text),
                        username: route.username,
                        password: route.password
                    ))
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").font(.system(size: 11))
                        Text("搜索「\(text)」").font(.system(size: 12.5))
                    }
                    .foregroundStyle(ReaderTheme.accent)
                    .padding(.top, 2)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func tile(_ entry: OPDSEntry) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ReaderCoverTile(url: entry.coverURL)
            Text(entry.title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(ReaderTheme.ink)
                .lineLimit(1)
                .padding(.top, 9)
            Text(entry.isComic
                 ? "\(entry.pageCount) 页"
                 : (entry.author.isEmpty ? "EPUB" : entry.author))
                .font(.system(size: 10.5))
                .foregroundStyle(ReaderTheme.faint)
                .lineLimit(1)
                .padding(.top, 2)
        }
        .contentShape(Rectangle())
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

/// 单本书 / 单本漫画：大封面、三项信息、一个主按钮。
struct OPDSBookPage: View {
    let entry: OPDSEntry

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var library = OPDSLibraryStore.shared
    @State private var error: String?
    @State private var opened: LocalEPUBBook?
    @State private var showingComic = false

    var body: some View {
        ZStack(alignment: .top) {
            ReaderTheme.paper.ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: 52)

                    ReaderCover(url: entry.coverURL, width: 180, height: 258)
                        .frame(maxWidth: .infinity)

                    Text(entry.title)
                        .font(.system(size: 23, weight: .semibold))
                        .tracking(-1)
                        .foregroundStyle(ReaderTheme.ink)
                        .padding(.top, 28)
                        .padding(.horizontal, 26)

                    Text(subtitle)
                        .font(.system(size: 12.5))
                        .foregroundStyle(ReaderTheme.dim)
                        .padding(.top, 7)
                        .padding(.horizontal, 26)

                    HStack(spacing: 26) {
                        fact(entry.isComic ? "\(entry.pageCount)" : "EPUB",
                             label: entry.isComic ? "页数" : "格式")
                        fact(entry.sizeText.isEmpty ? "在线" : entry.sizeText, label: "大小")
                        fact(entry.isComic ? "流式" : "可离线", label: "阅读")
                    }
                    .padding(.horizontal, 26)
                    .padding(.top, 20)
                    .padding(.bottom, 16)
                    .overlay(alignment: .top) {
                        Rectangle()
                            .fill(ReaderTheme.hairlineSoft)
                            .frame(height: 1)
                            .padding(.horizontal, 26)
                    }

                    if !entry.summary.isEmpty {
                        Text(entry.summary)
                            .font(.system(size: 12.5))
                            .lineSpacing(5)
                            .foregroundStyle(ReaderTheme.dim)
                            .lineLimit(6)
                            .padding(.horizontal, 26)
                            .padding(.top, 18)
                    }

                    if let error {
                        Text(error)
                            .font(.system(size: 11.5))
                            .foregroundStyle(ReaderTheme.accent)
                            .padding(.horizontal, 26)
                            .padding(.top, 14)
                    }

                    actions
                        .padding(.horizontal, 26)
                        .padding(.top, 24)
                }
                .padding(.bottom, 40)
            }

            navBar
        }
        .navigationBarHidden(true)
        .readerEdgeSwipeBack { dismiss() }
        .fullScreenCover(item: $opened) { book in
            EpubReaderView(book: book)
        }
        .fullScreenCover(isPresented: $showingComic) {
            ComicReaderView(entry: entry) {
                showingComic = false
                dismiss()
            }
        }
    }

    private var subtitle: String {
        var parts: [String] = []
        if !entry.author.isEmpty { parts.append(entry.author) }
        parts.append(entry.isComic ? "图片流" : "EPUB")
        return parts.joined(separator: " · ")
    }

    private var navBar: some View {
        HStack(spacing: 12) {
            ReaderIconButton(systemImage: "chevron.left", size: 32) { dismiss() }
            Text(hostOnly(entry.downloadURL))
                .font(.system(size: 11.5))
                .foregroundStyle(ReaderTheme.dim)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .center)
            Color.clear.frame(width: 32, height: 32)
        }
        .padding(.horizontal, 18)
        .padding(.top, 6)
        .padding(.bottom, 4)
        .background(ReaderTheme.paper)
    }

    @ViewBuilder
    private var actions: some View {
        if entry.isComic {
            ReaderPrimaryButton(title: "开始阅读", systemImage: "book.pages") {
                showingComic = true
            }
        } else if let existing = library.isDownloaded(entry) {
            ReaderPrimaryButton(title: "继续阅读", systemImage: "book") {
                opened = existing
            }
            ShareLink(item: library.localURL(for: existing)) {
                HStack(spacing: 7) {
                    Image(systemName: "square.and.arrow.up").font(.system(size: 13))
                    Text("用「图书」打开").font(.system(size: 13))
                }
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .foregroundStyle(ReaderTheme.dim)
                .background(Capsule().strokeBorder(ReaderTheme.hairline, lineWidth: 1))
            }
            .padding(.top, 10)
        } else if entry.canDownload {
            ReaderPrimaryButton(
                title: library.downloadingID == entry.id ? "正在打开…" : "在线阅读",
                systemImage: "arrow.down.circle",
                busy: library.downloadingID == entry.id
            ) {
                Task { await download() }
            }
            Text("第一次要把整本拉到本机（通常 1 MB 上下），之后秒开。")
                .font(.system(size: 10.5))
                .foregroundStyle(ReaderTheme.faint)
                .padding(.top, 12)
        } else {
            Text("这本没有可下载的 epub")
                .font(.system(size: 12))
                .foregroundStyle(ReaderTheme.dim)
        }
    }

    private func fact(_ value: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label)
                .font(.system(size: 10.5))
                .tracking(0.6)
                .foregroundStyle(ReaderTheme.faint)
            Text(value)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(ReaderTheme.ink)
                .lineLimit(1)
        }
    }

    private func hostOnly(_ url: String) -> String {
        URL(string: url)?.host ?? ""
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

/// 添加 / 编辑书库：下划线字段，一次只问该问的。
struct OPDSCatalogEditor: View {
    @Environment(\.dismiss) private var dismiss

    let kind: String
    let existing: OPDSCatalog?
    let onSave: (String, String, String, String) -> Void

    @State private var name: String
    @State private var url: String
    @State private var username: String
    @State private var password: String
    @State private var selectedKind: String

    init(kind: String, existing: OPDSCatalog? = nil, onSave: @escaping (String, String, String, String) -> Void) {
        self.kind = kind
        self.existing = existing
        self.onSave = onSave
        _name = State(initialValue: existing?.name ?? "")
        _url = State(initialValue: existing?.url ?? "")
        _username = State(initialValue: existing?.username ?? "")
        _password = State(initialValue: existing?.password ?? "")
        _selectedKind = State(initialValue: existing?.resolvedKind ?? kind)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text(existing == nil ? "添加书库" : "编辑书库")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(ReaderTheme.ink)
                    .padding(.top, 26)

                Text("填地址和账号即可，凭证只存在这台设备上。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(ReaderTheme.dim)
                    .padding(.top, 6)

                kindPicker.padding(.top, 20)

                field("名称", text: $name, placeholder: "可留空，默认取域名")
                field("地址", text: $url, placeholder: "https://…/opds/v1.2/catalog", keyboard: .URL)
                field("账号", text: $username, placeholder: "Komga 需要，Kavita 可留空")
                field("密码", text: $password, placeholder: "只存本机", secure: true)

                ReaderPrimaryButton(title: "保存并连接", systemImage: nil) {
                    onSave(name, url, username, password)
                    dismiss()
                }
                .padding(.top, 26)
                .disabled(url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .opacity(url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.45 : 1)

                Button("取消") { dismiss() }
                    .buttonStyle(.plain)
                    .font(.system(size: 12.5))
                    .foregroundStyle(ReaderTheme.faint)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 14)
            }
            .padding(.horizontal, 26)
            .padding(.bottom, 30)
        }
        .readerPaperBackground()
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private struct KindOption: Identifiable {
        let id: String
        let title: String
    }

    private var kindOptions: [KindOption] {
        [KindOption(id: "book", title: "电子书"), KindOption(id: "comic", title: "漫画")]
    }

    private var kindPicker: some View {
        HStack(spacing: 0) {
            ForEach(kindOptions) { item in
                Button {
                    selectedKind = item.id
                } label: {
                    Text(item.title)
                        .font(.system(size: 12.5))
                        .foregroundStyle(selectedKind == item.id ? ReaderTheme.paper : ReaderTheme.dim)
                        .frame(maxWidth: .infinity)
                        .frame(height: 34)
                        .background(
                            Capsule().fill(selectedKind == item.id ? ReaderTheme.ink : Color.clear)
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .overlay(Capsule().strokeBorder(ReaderTheme.hairline, lineWidth: 1))
    }

    private func field(
        _ label: String,
        text: Binding<String>,
        placeholder: String,
        keyboard: UIKeyboardType = .default,
        secure: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(label)
                .font(.system(size: 10, weight: .semibold))
                .tracking(1.4)
                .foregroundStyle(ReaderTheme.faint)
                .padding(.top, 16)
            Group {
                if secure {
                    SecureField(placeholder, text: text)
                } else {
                    TextField(placeholder, text: text)
                }
            }
            .font(.system(size: 14))
            .foregroundStyle(ReaderTheme.ink)
            .keyboardType(keyboard)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .padding(.vertical, 9)
            .overlay(alignment: .bottom) {
                Rectangle().fill(ReaderTheme.hairline).frame(height: 1)
            }
        }
    }
}
