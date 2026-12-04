import SwiftUI
import UIKit

/// 横向整页翻页的正文容器：一章排好的页，交给 UICollectionView 一页一格。
/// 翻页只改 contentOffset，天然左右滑动 + 点击翻页，不再上下滚。
struct PagedTextSurface: UIViewRepresentable {
    let pager: ChapterPager
    @Binding var pageIndex: Int
    var onTap: (CGFloat, CGFloat) -> Void
    var onOverflow: (Int) -> Void

    func makeUIView(context: Context) -> UICollectionView {
        let layout = UICollectionViewFlowLayout()
        layout.scrollDirection = .horizontal
        layout.minimumLineSpacing = 0
        layout.minimumInteritemSpacing = 0
        layout.itemSize = pager.pageSize
        layout.sectionInset = .zero

        let view = UICollectionView(frame: .zero, collectionViewLayout: layout)
        view.isPagingEnabled = true
        // 必须开：整章只有一页时内容宽度就等于屏幕宽度，没有可滚范围又不强制回弹，
        // 横向完全拖不动，章末翻章的回调就永远不触发。表现就是"这种直接翻不动"。
        view.alwaysBounceHorizontal = true
        view.showsHorizontalScrollIndicator = false
        view.showsVerticalScrollIndicator = false
        view.backgroundColor = .clear
        view.contentInsetAdjustmentBehavior = .never
        view.register(ReaderPageCell.self, forCellWithReuseIdentifier: ReaderPageCell.reuseID)
        view.dataSource = context.coordinator
        view.delegate = context.coordinator
        view.decelerationRate = .fast

        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTap(_:))
        )
        view.addGestureRecognizer(tap)

        context.coordinator.view = view
        context.coordinator.pager = pager
        context.coordinator.pageIndex = pageIndex
        context.coordinator.onTap = onTap
        context.coordinator.onOverflow = onOverflow
        return view
    }

    func updateUIView(_ view: UICollectionView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onTap = onTap
        coordinator.onOverflow = onOverflow

        if coordinator.pager !== pager {
            coordinator.pager = pager
            coordinator.pageIndex = pageIndex
            if let layout = view.collectionViewLayout as? UICollectionViewFlowLayout {
                layout.itemSize = pager.pageSize
                layout.invalidateLayout()
            }
            view.reloadData()
            view.layoutIfNeeded()
            view.setContentOffset(.zero, animated: false)
            coordinator.scroll(to: pageIndex, animated: false)
        } else if coordinator.pageIndex != pageIndex {
            coordinator.scroll(to: pageIndex, animated: true)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(pageIndex: _pageIndex, onTap: onTap, onOverflow: onOverflow)
    }

    final class Coordinator: NSObject, UICollectionViewDataSource, UICollectionViewDelegate {
        var pager: ChapterPager?
        var pageIndex: Int
        var onTap: (CGFloat, CGFloat) -> Void
        var onOverflow: (Int) -> Void
        weak var view: UICollectionView?

        private var ignoreSyncUntil: TimeInterval = 0
        private let binding: Binding<Int>

        init(pageIndex: Binding<Int>, onTap: @escaping (CGFloat, CGFloat) -> Void, onOverflow: @escaping (Int) -> Void) {
            self.binding = pageIndex
            self.pageIndex = pageIndex.wrappedValue
            self.onTap = onTap
            self.onOverflow = onOverflow
        }

        func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
            pager?.pageCount ?? 0
        }

        func collectionView(
            _ collectionView: UICollectionView,
            cellForItemAt indexPath: IndexPath
        ) -> UICollectionViewCell {
            let cell = collectionView.dequeueReusableCell(
                withReuseIdentifier: ReaderPageCell.reuseID,
                for: indexPath
            )
            if let pageCell = cell as? ReaderPageCell,
               let pager,
               indexPath.item < pager.containers.count {
                pageCell.configure(container: pager.containers[indexPath.item], size: pager.pageSize)
            }
            return cell
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            syncPage(scrollView)
        }

        func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
            syncPage(scrollView)
        }

        /// 已经在章首/章末还继续拖，就翻章。松手时判定，回弹前就给出去。
        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            guard let pager, pager.pageSize.width > 1 else { return }
            let maxX = max(scrollView.contentSize.width - scrollView.bounds.width, 0)
            // 阈值原来 40pt：章末轻扫一下常常越界不到 40 就回弹，用户得再用力推一次，
            // 表现就是“要翻两次才到下一章”。放到 8pt，只要确实越界了就算翻章。
            if scrollView.contentOffset.x > maxX + 8 {
                ignoreSyncUntil = CACurrentMediaTime() + 0.4
                onOverflow(1)
            } else if scrollView.contentOffset.x < -8 {
                ignoreSyncUntil = CACurrentMediaTime() + 0.4
                onOverflow(-1)
            }
        }

        private func syncPage(_ scrollView: UIScrollView) {
            // 越界翻章回弹时不要再把页码写回去，否则新章会被旧页号覆盖。
            if CACurrentMediaTime() < ignoreSyncUntil { return }
            guard let pager, pager.pageSize.width > 1 else { return }
            let raw = Int(round(scrollView.contentOffset.x / pager.pageSize.width))
            let clamped = min(max(raw, 0), max(pager.pageCount - 1, 0))
            pageIndex = clamped
            if binding.wrappedValue != clamped {
                binding.wrappedValue = clamped
            }
        }

        func scroll(to index: Int, animated: Bool) {
            guard let view, let pager, pager.pageSize.width > 1 else { return }
            let clamped = min(max(index, 0), max(pager.pageCount - 1, 0))
            pageIndex = clamped
            let point = CGPoint(x: CGFloat(clamped) * pager.pageSize.width, y: 0)
            view.setContentOffset(point, animated: animated)
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view else { return }
            // 关键：不能用 location(in: collectionView)。滚动视图的坐标原点跟着 contentOffset 走，
            // 翻到第 N 页后同一个屏幕位置算出来的 x 会大出 N 个页宽，于是点哪都落进右半边 → 一律往后翻。
            // 改在父视图（固定不动）里取点，再减去容器自己的左边距。
            let point = gesture.location(in: view.superview)
            let x = point.x - view.frame.minX
            onTap(x, max(view.bounds.width, 1))
        }
    }
}

