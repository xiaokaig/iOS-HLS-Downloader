import SwiftUI

/// 阅读首页：搜索、书架、书源入口。搜索会把关键词并发丢给所有启用的书源。
struct ReaderHomeView: View {
    @ObservedObject private var store = BookSourceStore.shared

    @State private var keyword = ""
    @State private var isSearching = false
    @State private var results: [BookCandidate] = []
    @State private var searchTask: Task<Void, Never>?
    @State private var showingSources = false
    @State private var showingOPDS = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("搜索书名或作者", text: $keyword)
                            .submitLabel(.search)
                            .autocorrectionDisabled()
                            .onSubmit { startSearch() }
                        if isSearching {
                            ProgressView().controlSize(.small)
                        } else if !keyword.isEmpty {
                            Button {
                                startSearch()
                            } label: {
                                Text("搜索").font(.caption.weight(.medium))
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }

                if let message {
                    Section {
                        Text(message).font(.caption).foregroundStyle(.secondary)
                    }
                }

                if !results.isEmpty {
                    Section("搜索结果 · \(results.count) 条") {
                        ForEach(results) { candidate in
                            NavigationLink {
                                BookDetailView(candidate: candidate)
                            } label: {
                                candidateRow(candidate)
                            }
                        }
                    }
                }

                Section {
                    if store.shelf.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("书架还是空的").font(.subheadline)
                            Text("搜到书后进详情页加入书架，读到哪一页都会记住。")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                    } else {
                        ForEach(store.shelf) { book in
                            NavigationLink {
                                ReadingView(
                                    sourceID: book.sourceID,
                                    bookURL: book.bookURL,
                                    bookName: book.name,
                                    initialIndex: book.chapterIndex,
                                    chapterTitle: book.chapterTitle
                                )
                            } label: {
                                shelfRow(book)
                            }
                        }
                        .onDelete { offsets in
                            offsets.map { store.shelf[$0].id }.forEach(store.removeFromShelf)
                        }
                    }
                } header: {
                    Text("书架")
                } footer: {
                    if store.sources.isEmpty {
                        Text("还没有书源。点右上角的书源按钮，粘贴阅读 3.0 的书源 JSON 或订阅地址。")
                    }
                }

