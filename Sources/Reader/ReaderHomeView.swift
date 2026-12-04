import SwiftUI

/// 阅读首页：两个 tab——书架（epub）和漫画（图片流）。
/// 源不再占一整块卡片，收成标题下面一行：点它选源、进源。
struct ReaderHomeView: View {
    @ObservedObject private var library = OPDSLibraryStore.shared
    @ObservedObject private var catalogs = OPDSCatalogStore.shared
    @ObservedObject private var comicHistory = ComicHistoryStore.shared
    @Environment(\.dismiss) private var dismiss

    @AppStorage("reader.tab") private var tab: Int = 0
    @AppStorage("reader.lastBookID") private var lastBookID: String = ""
    @AppStorage("reader.comic.catalog") private var comicCatalogKey: String = ""

    @State private var showingAdd = false
    @State private var openedBook: LocalEPUBBook?
    @State private var openedComic: OPDSEntry?
    @State private var path: [OPDSCatalog] = []

    private var bookCatalogs: [OPDSCatalog] { catalogs.catalogs(of: "book") }
    private var comicCatalogs: [OPDSCatalog] { catalogs.catalogs(of: "comic") }

    private var activeComic: OPDSCatalog? {
        comicCatalogs.first { $0.id.uuidString == comicCatalogKey } ?? comicCatalogs.first
    }

    private var resumeBook: LocalEPUBBook? {
        library.books.first { $0.id == lastBookID } ?? library.books.first
    }

    var body: some View {
        NavigationStack(path: $path) {
            ZStack(alignment: .bottom) {
                ReaderTheme.paper.ignoresSafeArea()

                Group {
                    if tab == 0 {
                        booksPanel
                    } else {
                        comicsPanel
                    }
                }

                bottomBar
            }
            .navigationBarHidden(true)
            .navigationDestination(for: OPDSCatalog.self) { catalog in
                OPDSFeedPage(route: OPDSRoute(
                    catalog: catalog.url,
                    url: catalog.url,
                    username: catalog.username,
                    password: catalog.password
                ))
            }
            .sheet(isPresented: $showingAdd) {
                OPDSCatalogEditor(kind: tab == 1 ? "comic" : "book") { name, url, user, password in
                    catalogs.add(
                        name: name,
                        url: url,
                        kind: tab == 1 ? "comic" : "book",
                        username: user,
                        password: password
                    )
                }
            }
            .fullScreenCover(item: $openedBook) { book in
                EpubReaderView(book: book)
            }
            .fullScreenCover(item: $openedComic) { entry in
                ComicReaderView(entry: entry)
            }
        }
        .readerPaperBackground()
        .onAppear { library.ensureCovers() }
    }

    // MARK: 书架

