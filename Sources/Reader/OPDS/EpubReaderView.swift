import SwiftUI
import UIKit

/// 分页滚动控制器：把点击换算成"滚一屏"，滚到头就交给上层换章。
final class ReaderPageController: ObservableObject {
    weak var textView: UITextView?
    var onTap: ((CGFloat, CGFloat) -> Void)?
    var onReachEnd: (() -> Void)?
    var onReachStart: (() -> Void)?

    func page(_ direction: Int) {
        guard let textView else { return }
        let height = textView.bounds.height
        guard height > 0 else { return }
        let maxOffset = max(0, textView.contentSize.height - height + textView.textContainerInset.bottom + textView.textContainerInset.top)
        let step = max(height * 0.86, 180)
        let target = textView.contentOffset.y + CGFloat(direction) * step

        if direction > 0 {
            if target >= maxOffset - 12 {
                onReachEnd?()
            } else {
                textView.setContentOffset(CGPoint(x: 0, y: min(target, maxOffset)), animated: true)
            }
        } else {
            if target <= 0 {
                if textView.contentOffset.y <= 2 { onReachStart?() }
                textView.setContentOffset(.zero, animated: true)
            } else {
                textView.setContentOffset(CGPoint(x: 0, y: target), animated: true)
            }
        }
    }

    /// 换章后回到顶部。
    func resetToTop() {
        textView?.setContentOffset(.zero, animated: false)
    }
}

/// 用 UITextView 承载正文：能精确滚一屏，也保留了长按复制。
struct ReaderTextView: UIViewRepresentable {
    let attributed: NSAttributedString
    let revision: Int
    let controller: ReaderPageController

    func makeUIView(context: Context) -> UITextView {
        let textView = UITextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.isScrollEnabled = true
        textView.backgroundColor = .clear
        textView.showsVerticalScrollIndicator = false
        textView.textContainerInset = UIEdgeInsets(top: 16, left: 0, bottom: 40, right: 0)
        textView.contentInsetAdjustmentBehavior = .never

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        textView.addGestureRecognizer(tap)

        controller.textView = textView
        context.coordinator.lastRevision = revision
        textView.attributedText = attributed
        return textView
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        controller.textView = textView
        // 只有换章/改字号/换主题时才重建文本，否则每次控件显隐都会把阅读位置顶回顶部。
        guard context.coordinator.lastRevision != revision else { return }
        context.coordinator.lastRevision = revision
        textView.attributedText = attributed
        textView.setContentOffset(.zero, animated: false)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    final class Coordinator: NSObject {
        let controller: ReaderPageController
        var lastRevision = -1

        init(controller: ReaderPageController) {
            self.controller = controller
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view else { return }
            let point = gesture.location(in: view)
            controller.onTap?(point.x, view.bounds.width)
        }
    }
}

/// 本地 epub 阅读器：沉浸排版，点左右翻屏（到末尾自动下一章），点中间呼出工具栏。
struct EpubReaderView: View {
    let book: LocalEPUBBook

    @ObservedObject private var library = OPDSLibraryStore.shared
    @Environment(\.dismiss) private var dismiss
    @StateObject private var controller = ReaderPageController()

    @State private var chapters: [EPUBChapter] = []
    @State private var index = 0
    @State private var loading = true
    @State private var error: String?
    @State private var controlsVisible = true
    @State private var showTOC = false
    @State private var showFontPanel = false

    @AppStorage("reader.fontSize") private var fontSize: Double = 19
    @AppStorage("reader.theme") private var themeRaw: Int = 0

    private var revision: Int {
        index &* 1000 &+ Int(fontSize) &* 10 &+ themeRaw
    }

    var body: some View {
        ZStack {
            background.ignoresSafeArea()

            if loading {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在解析 \(book.title)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if let error {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle")
                    Text(error)
                        .font(.caption)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }
                .foregroundStyle(.secondary)
            } else {
                ReaderTextView(
                    attributed: attributedText,
                    revision: revision,
                    controller: controller
                )
                .padding(.horizontal, 22)
                .ignoresSafeArea(edges: .bottom)
            }

            if controlsVisible && !loading && error == nil {
                controls
                    .transition(.opacity)
            }
        }
        .statusBarHidden(!controlsVisible)
        .onAppear {
            controller.onTap = { x, width in handleTap(x: x, width: width) }
            controller.onReachEnd = { turn(1) }
            controller.onReachStart = { turn(-1) }
        }
        .sheet(isPresented: $showTOC) { tocSheet }
        .sheet(isPresented: $showFontPanel) { fontSheet }
        .task { await load() }
    }

    // MARK: 正文

    private var attributedText: NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 9
        paragraph.paragraphSpacing = 12
        paragraph.firstLineHeadIndent = fontSize * 2