/// 一页：直接让 NSLayoutManager 把这一页的 glyph 画出来。
/// 不用 UITextView，是因为 UIKit 文本控件会改写 NSTextContainer 的尺寸，
/// 而这里所有容器是同一个 layoutManager 依次分好的，尺寸一变就会串页。
final class ReaderPageCell: UICollectionViewCell {
    static let reuseID = "ReaderPageCell"

    private let pageView = ReaderPageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .clear
        contentView.addSubview(pageView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        pageView.container = nil
    }

    func configure(container: NSTextContainer, size: CGSize) {
        pageView.frame = CGRect(origin: .zero, size: size)
        pageView.container = container
        pageView.setNeedsDisplay()
    }
}

final class ReaderPageView: UIView {
    var container: NSTextContainer? {
        didSet { setNeedsDisplay() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        contentMode = .redraw
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ rect: CGRect) {
        guard let container, let manager = container.layoutManager else { return }
        manager.ensureLayout(for: container)
        let range = manager.glyphRange(for: container)
        guard range.length > 0 else { return }
        manager.drawBackground(forGlyphRange: range, at: .zero)
        manager.drawGlyphs(forGlyphRange: range, at: .zero)
    }
}

/// 本地 epub 阅读器。
/// 分页按「章」做：打开时只排第一章（几十毫秒），翻到章末再排下一章，
/// 所以 1000+ 章的书也能秒开，不会出现「整本排完才能看」。
struct EpubReaderView: View {
    let book: LocalEPUBBook