                Section {
                    Button {
                        showingOPDS = true
                    } label: {
                        HStack {
                            Label("在线书库（Kavita / OPDS）", systemImage: "globe")
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                        }
                    }
                } footer: {
                    Text("接自己那台 Kavita，两万多本 epub，可搜索、下载后离线读。")
                }
            }
            .navigationTitle("阅读")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingSources = true
                    } label: {
                        Image(systemName: "books.vertical")
                    }
                    .accessibilityLabel("书源管理")
                }
            }
            .sheet(isPresented: $showingSources) {
                BookSourceListView()
            }
            .fullScreenCover(isPresented: $showingOPDS) {
                OPDSBrowserView()
            }
            .onDisappear { searchTask?.cancel() }
        }
    }

    private func candidateRow(_ candidate: BookCandidate) -> some View {
        HStack(alignment: .top, spacing: 10) {
            coverImage(candidate.coverURL, width: 44, height: 60)
            VStack(alignment: .leading, spacing: 3) {
                Text(candidate.name).font(.subheadline.weight(.medium)).lineLimit(1)
                Text([candidate.author, candidate.kind].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                Text(candidate.sourceName).font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 2)
    }

    private func shelfRow(_ book: ShelfBook) -> some View {
        HStack(alignment: .top, spacing: 10) {
            coverImage(book.coverURL, width: 44, height: 60)
            VStack(alignment: .leading, spacing: 3) {
                Text(book.name).font(.subheadline.weight(.medium)).lineLimit(1)
                Text(book.author).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                if !book.chapterTitle.isEmpty {
                    Text("读到 \(book.chapterTitle)").font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                } else if !book.lastChapterTitle.isEmpty {
                    Text("最新 \(book.lastChapterTitle)").font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func coverImage(_ url: String, width: CGFloat, height: CGFloat) -> some View {
        Group {
            if let url = URL(string: url), !url.absoluteString.isEmpty {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else {
                        placeholderCover
                    }
                }
            } else {
                placeholderCover
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private var placeholderCover: some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(Color.secondary.opacity(0.15))
            .overlay(Image(systemName: "book.closed").font(.caption).foregroundStyle(.secondary))
    }

    private func startSearch() {
        let key = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        let sources = store.enabledSources
        guard !sources.isEmpty else {
            message = "还没有启用任何书源，先到右上角导入。"
            return
        }
        searchTask?.cancel()
        results = []
        message = nil
        isSearching = true
        searchTask = Task {
            var collected: [BookCandidate] = []
            var failureCount = 0
            var failureKinds: [String: Int] = [:]
            var failureSamples: [String] = []
            await withTaskGroup(of: (String, [BookCandidate], String?).self) { group in
                for source in sources {
                    group.addTask {
                        do {
                            let list = try await BookSourceService.search(keyword: key, source: source)
                            return (source.name, list, list.isEmpty ? "无结果" : nil)
                        } catch {
                            return (source.name, [], error.localizedDescription)
                        }
                    }
                }
                for await (name, batch, failure) in group {
                    if Task.isCancelled { break }
                    collected.append(contentsOf: batch)
                    if let failure {
                        failureCount += 1
                        failureKinds[failure, default: 0] += 1
                        if failureSamples.count < 3 {
                            failureSamples.append("\(name)：\(failure)")
                        }
                    }
                }
            }
            guard !Task.isCancelled else { return }
            results = collected
            isSearching = false
            message = collected.isEmpty ? "没有搜到结果，换个关键词或换书源试试。" : nil
            let kinds = failureKinds.sorted { $0.value > $1.value }
                .prefix(4)
                .map { "\($0.key)×\($0.value)" }
                .joined(separator: "；")
            AppDiagnostics.shared.log(
                "READER",
                "搜索 \(key) 共\(collected.count)条 源\(sources.count)个 失败\(failureCount)个 原因[\(kinds)] 举例[\(failureSamples.joined(separator: "；"))]",
                deduplicateFor: 0
            )
        }
    }
}

/// 书籍详情：封面、简介、目录，点章节直接开读。
struct BookDetailView: View {
    let candidate: BookCandidate

    @ObservedObject private var store = BookSourceStore.shared
    @State private var detail: BookDetail?
    @State private var isLoading = true
    @State private var errorMessage: String?

    private var source: BookSource? {
        store.sources.first { $0.id == candidate.sourceID }
    }

    var body: some View {
        List {
            Section {
                HStack(alignment: .top, spacing: 12) {
                    cover
                    VStack(alignment: .leading, spacing: 5) {
                        Text(detail?.name ?? candidate.name)
                            .font(.headline)
                        Text(detail?.author ?? candidate.author)
                            .font(.caption).foregroundStyle(.secondary)
                        if let kind = detail?.kind, !kind.isEmpty {
                            Text(kind).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                        }
                        Text(candidate.sourceName).font(.caption2).foregroundStyle(.tertiary)
                    }
                }
                .padding(.vertical, 4)

                if let intro = detail?.intro ?? (candidate.intro.isEmpty ? nil : candidate.intro), !intro.isEmpty {
                    Text(intro)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(isLoading ? 6 : nil)
                }

                HStack(spacing: 12) {
                    Button {
                        if let detail, !detail.chapters.isEmpty {
                            store.addToShelf(candidate)
                        } else {
                            store.addToShelf(candidate)
                        }
                    } label: {
                        Label(store.isOnShelf(bookURL: candidate.bookURL, sourceID: candidate.sourceID) ? "已在书架" : "加入书架",
                              systemImage: store.isOnShelf(bookURL: candidate.bookURL, sourceID: candidate.sourceID) ? "checkmark.circle" : "plus.circle")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    if isLoading { ProgressView().controlSize(.small) }
                    Spacer()
                    if let errorMessage {
                        Text(errorMessage).font(.caption2).foregroundStyle(.red).lineLimit(2)
                    }
                }
            }

            if let detail, !detail.chapters.isEmpty {
                Section {
                    ForEach(Array(detail.chapters.enumerated()), id: \.element.id) { index, chapter in
                        NavigationLink {
                            ReadingView(
                                sourceID: candidate.sourceID,
                                bookURL: candidate.bookURL,
                                bookName: detail.name,
                                initialIndex: index,
                                chapterTitle: chapter.title,
                                presetChapters: detail.chapters
                            )
                        } label: {
                            Text(chapter.title).font(.caption).lineLimit(1)
                        }
                    }
                } header: {
                    Text("目录 · 共 \(detail.chapters.count) 章")
                }
            } else if isLoading {
                Section {
                    HStack { Spacer(); ProgressView("正在加载目录…"); Spacer() }
                }
            }
        }
        .navigationTitle(detail?.name ?? candidate.name)
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadDetail() }
    }

    private var cover: some View {
        Group {
            if let url = URL(string: detail?.coverURL ?? candidate.coverURL), !(url.absoluteString).isEmpty {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else {
                        placeholder
                    }
                }
            } else {
                placeholder
            }
        }
        .frame(width: 76, height: 104)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var placeholder: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color.secondary.opacity(0.15))
            .overlay(Image(systemName: "book.closed").foregroundStyle(.secondary))
    }

    private func loadDetail() async {
        guard let source else {
            errorMessage = "书源已被删除"
            isLoading = false
            return
        }
        isLoading = true
        do {
            let loaded = try await BookSourceService.detail(candidate: candidate, source: source)
            detail = loaded
            errorMessage = loaded.chapters.isEmpty ? "目录为空，书源规则可能不匹配" : nil
            AppDiagnostics.shared.log("READER", "详情 \(loaded.name) 章节\(loaded.chapters.count)")
        } catch {
            errorMessage = error.localizedDescription
            AppDiagnostics.shared.log("READER", "详情失败 \(error.localizedDescription)")
        }
        isLoading = false
    }
}
