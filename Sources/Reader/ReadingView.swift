import SwiftUI

/// 阅读器：一章一屏滚动，切章记进度。目录能从详情页带进来，从书架进则自己拉一次。
struct ReadingView: View {
    let sourceID: String
    let bookURL: String
    let bookName: String
    var initialIndex: Int = 0
    var chapterTitle: String = ""
    var presetChapters: [BookChapter]? = nil

    @ObservedObject private var store = BookSourceStore.shared
    @AppStorage("readerFontSize") private var fontSize: Double = 19

    @State private var chapters: [BookChapter] = []
    @State private var index = 0
    @State private var paragraphs: [String] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var showingTOC = false
    @State private var loadTask: Task<Void, Never>?

    private var source: BookSource? { store.sources.first { $0.id == sourceID } }

    private var shelfID: String? {
        store.shelf.first { $0.bookURL == bookURL && $0.sourceID == sourceID }?.id
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(currentTitle)
                    .font(.headline)
                    .padding(.bottom, 2)

                if isLoading && paragraphs.isEmpty {
                    HStack { Spacer(); ProgressView("正在加载正文…"); Spacer() }
                        .padding(.top, 40)
                } else if let errorMessage {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(errorMessage).font(.caption).foregroundStyle(.red)
                        Button("重试") { loadTask = Task { await loadChapter() } }
                            .font(.caption)
                    }
                    .padding(.top, 20)
                } else {
                    ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, paragraph in
                        Text(paragraph)
                            .font(.system(size: fontSize))
                            .lineSpacing(fontSize * 0.45)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                if let errorMessage, isLoading {
                    Text(errorMessage).font(.caption).foregroundStyle(.red)
                }

                if !chapters.isEmpty {
                    chapterSwitcher
                        .padding(.top, 18)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
        }
        .navigationTitle(bookName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    showingTOC = true
                } label: {
                    Image(systemName: "list.bullet")
                }
                .disabled(chapters.isEmpty)
                Menu {
                    Button("字号 \(Int(fontSize))  小") {
                        fontSize = max(14, fontSize - 1)
                    }
                    Button("字号 \(Int(fontSize))  大") {
                        fontSize = min(28, fontSize + 1)
                    }
                } label: {
                    Image(systemName: "textformat.size")
                }
            }
        }
        .sheet(isPresented: $showingTOC) {
            chapterList
        }
        .task(id: sourceID) {
            await start()
        }
        .onDisappear { loadTask?.cancel() }
    }

    private var currentTitle: String {
        if chapters.indices.contains(index) { return chapters[index].title }
        return chapterTitle.isEmpty ? bookName : chapterTitle
    }

    private var chapterSwitcher: some View {
        HStack {
            Button {
                guard index > 0 else { return }
                index -= 1
                loadTask = Task { await loadChapter() }
            } label: {
                Label("上一章", systemImage: "chevron.left").font(.caption)
            }
            .disabled(index <= 0)

            Spacer()

            Text("\(index + 1)/\(chapters.count)")
                .font(.caption2)
                .foregroundStyle(.secondary)

            Spacer()

            Button {
                guard index + 1 < chapters.count else { return }
                index += 1
                loadTask = Task { await loadChapter() }
            } label: {
                Label("下一章", systemImage: "chevron.right").font(.caption)
            }
            .disabled(index + 1 >= chapters.count)
        }
        .buttonStyle(.borderless)
    }

    private var chapterList: some View {
        NavigationStack {
            List {
                ForEach(Array(chapters.enumerated()), id: \.element.id) { position, chapter in
                    Button {
                        index = position
                        showingTOC = false
                        loadTask = Task { await loadChapter() }
                    } label: {
                        HStack {
                            Text(chapter.title)
                                .font(.caption)
                                .foregroundStyle(position == index ? Color.accentColor : .primary)
                                .lineLimit(2)
                            Spacer()
                            if position == index {
                                Image(systemName: "checkmark").font(.caption2).foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                }
            }
            .navigationTitle("目录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { showingTOC = false }
                }
            }
        }
    }

    // MARK: - 加载

    private func start() async {
        guard chapters.isEmpty else { return }
        guard let source else {
            errorMessage = "书源已被删除"
            isLoading = false
            return
        }
        isLoading = true
        do {
            if let presetChapters, !presetChapters.isEmpty {
                chapters = presetChapters
            } else {
                let candidate = BookCandidate(
                    name: bookName, author: "", coverURL: "", intro: "", kind: "",
                    lastChapter: "", bookURL: bookURL, sourceID: sourceID, sourceName: source.name
                )
                let detail = try await BookSourceService.detail(candidate: candidate, source: source)
                chapters = detail.chapters
            }
            index = min(max(initialIndex, 0), max(0, chapters.count - 1))
            await loadChapter()
        } catch {
            errorMessage = error.localizedDescription
            isLoading = false
            AppDiagnostics.shared.log("READER", "打开书失败 \(error.localizedDescription)")
        }
    }

    private func loadChapter() async {
        guard let source else { return }
        guard chapters.indices.contains(index) else {
            isLoading = false
            errorMessage = chapters.isEmpty ? "这本书没有解析出章节" : errorMessage
            return
        }
        isLoading = true
        errorMessage = nil
        do {
            paragraphs = try await BookSourceService.content(chapter: chapters[index], source: source)
            AppDiagnostics.shared.log("READER", "正文 \(chapters[index].title) 段数\(paragraphs.count)")
        } catch {
            paragraphs = []
            errorMessage = error.localizedDescription
            AppDiagnostics.shared.log("READER", "正文失败 \(error.localizedDescription)")
        }
        isLoading = false
        if let shelfID {
            store.updateProgress(id: shelfID, chapterIndex: index, chapterTitle: chapters[index].title, offset: 0)
        }
    }
}