    @ObservedObject private var library = OPDSLibraryStore.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @State private var chapters: [EPUBChapter] = []
    @State private var chapterIndex = 0
    @State private var pager: ChapterPager?
    @State private var page = 0
    @State private var pageSize: CGSize = .zero
    @State private var loading = true
    @State private var typesetting = false
    @State private var error: String?
    @State private var controlsVisible = true
    @State private var showTOC = false
    @State private var showFontPanel = false
    @State private var typesetSeq = 0
    /// 正在排的是哪一章：连点翻章时用来拦住重复请求，别把上一次排版白白丢掉。
    @State private var pendingChapter: Int?
    /// 打开时从上次位置恢复：存的是章内相对位置，换字号后页码也能落回原处。
    @State private var restoreRatio: Double?
    /// 恢复目标章：版心尺寸如果比解析晚到，重排时要落回这一章而不是第 0 章。
    @State private var restoreChapter: Int?
    @State private var pagerStore = ChapterPagerStore()
    @State private var prefetchTask: Task<Void, Never>?

    @AppStorage("reader.fontSize") private var fontSize: Double = 19
    @AppStorage("reader.theme") private var themeRaw: Int = 0

    private var isDark: Bool {
        switch themeRaw {
        case 1: return false
        case 2: return true
        default: return colorScheme == .dark
        }
    }

    private var background: Color {
        isDark
            ? Color(red: 0.071, green: 0.063, blue: 0.055)
            : Color(red: 0.957, green: 0.945, blue: 0.918)
    }

    private var foreground: Color {
        isDark
            ? Color(red: 0.910, green: 0.890, blue: 0.847)
            : Color(red: 0.098, green: 0.090, blue: 0.071)
    }

    private var layoutSignature: String {
        "\(Int(pageSize.width))x\(Int(pageSize.height))-\(Int(fontSize))-\(isDark ? 1 : 0)"
    }

    private var currentChapterTitle: String {
        guard chapterIndex >= 0, chapterIndex < chapters.count else { return book.title }
        let title = chapters[chapterIndex].title
        return title.isEmpty ? book.title : title
    }

