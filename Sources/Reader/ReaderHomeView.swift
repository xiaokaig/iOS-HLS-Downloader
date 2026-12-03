import SwiftUI

/// 阅读首页：两个 tab——书架（epub）和漫画（图片流），进门先看到"继续阅读"。
struct ReaderHomeView: View {
    @ObservedObject private var library = OPDSLibraryStore.shared
    @ObservedObject private var catalogs = OPDSCatalogStore.shared
    @Environment(\.dismiss) private var dismiss

    @AppStorage("reader.tab") private var tab: Int = 0
    @AppStorage("reader.lastBookID") private var lastBookID: String = ""

    @State private var showingAdd = false
    @State private var openedBook: LocalEPUBBook?

    private var bookCatalogs: [OPDSCatalog] { catalogs.catalogs(of: "book") }
    private var comicCatalogs: [OPDSCatalog] { catalogs.catalogs(of: "comic") }

    private var resumeBook: LocalEPUBBook? {
        library.books.first { $0.id == lastBookID } ?? library.books.first
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                ReaderTheme.paper.ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 0) {
                        if tab == 0 { booksPanel } else { comicsPanel }
                    }
                    .padding(.bottom, 96)
                }
                .scrollIndicators(.hidden)

                bottomBar
            }
            .navigationBarHidden(true)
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
        }
        .readerPaperBackground()
    }

    // MARK: 书架

    private var booksPanel: some View {
        VStack(spacing: 0) {
            header(
                title: "书架",
                subtitle: bookCatalogs.isEmpty
                    ? "还没有书库，点右上角添加"
                    : "\(bookCatalogs.count) 个书库 · \(library.books.count) 本在架"
            )

            if let book = resumeBook {
                resumeCard(book).padding(.top, 20)
            }

            ReaderSectionLabel(text: "电子书")
                .padding(.top, 30)

            VStack(spacing: 0) {
                if library.books.isEmpty {
                    Text("下载过的 epub 会出现在这里。")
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

            ForEach(bookCatalogs) { catalog in
                NavigationLink {
                    OPDSFeedPage(route: OPDSRoute(
                        catalog: catalog.url,
                        url: catalog.url,
                        username: catalog.username,
                        password: catalog.password
                    ))
                } label: {
                    catalogCard(catalog)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 22)
                .padding(.top, 16)
            }

            if bookCatalogs.isEmpty {
                addHint(title: "添加书库", detail: "Kavita / Calibre-Web 的 OPDS 地址") {
                    showingAdd = true
                }
                .padding(.horizontal, 22)
                .padding(.top, 16)
            }
        }
    }

    private func resumeCard(_ book: LocalEPUBBook) -> some View {
        Button {
            lastBookID = book.id
            openedBook = book
        } label: {
            HStack(spacing: 14) {
                ReaderCover(url: nil, width: 76, height: 106)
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
                    Text(book.author.isEmpty ? "上次读到这里" : book.author)
                        .font(.system(size: 11.5))
                        .foregroundStyle(ReaderTheme.dim)
                        .lineLimit(1)
                        .padding(.top, 3)
                    ZStack(alignment: .leading) {
                        Rectangle().fill(ReaderTheme.hairline).frame(height: 2)
                        Rectangle().fill(ReaderTheme.accent).frame(width: 120, height: 2)
                    }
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

    private func bookRow(_ book: LocalEPUBBook) -> some View {
        HStack(spacing: 14) {
            ReaderCover(url: nil, width: 42, height: 60)
                .shadow(color: .black.opacity(0.14), radius: 4, x: 0, y: 2)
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
            header(
                title: "漫画",
                subtitle: comicCatalogs.isEmpty
                    ? "还没有漫画库，点右上角添加"
                    : comicCatalogs.map(\.name).joined(separator: " · ")
            )

            ForEach(comicCatalogs) { catalog in
                NavigationLink {
                    OPDSFeedPage(route: OPDSRoute(
                        catalog: catalog.url,
                        url: catalog.url,
                        username: catalog.username,
                        password: catalog.password
                    ))
                } label: {
                    catalogCard(catalog)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 22)
                .padding(.top, 18)
            }

            if comicCatalogs.isEmpty {
                addHint(title: "添加漫画库", detail: "Komga 的 OPDS 地址，账号密码只存本机") {
                    showingAdd = true
                }
                .padding(.horizontal, 22)
                .padding(.top, 18)
            }

            Text("漫画按页流式加载，不占本地空间。")
                .font(.system(size: 11))
                .foregroundStyle(ReaderTheme.dim)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 22)
                .padding(.top, 26)
        }
    }

    // MARK: 共用块

    private func header(title: String, subtitle: String) -> some View {
        HStack(alignment: .bottom, spacing: 12) {
            VStack(alignment: .leading, spacing: 7) {
                Text(title)
                    .font(.system(size: 27, weight: .semibold))
                    .tracking(-1)
                    .foregroundStyle(ReaderTheme.ink)
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(ReaderTheme.dim)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            ReaderIconButton(systemImage: "chevron.down", size: 32) { dismiss() }
            ReaderIconButton(systemImage: "plus", size: 32) { showingAdd = true }
        }
        .padding(.horizontal, 22)
        .padding(.top, 16)
    }

    private func catalogCard(_ catalog: OPDSCatalog) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(catalog.name)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(ReaderTheme.ink)
                    .lineLimit(1)
                Text(hostOnly(catalog.url))
                    .font(.system(size: 11))
                    .foregroundStyle(ReaderTheme.dim)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.forward")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(ReaderTheme.faint)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 15)
        .background(
            ReaderTheme.paperDeep.opacity(0.7),
            in: RoundedRectangle(cornerRadius: 2, style: .continuous)
        )
        .contentShape(Rectangle())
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

    private func hostOnly(_ url: String) -> String {
        URL(string: url)?.host ?? url
    }
}
