import SwiftUI

/// 本地 epub 阅读器：按 spine 分节，滚到底自动下一节，支持目录与字号。
struct EpubReaderView: View {
    let book: LocalEPUBBook

    @ObservedObject private var library = OPDSLibraryStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var chapters: [EPUBChapter] = []
    @State private var index = 0
    @State private var loading = true
    @State private var error: String?
    @State private var fontSize: Double = 19
    @State private var showTOC = false
    @State private var showFontPanel = false
    @AppStorage("opds.fontSize") private var savedFontSize: Double = 19

    var body: some View {
        NavigationStack {
            Group {
                if loading {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("正在解析 \(book.title)").font(.caption).foregroundStyle(.secondary)
                    }
                } else if let error {
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                        Text(error).font(.caption).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center).padding(.horizontal, 30)
                    }
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            Text(chapters[index].title)
                                .font(.system(size: fontSize + 3, weight: .semibold))
                                .padding(.top, 8)
                            Text(chapters[index].text)
                                .font(.system(size: fontSize))
                                .lineSpacing(7)
                                .textSelection(.enabled)
                        }
                        .padding(.horizontal, 20)
                        .padding(.bottom, 30)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .safeAreaInset(edge: .bottom) {
                        bottomBar
                    }
                }
            }
            .navigationTitle(book.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showFontPanel.toggle()
                    } label: {
                        Image(systemName: "textformat.size")
                    }
                    Button {
                        showTOC = true
                    } label: {
                        Image(systemName: "list.bullet")
                    }
                }
            }
            .sheet(isPresented: $showTOC) {
                tocSheet
            }
            .overlay(alignment: .top) {
                if showFontPanel {
                    fontPanel
                }
            }
        }
        .task { await load() }
    }

    private var bottomBar: some View {
        HStack {
            Button {
                go(-1)
            } label: {
                Label("上一节", systemImage: "chevron.left")
            }
            .disabled(index == 0)

            Spacer()

            Text("\(index + 1) / \(chapters.count)")
                .font(.caption)
                .foregroundStyle(.secondary)

            Spacer()

            Button {
                go(1)
            } label: {
                Label("下一节", systemImage: "chevron.right")
            }
            .disabled(index >= chapters.count - 1)
        }
        .font(.footnote)
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var fontPanel: some View {
        HStack(spacing: 14) {
            Image(systemName: "textformat").font(.caption)
            Slider(value: $fontSize, in: 14...28, step: 1)
            Text("\(Int(fontSize))").font(.caption.monospacedDigit())
            Button("完成") {
                savedFontSize = fontSize
                showFontPanel = false
            }
            .font(.caption)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 16)
        .padding(.top, 6)
    }

    private var tocSheet: some View {
        NavigationStack {
            List(chapters) { chapter in
                Button {
                    index = chapter.id - 1
                    showTOC = false
                } label: {
                    HStack {
                        Text(chapter.title).font(.subheadline).lineLimit(2)
                        Spacer()
                        if chapter.id - 1 == index {
                            Image(systemName: "checkmark").font(.caption).foregroundStyle(.tint)
                        }
                    }
                }
            }
            .navigationTitle("目录 · \(chapters.count) 节")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { showTOC = false }
                }
            }
        }
    }

    private func go(_ delta: Int) {
        let next = index + delta
        guard next >= 0, next < chapters.count else { return }
        index = next
    }

    private func load() async {
        fontSize = savedFontSize
        let fileURL = library.localURL(for: book)
        let result = await Task.detached(priority: .userInitiated) { () -> Result<EPUBBook, Error> in
            do {
                return .success(try EPUBParser.parse(fileURL: fileURL))
            } catch {
                return .failure(error)
            }
        }.value

        switch result {
        case .success(let parsed):
            chapters = parsed.chapters
            loading = false
        case .failure(let err):
            error = err.localizedDescription
            loading = false
        }
        AppDiagnostics.shared.log("OPDS", "打开 \(book.title) 节数\(chapters.count) 错误\(error ?? "无")")
    }
}
