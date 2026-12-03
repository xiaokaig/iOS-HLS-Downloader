import SwiftUI

/// 阅读首页：两个入口——书库（epub）和漫画（图片流），加已下载的书。
struct ReaderHomeView: View {
    @ObservedObject private var library = OPDSLibraryStore.shared
    @ObservedObject private var catalogs = OPDSCatalogStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink {
                        OPDSCatalogListView(kind: "book")
                    } label: {
                        entryRow(
                            icon: "books.vertical",
                            title: "书库",
                            subtitle: catalogs.catalogs(of: "book").isEmpty
                                ? "Kavita / Calibre-Web / Komga 的 epub 书库"
                                : "\(catalogs.catalogs(of: "book").count) 个书库"
                        )
                    }

                    NavigationLink {
                        OPDSCatalogListView(kind: "comic")
                    } label: {
                        entryRow(
                            icon: "book.pages",
                            title: "漫画",
                            subtitle: catalogs.catalogs(of: "comic").isEmpty
                                ? "Komga 漫画库，图片流式阅读"
                                : "\(catalogs.catalogs(of: "comic").count) 个漫画库"
                        )
                    }
                } footer: {
                    Text("书库和漫画的地址、账号都只存在这台设备上。")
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
            .navigationTitle("阅读")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: OPDSRoute.self) { route in
                OPDSFeedPage(route: route)
            }
            .navigationDestination(for: OPDSEntry.self) { entry in
                OPDSBookPage(entry: entry)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    private func entryRow(icon: String, title: String, subtitle: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 18))
                .frame(width: 38, height: 38)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.weight(.medium))
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .padding(.vertical, 2)
    }
}