    private var booksPanel: some View {
        ScrollView {
            VStack(spacing: 0) {
                header(title: "书架")
                sourceRow(kind: "book", items: bookCatalogs)
                    .padding(.horizontal, 22)
                    .padding(.top, 16)

                if let book = resumeBook {
                    resumeCard(book).padding(.top, 26)
                }

                ReaderSectionLabel(text: "电子书")
                    .padding(.top, 30)

                VStack(spacing: 0) {
                    if library.books.isEmpty {
                        Text("在书库里下载过的 epub 会出现在这里。")
                            .font(.system(size: 12))
                            .foregroundStyle(ReaderTheme.dim)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 18)
                    } else {
                        ForEach(library.books) { book in
                            Button {
                                lastBookID = book.id
                                openedBook = book
                            } label: {
                                bookRow(book)
                            }
                            .buttonStyle(.plain)
                            .overlay(alignment: .bottom) {
                                Rectangle().fill(ReaderTheme.hairlineSoft).frame(height: 1)
                            }
                            .contextMenu {
                                Button(role: .destructive) {
                                    library.remove(book)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 22)
                .padding(.top, 4)
            }
            .padding(.bottom, 110)
        }
        .scrollIndicators(.hidden)
    }

    // MARK: 阅读进度

    private func readingProgress(_ id: String) -> (chapter: Int, ratio: Double, total: Int)? {
        guard let raw = UserDefaults.standard.dictionary(forKey: "reader.position.\(id)"),
              let chapter = raw["chapter"] as? Int,
              let ratio = raw["ratio"] as? Double,
              let total = raw["total"] as? Int, total > 0 else { return nil }
        return (chapter, ratio, total)
    }

    private func resumeProgress(_ book: LocalEPUBBook) -> Double {
        guard let p = readingProgress(book.id) else { return 0 }
        return min(max((Double(p.chapter) + p.ratio) / Double(p.total), 0), 1)
    }

    private func resumeDetail(_ book: LocalEPUBBook) -> String {
        guard let p = readingProgress(book.id) else {
            return book.author.isEmpty ? "还没开始读" : book.author
        }
        let pct = Int((resumeProgress(book) * 100).rounded())
        return "读到第 \(p.chapter + 1)/\(p.total) 章 · \(pct)%"
    }

    private func resumeCard(_ book: LocalEPUBBook) -> some View {
        Button {
            lastBookID = book.id
            openedBook = book
        } label: {
            HStack(spacing: 14) {
                ReaderCover(url: library.coverURL(for: book)?.absoluteString, width: 76, height: 106)
                VStack(alignment: .leading, spacing: 0) {
                    Text("继续阅读")
                        .font(.system(size: 10, weight: .semibold))
                        .tracking(1.6)
                        .foregroundStyle(ReaderTheme.accent)
                    Text(book.title)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(ReaderTheme.ink)
                        .lineLimit(1)
                        .padding(.top, 5)
                    Text(resumeDetail(book))
                        .font(.system(size: 11.5))
                        .foregroundStyle(ReaderTheme.dim)
                        .lineLimit(1)
                        .padding(.top, 3)
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Rectangle().fill(ReaderTheme.hairline).frame(height: 2)
                            Rectangle().fill(ReaderTheme.accent)
                                .frame(width: max(2, geo.size.width * resumeProgress(book)), height: 2)
                        }
                    }
                    .frame(height: 2)
                    .padding(.top, 12)
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .background(ReaderTheme.shell, in: RoundedRectangle(cornerRadius: 2, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .strokeBorder(ReaderTheme.hairlineSoft, lineWidth: 1)
            )
            .padding(.horizontal, 22)
        }
        .buttonStyle(.plain)
    }

    private func comicResumeCard(_ recent: ComicRecent) -> some View {
        Button {
            openedComic = recent.entry
        } label: {
            HStack(spacing: 14) {
                ReaderCover(url: recent.entry.coverURL.isEmpty ? nil : recent.entry.coverURL,
                            width: 76, height: 106)
                VStack(alignment: .leading, spacing: 0) {
                    Text("继续阅读")
                        .font(.system(size: 10, weight: .semibold))
                        .tracking(1.6)
                        .foregroundStyle(ReaderTheme.accent)
                    Text(recent.entry.title)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(ReaderTheme.ink)
                        .lineLimit(1)
                        .padding(.top, 5)
                    Text("第 \(recent.page + 1)/\(max(recent.entry.pageCount, 1)) 页")
                        .font(.system(size: 11.5))
                        .foregroundStyle(ReaderTheme.dim)
                        .lineLimit(1)
                        .padding(.top, 3)
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Rectangle().fill(ReaderTheme.hairline).frame(height: 2)
                            Rectangle().fill(ReaderTheme.accent)
                                .frame(width: max(2, geo.size.width * comicProgress(recent)), height: 2)
                        }
                    }
                    .frame(height: 2)
                    .padding(.top, 12)
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .background(ReaderTheme.shell, in: RoundedRectangle(cornerRadius: 2, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .strokeBorder(ReaderTheme.hairlineSoft, lineWidth: 1)
            )
            .padding(.horizontal, 22)
        }
        .buttonStyle(.plain)
    }

    private func comicProgress(_ recent: ComicRecent) -> Double {
        let total = max(recent.entry.pageCount, 1)
        return min(max(Double(recent.page + 1) / Double(total), 0), 1)
    }

    private func bookRow(_ book: LocalEPUBBook) -> some View {
        HStack(spacing: 14) {
            ReaderCover(url: library.coverURL(for: book)?.absoluteString, width: 42, height: 60)
                .shadow(color: ReaderTheme.shadow, radius: 4, x: 0, y: 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(book.title)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(ReaderTheme.ink)
                    .lineLimit(1)
                Text(book.author.isEmpty ? "未知作者" : book.author)
                    .font(.system(size: 11.5))
                    .foregroundStyle(ReaderTheme.dim)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            Image(systemName: "chevron.forward")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(ReaderTheme.faint)
        }
        .padding(.vertical, 13)
        .contentShape(Rectangle())
    }

    // MARK: 漫画

    private var comicsPanel: some View {
        VStack(spacing: 0) {
            header(title: "漫画")
            sourceRow(kind: "comic", items: comicCatalogs)
                .padding(.horizontal, 22)
                .padding(.top, 12)
                .padding(.bottom, 8)

            if let recent = comicHistory.recent {
                comicResumeCard(recent)
                    .padding(.top, 6)
                    .padding(.bottom, 2)
            }

            if let catalog = activeComic {
                OPDSFeedPage(
                    route: OPDSRoute(
                        catalog: catalog.url,
                        url: catalog.url,
                        username: catalog.username,
                        password: catalog.password
                    ),
                    embedded: true,
                    bottomInset: 92,
                    onClose: { dismiss() }
                )
                .id(catalog.id)
            } else {
                VStack(spacing: 0) {
                    addHint(title: "添加漫画库", detail: "Komga 的 OPDS 地址，账号密码只存本机") {
                        showingAdd = true
                    }
                    Text("漫画按页流式加载，不占本地空间。")
                        .font(.system(size: 11))
                        .foregroundStyle(ReaderTheme.dim)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 22)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 22)
                .padding(.top, 18)
                .padding(.bottom, 110)
            }
        }
    }

    // MARK: 共用块

    private func header(title: String) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Text(title)
                .font(.system(size: 27, weight: .semibold))
                .tracking(-1)
                .foregroundStyle(ReaderTheme.ink)
            Spacer(minLength: 8)
            ReaderIconButton(systemImage: "xmark", size: 32) { dismiss() }
            ReaderIconButton(systemImage: "plus", size: 32) { showingAdd = true }
        }
        .padding(.horizontal, 22)
        .padding(.top, 16)
    }

    /// 一行源：点开选源、进源，不再占一整张卡。
    private func sourceRow(kind: String, items: [OPDSCatalog]) -> some View {
        Menu {
            if items.isEmpty {
                Button {
                    showingAdd = true
                } label: {
                    Label(kind == "comic" ? "添加漫画库" : "添加书库", systemImage: "plus")
                }
            } else {
                ForEach(items) { catalog in
                    Button {
                        if kind == "comic" {
                            comicCatalogKey = catalog.id.uuidString
                        } else {
                            path.append(catalog)
                        }
                    } label: {
                        Label(catalog.name, systemImage: "checkmark.seal")
                    }
                }
                Divider()
                Button {
                    showingAdd = true
                } label: {
                    Label("再添加一个", systemImage: "plus")
                }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: kind == "comic" ? "rectangle.stack" : "books.vertical")
                    .font(.system(size: 11.5))
                Text(sourceLabel(items, kind: kind))
                    .font(.system(size: 12.5))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                Spacer(minLength: 0)
                if !items.isEmpty {
                    Text(kind == "comic" ? "进入库" : "进入书库下载")
                        .font(.system(size: 11))
                        .foregroundStyle(ReaderTheme.faint)
                    Image(systemName: "chevron.forward")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(ReaderTheme.faint)
                }
            }
            .foregroundStyle(items.isEmpty ? ReaderTheme.faint : ReaderTheme.dim)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
            .overlay(alignment: .bottom) {
                Rectangle().fill(ReaderTheme.hairlineSoft).frame(height: 1)
            }
        }
    }

    private func sourceLabel(_ items: [OPDSCatalog], kind: String) -> String {
        if items.isEmpty {
            return kind == "comic" ? "还没有漫画库" : "还没有书库"
        }
        if items.count == 1 {
            return items[0].name
        }
        return "\(items.count) 个源 · \(items[0].name)"
    }

    private func addHint(title: String, detail: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(ReaderTheme.accent)
                    .frame(width: 30, height: 30)
                    .background(Circle().strokeBorder(ReaderTheme.accent.opacity(0.35), lineWidth: 1))
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(ReaderTheme.ink)
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(ReaderTheme.dim)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
            }
            .padding(15)
            .background(
                ReaderTheme.paperDeep.opacity(0.5),
                in: RoundedRectangle(cornerRadius: 2, style: .continuous)
            )
        }
        .buttonStyle(.plain)
    }

    private var bottomBar: some View {
        HStack(spacing: 0) {
            ForEach(0..<2, id: \.self) { index in
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { tab = index }
                } label: {
                    VStack(spacing: 7) {
                        Rectangle()
                            .fill(tab == index ? ReaderTheme.accent : Color.clear)
                            .frame(width: 16, height: 2)
                        Text(index == 0 ? "书架" : "漫画")
                            .font(.system(size: 11.5))
                            .tracking(1)
                            .foregroundStyle(tab == index ? ReaderTheme.ink : ReaderTheme.faint)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 11)
                }
                .buttonStyle(.plain)
            }
        }
        .frame(height: 74)
        .background(
            ReaderTheme.paper.opacity(0.97)
                .overlay(alignment: .top) {
                    Rectangle().fill(ReaderTheme.hairlineSoft).frame(height: 1)
                }
                .ignoresSafeArea(edges: .bottom)
        )
    }
}