    var body: some View {
        ZStack {
            background.ignoresSafeArea()

            GeometryReader { geo in
                let size = pageGeometry(geo)
                ZStack {
                    if let pager {
                        PagedTextSurface(
                            pager: pager,
                            pageIndex: $page,
                            onTap: handleTap,
                            onOverflow: { direction in turn(direction) }
                        )
                            .frame(width: size.width, height: size.height)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .onAppear { pageSize = size }
                .onChange(of: size) { newValue in
                    if newValue != pageSize { pageSize = newValue }
                }
            }

            if loading {
                VStack(spacing: 12) {
                    ProgressView().tint(foreground)
                    Text("正在解析 \(book.title)")
                        .font(.system(size: 12))
                        .foregroundStyle(foreground.opacity(0.6))
                }
            } else if let error {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle")
                    Text(error)
                        .font(.system(size: 12))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }
                .foregroundStyle(foreground.opacity(0.6))
            } else if pager == nil, !chapters.isEmpty, !typesetting {
                Text("这一章没有正文")
                    .font(.system(size: 12))
                    .foregroundStyle(foreground.opacity(0.5))
            }

            if controlsVisible && !loading {
                controls.transition(.opacity)
            }

            // 工具栏收起时留一条很淡的页码：不然想看进度得先点一下屏幕把它叫出来。
            if !controlsVisible, !loading, let pager {
                VStack {
                    Spacer()
                    Text("\(page + 1)/\(max(pager.pageCount, 1))")
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(foreground.opacity(0.3))
                        .padding(.bottom, 6)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .statusBarHidden(!controlsVisible)
        .onChange(of: layoutSignature) { newValue in
            pagerStore.updateSignature(newValue)
            guard !chapters.isEmpty else { return }
            // 恢复还没落地（版心尺寸晚到）就继续往目标章排，别退回第 0 章。
            let target = restoreChapter ?? chapterIndex
            Task { await typeset(target: target, keepPage: restoreChapter == nil) }
        }
        .onChange(of: page) { _ in savePosition() }
        .onDisappear { savePosition() }
        .sheet(isPresented: $showTOC) { tocSheet }
        .sheet(isPresented: $showFontPanel) { fontSheet }
        .task { await load() }
        // 不再挂 readerEdgeSwipeBack：它从左侧 32pt 起手、右移 80pt 就 dismiss，
        // 而"往回翻一页"正好是同一动作，读的时候经常被直接弹出阅读器。退出用左上角 X。
    }

    // MARK: 版心

    private func pageGeometry(_ geo: GeometryProxy) -> CGSize {
        let width = max(geo.size.width - 52, 160).rounded(.down)
        let height = max(geo.size.height - 96, 160).rounded(.down)
        return CGSize(width: width, height: height)
    }

    // MARK: 工具栏

    private var controls: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                iconButton("xmark") { dismiss() }

                Text(currentChapterTitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(foreground.opacity(0.55))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .center)

                iconButton("list.bullet") { showTOC = true }
                iconButton("textformat.size") { showFontPanel = true }
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)

            Spacer(minLength: 0)

            bottomStatus
        }
    }

    private var bottomStatus: some View {
        VStack(spacing: 8) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Rectangle()
                        .fill(foreground.opacity(0.14))
                        .frame(height: 1)
                    Rectangle()
                        .fill(foreground.opacity(0.55))
                        .frame(width: geo.size.width * progress, height: 1)
                }
                .frame(maxHeight: .infinity, alignment: .center)
            }
            .frame(height: 8)