        let bodyAttributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: fontSize),
            .foregroundColor: UIColor(foreground),
            .paragraphStyle: paragraph
        ]
        let titleAttributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: fontSize + 5, weight: .semibold),
            .foregroundColor: UIColor(foreground)
        ]

        let result = NSMutableAttributedString()
        if index >= 0, index < chapters.count {
            result.append(NSAttributedString(string: chapters[index].title + "\n\n", attributes: titleAttributes))
            let body = chapters[index].text
                .components(separatedBy: "\n\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            result.append(NSAttributedString(string: body, attributes: bodyAttributes))
        }
        return result
    }

    // MARK: 浮动工具栏

    private var controls: some View {
        VStack {
            HStack(spacing: 12) {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 32, height: 32)
                        .background(.ultraThinMaterial, in: Circle())
                }

                Text(chapters.isEmpty ? book.title : chapters[index].title)
                    .font(.caption)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .center)

                Button {
                    showTOC = true
                } label: {
                    Image(systemName: "list.bullet")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 32, height: 32)
                        .background(.ultraThinMaterial, in: Circle())
                }

                Button {
                    showFontPanel = true
                } label: {
                    Image(systemName: "textformat.size")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 32, height: 32)
                        .background(.ultraThinMaterial, in: Circle())
                }
            }
            .foregroundStyle(foreground)
            .padding(.horizontal, 16)
            .padding(.top, 6)

            Spacer()

            HStack {
                Button {
                    turn(-1)
                } label: {
                    Image(systemName: "chevron.left")
                        .frame(width: 40, height: 34)
                }
                .disabled(index == 0)

                Spacer()

                VStack(spacing: 4) {
                    Text("\(index + 1) / \(max(chapters.count, 1))")
                        .font(.caption2.monospacedDigit())
                    ProgressView(value: Double(index + 1), total: Double(max(chapters.count, 1)))
                        .frame(width: 90)
                        .tint(.secondary)
                }

                Spacer()

                Button {
                    turn(1)
                } label: {
                    Image(systemName: "chevron.right")
                        .frame(width: 40, height: 34)
                }
                .disabled(index >= chapters.count - 1)
            }
            .foregroundStyle(foreground.opacity(0.8))
            .padding(.horizontal, 24)
            .padding(.bottom, 18)
        }
    }

    // MARK: 面板

    private var tocSheet: some View {
        NavigationStack {
            List(chapters) { chapter in
                Button {
                    turn(to: chapter.id - 1)
                    showTOC = false
                } label: {
                    HStack {
                        Text(chapter.title)
                            .font(.subheadline)
                            .lineLimit(2)
                            .foregroundStyle(.primary)
                        Spacer()
                        if chapter.id - 1 == index {
                            Image(systemName: "checkmark").font(.caption).foregroundStyle(.tint)
                        }
                    }
                }
            }
            .navigationTitle("目录 · \(chapters.count) 章")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { showTOC = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var fontSheet: some View {
        NavigationStack {
            Form {
                Section("字号") {
                    HStack {
                        Text("A").font(.caption)
                        Slider(value: $fontSize, in: 14...28, step: 1)
                        Text("A").font(.title3)
                    }
                    Text("当前 \(Int(fontSize)) pt")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("背景") {
                    Picker("背景", selection: $themeRaw) {
                        Text("跟随系统").tag(0)
                        Text("纸张").tag(1)
                        Text("夜间").tag(2)
                    }
                    .pickerStyle(.segmented)
                }

                Section {
                    Text("点左右翻一屏，翻到章末自动进下一章；点中间呼出或收起工具栏。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("阅读设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { showFontPanel = false }
                }
            }
        }
        .presentationDetents([.height(360)])
    }

    // MARK: 交互

    private func handleTap(x: CGFloat, width: CGFloat) {
        if x < width * 0.32 {
            controller.page(-1)
        } else if x > width * 0.68 {
            controller.page(1)
        } else {
            withAnimation(.easeInOut(duration: 0.18)) {
                controlsVisible.toggle()
            }
        }
    }

    private func turn(_ delta: Int) {
        turn(to: index + delta)
    }

    private func turn(to target: Int) {
        guard target >= 0, target < chapters.count, target != index else { return }
        index = target
        controller.resetToTop()
    }

    // MARK: 主题

    private var background: Color {
        switch themeRaw {
        case 1: return Color(red: 0.96, green: 0.94, blue: 0.87)
        case 2: return Color(red: 0.07, green: 0.07, blue: 0.08)
        default: return Color(uiColor: .systemBackground)
        }
    }

    private var foreground: Color {
        switch themeRaw {
        case 1: return Color(red: 0.20, green: 0.17, blue: 0.12)
        case 2: return Color(white: 0.82)
        default: return .primary
        }
    }

    // MARK: 加载

    private func load() async {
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
        AppDiagnostics.shared.log("OPDS", "打开 \(book.title) 章数\(chapters.count) 错误\(error ?? "无")")
    }
}