            HStack {
                Text(progressLabel)
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                Spacer()
                Text(percentText)
                    .font(.system(size: 10.5).monospacedDigit())
            }
            .foregroundStyle(foreground.opacity(0.45))
        }
        .padding(.horizontal, 26)
        .padding(.bottom, 14)
        .padding(.top, 10)
    }

    private var progressLabel: String {
        let chapterTotal = max(chapters.count, 1)
        let pageTotal = max(pager?.pageCount ?? 0, 1)
        return "第 \(min(chapterIndex + 1, chapterTotal))/\(chapterTotal) 章 · \(page + 1)/\(pageTotal) 页"
    }

    private var progress: CGFloat {
        guard !chapters.isEmpty else { return 0 }
        let pageTotal = CGFloat(max(pager?.pageCount ?? 0, 1))
        let within = CGFloat(page + 1) / pageTotal
        let value = (CGFloat(chapterIndex) + within) / CGFloat(chapters.count)
        return min(max(value, 0), 1)
    }

    private var percentText: String {
        "\(Int((progress * 100).rounded()))%"
    }

    private func iconButton(_ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(foreground.opacity(0.85))
                .frame(width: 32, height: 32)
                .background(foreground.opacity(0.06), in: Circle())
                .overlay(Circle().strokeBorder(foreground.opacity(0.14), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    // MARK: 目录

    private var tocSheet: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(chapters.indices, id: \.self) { offset in
                        let chapter = chapters[offset]
                        Button {
                            jump(toChapter: offset)
                        } label: {
                            HStack(spacing: 12) {
                                Text(chapter.title)
                                    .font(.system(size: 14))
                                    .foregroundStyle(ReaderTheme.ink)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 8)
                                if chapterIndex == offset {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(ReaderTheme.accent)
                                }
                            }
                            .padding(.horizontal, 22)
                            .padding(.vertical, 13)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .overlay(alignment: .bottom) {
                            Rectangle()
                                .fill(ReaderTheme.hairlineSoft)
                                .frame(height: 1)
                                .padding(.leading, 22)
                        }
                    }
                }
                .padding(.bottom, 30)
            }
            .background(ReaderTheme.paper)
            .navigationTitle("目录 · \(chapters.count) 章")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { showTOC = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .preferredColorScheme(isDark ? .dark : .light)
    }

    // MARK: 阅读设置

    private var fontSheet: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("阅读设置")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(ReaderTheme.ink)
                    .padding(.top, 26)

                sectionLabel("字号")
                    .padding(.top, 26)

                HStack(spacing: 14) {
                    Button {
                        fontSize = max(14, fontSize - 1)
                    } label: {
                        Text("A").font(.system(size: 12)).frame(width: 36, height: 36)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(ReaderTheme.ink)
                    .background(Circle().strokeBorder(ReaderTheme.hairline, lineWidth: 1))

                    Slider(value: $fontSize, in: 14...30, step: 1)
                        .tint(ReaderTheme.accent)

                    Button {
                        fontSize = min(30, fontSize + 1)
                    } label: {
                        Text("A").font(.system(size: 18)).frame(width: 36, height: 36)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(ReaderTheme.ink)
                    .background(Circle().strokeBorder(ReaderTheme.hairline, lineWidth: 1))
                }
                .padding(.top, 14)

                Text("当前 \(Int(fontSize)) pt")
                    .font(.system(size: 11))
                    .foregroundStyle(ReaderTheme.faint)
                    .padding(.top, 8)

                sectionLabel("底色")
                    .padding(.top, 28)

                HStack(spacing: 10) {
                    themeChip("跟随系统", value: 0)
                    themeChip("纸张", value: 1)
                    themeChip("夜间", value: 2)
                }
                .padding(.top, 14)

                Text("左右轻点翻页，也可以直接横滑；翻到章末自动进下一章；点中间呼出或收起工具栏。")
                    .font(.system(size: 11))
                    .foregroundStyle(ReaderTheme.faint)
                    .lineSpacing(4)
                    .padding(.top, 26)
            }
            .padding(.horizontal, 26)
            .padding(.bottom, 30)
        }
        .readerPaperBackground()
        .presentationDetents([.height(400)])
        .presentationDragIndicator(.visible)
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold))
            .tracking(1.6)
            .foregroundStyle(ReaderTheme.dim)
    }

    private func themeChip(_ title: String, value: Int) -> some View {
        Button {
            themeRaw = value
        } label: {
            Text(title)
                .font(.system(size: 12.5))
                .foregroundStyle(themeRaw == value ? ReaderTheme.paper : ReaderTheme.dim)
                .frame(maxWidth: .infinity)
                .frame(height: 36)
                .background(
                    Capsule().fill(themeRaw == value ? ReaderTheme.ink : Color.clear)
                )
                .overlay(Capsule().strokeBorder(ReaderTheme.hairline, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    // MARK: 交互

    private func handleTap(_ x: CGFloat, _ width: CGFloat) {
        guard width > 1 else { return }
        // 中间留一半宽度：原来只有 40%，想点出工具栏得瞄着屏幕正中按，很容易偏到翻页区。
        if x < width * 0.25 {
            turn(-1)
        } else if x > width * 0.75 {
            turn(1)
        } else {
            withAnimation(.easeInOut(duration: 0.18)) { controlsVisible.toggle() }
        }
    }

    private func turn(_ delta: Int) {
        guard let pager else { return }
        let target = page + delta

        if target < 0 {
            if chapterIndex > 0 {
                openChapter(chapterIndex - 1, toLastPage: true)
            } else {
                flashControls()
            }
            return
        }

        if target >= pager.pageCount {
            if chapterIndex + 1 < chapters.count {
                openChapter(chapterIndex + 1, toLastPage: false)
            } else {
                flashControls()
            }
            return
        }

        withAnimation(.easeInOut(duration: 0.22)) { page = target }
        if controlsVisible {
            withAnimation(.easeInOut(duration: 0.2)) { controlsVisible = false }
        }
    }

    private func openChapter(_ index: Int, toLastPage: Bool) {
        guard index >= 0, index < chapters.count else { return }
        // 预取命中就直接换，翻章没有等待；只有跳很远或第一次才现排。
        if let cached = pagerStore.pager(for: index) {
            chapterIndex = index
            pager = cached
            page = toLastPage ? max(cached.pageCount - 1, 0) : 0
            prefetch(around: index)
            return
        }
        // 未命中：让旧章留在屏幕上，新章排好再整体替换，避免中途白屏或闪旧页。
        Task { await typeset(target: index, keepPage: false, toLastPage: toLastPage) }
    }

    private func jump(toChapter offset: Int) {
        guard offset >= 0, offset < chapters.count else { return }
        showTOC = false
        openChapter(offset, toLastPage: false)
    }

    private func flashControls() {
        withAnimation(.easeInOut(duration: 0.18)) { controlsVisible = true }
    }

    // MARK: 加载与排版

    // MARK: 阅读进度

    private var positionKey: String { "reader.position.\(book.id)" }

    /// 只存「第几章 + 章内百分比」。页码会随字号和屏宽变，存绝对页码换设备就错位。
    private func savePosition() {
        guard let pager, pager.pageCount > 0 else { return }
        UserDefaults.standard.set(
            [
                "chapter": chapterIndex,
                "ratio": Double(page) / Double(pager.pageCount),
                // 总章数一起存：书架要算整本读到百分之几，不解析 epub 是拿不到的。
                "total": chapters.count
            ],
            forKey: positionKey
        )
    }

    private static func savedPosition(_ key: String) -> (chapter: Int, ratio: Double)? {
        guard let raw = UserDefaults.standard.dictionary(forKey: key),
              let chapter = raw["chapter"] as? Int,
              let ratio = raw["ratio"] as? Double else { return nil }
        return (chapter, ratio)
    }

    @MainActor
    private func load() async {
        pagerStore.updateSignature(layoutSignature)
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
            // 上次读到哪就接着读，别再从头翻一遍。
            if let saved = Self.savedPosition(positionKey),
               saved.chapter > 0 || saved.ratio > 0.001 {
                restoreRatio = saved.ratio
                restoreChapter = saved.chapter
                await typeset(target: saved.chapter, keepPage: false)
            } else {
                await typeset(target: 0, keepPage: false)
            }
        case .failure(let err):
            error = err.localizedDescription
            loading = false
        }
        AppDiagnostics.shared.log(
            "OPDS",
            "打开 \(book.title) 章数\(chapters.count) 当前章页数\(pager?.pageCount ?? 0) 错误\(error ?? "无")"
        )
    }

    /// 打开一个章节：缓存命中就立刻换上，否则只排这一章，排完顺手预取前后两章。
    @MainActor
    private func typeset(target: Int?, keepPage: Bool, toLastPage: Bool = false) async {
        guard !chapters.isEmpty, pageSize.width > 100, pageSize.height > 100 else { return }
        let index = min(max(target ?? chapterIndex, 0), chapters.count - 1)
        let previousPage = page

        // 已经在排这一章：直接等它排完，重入只会把上一次的结果作废，画面反而更慢。
        if typesetting, pendingChapter == index { return }

        if let cached = pagerStore.pager(for: index) {
            typesetting = false
            pendingChapter = nil
            apply(cached, index: index, keepPage: keepPage, toLastPage: toLastPage, previousPage: previousPage)
            prefetch(around: index)
            return
        }

        typesetSeq += 1
        let seq = typesetSeq
        let chapter = chapters[index]
        let signature = layoutSignature

        typesetting = true
        pendingChapter = index
        let built = await buildPager(
            chapter: chapter,
            size: pageSize,
            pointSize: CGFloat(fontSize),
            color: UIColor(hex: isDark ? 0xE8E3D8 : 0x191712)
        )

        // 先入库再判序列号：就算这次请求已被新的取代，排版结果也别浪费，下次翻回来直接命中。
        pagerStore.store(built, for: index, signature: signature)
        guard seq == typesetSeq else { return }
        apply(built, index: index, keepPage: keepPage, toLastPage: toLastPage, previousPage: previousPage)
        typesetting = false
        pendingChapter = nil
        prefetch(around: index)
    }

    @MainActor
    private func apply(_ built: ChapterPager, index: Int, keepPage: Bool, toLastPage: Bool, previousPage: Int) {
        chapterIndex = index
        pager = built
        if toLastPage {
            page = max(built.pageCount - 1, 0)
        } else if let ratio = restoreRatio, built.pageCount > 0 {
            page = min(Int((Double(built.pageCount) * ratio).rounded(.down)), built.pageCount - 1)
            restoreRatio = nil
            restoreChapter = nil
        } else if keepPage {
            page = min(previousPage, max(built.pageCount - 1, 0))
        } else {
            page = 0
        }
    }

    @MainActor
    private func buildPager(chapter: EPUBChapter, size: CGSize, pointSize: CGFloat, color: UIColor) async -> ChapterPager {
        await Task.detached(priority: .userInitiated) { () -> ChapterPager in
            let instance = ChapterPager()
            instance.build(
                title: chapter.title,
                text: chapter.text,
                fontSize: pointSize,
                pageSize: size,
                textColor: color
            )
            return instance
        }.value
    }

    /// 后台把后一章、后两章、前一章先排好，翻过去时直接取。
    /// 低优先级串行跑，不抢当前章的排版。
    private func prefetch(around index: Int) {
        prefetchTask?.cancel()
        let targets = [index + 1, index + 2, index - 1]
            .filter { $0 >= 0 && $0 < chapters.count && pagerStore.pager(for: $0) == nil }
        guard !targets.isEmpty else { return }

        let store = pagerStore
        let signature = layoutSignature
        let snapshot = chapters
        let size = pageSize
        let pointSize = CGFloat(fontSize)
        let color = UIColor(hex: isDark ? 0xE8E3D8 : 0x191712)

        prefetchTask = Task { @MainActor in
            for target in targets {
                if Task.isCancelled { return }
                let chapter = snapshot[target]
                let built = await Task.detached(priority: .utility) { () -> ChapterPager in
                    let instance = ChapterPager()
                    instance.build(
                        title: chapter.title,
                        text: chapter.text,
                        fontSize: pointSize,
                        pageSize: size,
                        textColor: color
                    )
                    return instance
                }.value
                if Task.isCancelled { return }
                store.store(built, for: target, signature: signature)
            }
        }
    }
}

/// 已排好版的分页器缓存：切章直接取，不用等重新排版。
/// 字号、底色、屏幕尺寸一变，签名就不匹配，缓存整体作废。
/// 只在主线程读写（阅读器视图与它的预取任务都在主 actor 上）。
final class ChapterPagerStore {
    private var cache: [Int: ChapterPager] = [:]
    private var order: [Int] = []
    private let limit = 6
    private(set) var signature: String = ""

    func updateSignature(_ value: String) {
        guard value != signature else { return }
        signature = value
        cache.removeAll()
        order.removeAll()
    }

    func pager(for index: Int) -> ChapterPager? {
        guard let value = cache[index] else { return nil }
        if let position = order.firstIndex(of: index) {
            order.remove(at: position)
            order.append(index)
        }
        return value
    }

    func store(_ pager: ChapterPager, for index: Int, signature value: String) {
        guard value == signature else { return }
        cache[index] = pager
        order.removeAll { $0 == index }
        order.append(index)
        while order.count > limit {
            cache.removeValue(forKey: order.removeFirst())
        }
    }
}
