import SwiftUI
import UIKit

/// 漫画阅读：OPDS-PSE 图片流，按页拉取，不在本地留存整本。
/// 点左右翻页，点中间出工具栏；右上角一步退出整个阅读。
struct ComicReaderView: View {
    let entry: OPDSEntry
    var onExitAll: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var page = 0
    @State private var controlsVisible = true
    @State private var hideTask: Task<Void, Never>?
    @State private var isLandscape = false

    private var pageCount: Int { max(entry.pageCount, 1) }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            TabView(selection: $page) {
                ForEach(0..<pageCount, id: \.self) { index in
                    RemoteImage(
                        url: pageURL(index),
                        username: entry.username,
                        password: entry.password
                    )
                    .tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.18)) {
                    controlsVisible.toggle()
                }
            }

            hitZones

            if controlsVisible {
                chrome
                    .transition(.opacity)
            }
        }
        .statusBarHidden(!controlsVisible)
        .onAppear {
            // 接着上次那页看；书库点进来和首页卡片点进来走同一条路。
            if page == 0, let saved = ComicHistoryStore.shared.page(for: entry.id), saved > 0 {
                page = min(saved, pageCount - 1)
            }
            scheduleAutoHide()
            prefetch(around: page)
            ComicHistoryStore.shared.touch(entry, page: page)
        }
        .onChange(of: page) { value in
            prefetch(around: value)
            ComicHistoryStore.shared.touch(entry, page: value)
        }
        .onDisappear {
            hideTask?.cancel()
            ComicHistoryStore.shared.touch(entry, page: page)
            // 只在这次真的转过方向时才复位，免得把别处的横屏也掰回来。
            if isLandscape { applyOrientation(landscape: false) }
        }
    }

    // MARK: 左右点击热区

    private var hitZones: some View {
        HStack(spacing: 0) {
            Color.clear
                .contentShape(Rectangle())
                .frame(width: 120)
                .onTapGesture { turn(-1) }

            Color.clear.frame(maxWidth: .infinity)

            Color.clear
                .contentShape(Rectangle())
                .frame(width: 120)
                .onTapGesture { turn(1) }
        }
        .ignoresSafeArea()
    }

    private func turn(_ delta: Int) {
        let target = page + delta
        guard target >= 0, target < pageCount else {
            withAnimation(.easeInOut(duration: 0.18)) { controlsVisible = true }
            hideTask?.cancel()
            hideTask = Task { try? await Task.sleep(nanoseconds: 1_600_000_000); await MainActor.run {
                withAnimation(.easeInOut(duration: 0.18)) { controlsVisible = false }
            } }
            return
        }
        withAnimation(.easeInOut(duration: 0.22)) { page = target }
        if controlsVisible {
            withAnimation(.easeInOut(duration: 0.2)) { controlsVisible = false }
        }
    }

    // MARK: 工具栏

    private var chrome: some View {
        VStack {
            HStack(spacing: 10) {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }

                Text(entry.title)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .center)

                Button {
                    toggleOrientation()
                } label: {
                    // 原来用 rectangle.portrait / rectangle.landscape 表示“切到哪个方向”，
                    // 这两个符号本身是极细的空心矩形，压在黑底上几乎看不见，看着就像按钮没了。
                    // 换成旋转箭头，语义更直接，粗细也和旁边的 X 一致。
                    Image(systemName: "rotate.right")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .rotationEffect(.degrees(isLandscape ? -90 : 0))
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }

                Button {
                    if let onExitAll {
                        onExitAll()
                    } else {
                        dismiss()
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .padding(.bottom, 18)
            .background(
                LinearGradient(
                    colors: [.black.opacity(0.72), .black.opacity(0)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea(edges: .top)
            )

            Spacer()

            VStack(spacing: 12) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Rectangle().fill(.white.opacity(0.22)).frame(height: 1.5)
                        Rectangle()
                            .fill(.white.opacity(0.9))
                            .frame(width: geo.size.width * (Double(page + 1) / Double(pageCount)), height: 1.5)
                    }
                    .frame(maxHeight: .infinity, alignment: .center)
                }
                .frame(height: 12)

                HStack {
                    Text(entry.title)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.5))
                        .lineLimit(1)
                    Spacer()
                    Text("\(page + 1) / \(pageCount)")
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.55))
                }
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 22)
            .padding(.top, 24)
            .background(
                LinearGradient(
                    colors: [.black.opacity(0), .black.opacity(0.72)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea(edges: .bottom)
            )
        }
        .overlay(alignment: .top) {
            if page == 0 {
                Text("左右轻点翻页，点中间呼出工具栏")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.4))
                    .padding(.top, 96)
            }
        }
    }

    private func scheduleAutoHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            await MainActor.run {
                withAnimation(.easeInOut(duration: 0.2)) { controlsVisible = false }
            }
        }
    }

    private func pageURL(_ index: Int) -> URL? {
        var text = entry.pageStreamURL.replacingOccurrences(of: "{pageNumber}", with: "\(index + 1)")
        // Komga 的 PSE 模板支持按宽高裁图。原图动辄几 MB，不裁一张要等好几秒；
        // 模板里没有这些占位符就替换不到，等于原样请求。
        let width = Int((UIScreen.main.bounds.width * UIScreen.main.scale).rounded())
        text = text
            .replacingOccurrences(of: "{maxWidth}", with: "\(width)")
            .replacingOccurrences(of: "{maxHeight}", with: "\(width * 2)")
        return URLSanitizer.make(text)
    }

    /// 往后预取两页、往前一页，翻过去直接命中缓存。
    private func prefetch(around index: Int) {
        let targets = [index + 1, index + 2, index - 1]
            .filter { $0 >= 0 && $0 < pageCount }
            .compactMap { pageURL($0) }
        ComicPageCache.shared.prefetch(targets, auth: authToken())
    }

    private func authToken() -> String? {
        guard let username = entry.username, !username.isEmpty else { return nil }
        return Data("\(username):\(entry.password ?? "")".utf8).base64EncodedString()
    }

    // MARK: 横竖屏

    private func toggleOrientation() {
        let next = !isLandscape
        isLandscape = next
        applyOrientation(landscape: next)
    }

    private func applyOrientation(landscape: Bool) {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: landscape ? .landscapeRight : .portrait))
        scene.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
    }
}

/// 漫画页图片缓存。TabView 只会为主角那一页起加载，相邻页不预热，翻过去就是白屏转圈。
/// 这里把解好的图按页存住，翻页直接取；同一页的并发请求也合并成一次。
@MainActor
final class ComicPageCache {
    static let shared = ComicPageCache()

    private let cache = NSCache<NSURL, UIImage>()
    private var inFlight: [URL: Task<UIImage?, Never>] = [:]

    private init() {
        // 一页几 MB，留十来页够来回翻，再多容易吃内存。
        cache.countLimit = 12
    }

    func cached(_ url: URL) -> UIImage? {
        cache.object(forKey: url as NSURL)
    }

    func image(_ url: URL, auth: String?) async -> UIImage? {
        if let hit = cache.object(forKey: url as NSURL) { return hit }
        if let running = inFlight[url] { return await running.value }

        let task = Task<UIImage?, Never> {
            var request = URLRequest(url: url, timeoutInterval: 30)
            if let auth, !auth.isEmpty {
                request.setValue("Basic \(auth)", forHTTPHeaderField: "Authorization")
            }
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let raw = UIImage(data: data) else { return nil }
            // 先解好码，别等绘制时才解，翻页那一下就不会顿。
            return raw.preparingForDisplay() ?? raw
        }
        inFlight[url] = task
        let loaded = await task.value
        inFlight[url] = nil
        if let loaded { cache.setObject(loaded, forKey: url as NSURL) }
        return loaded
    }

    func prefetch(_ urls: [URL], auth: String?) {
        Task { @MainActor in
            for url in urls where cache.object(forKey: url as NSURL) == nil {
                _ = await image(url, auth: auth)
            }
        }
    }
}

/// 需要自定义请求头的图片加载：Komga 的图片接口要 Basic Auth，AsyncImage 带不了头。
struct RemoteImage: View {
    let url: URL?
    let username: String?
    let password: String?

    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if failed {
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                    Text("这一页加载失败").font(.caption)
                }
                .foregroundStyle(.secondary)
            } else {
                ProgressView()
                    .tint(.white)
            }
        }
        .task(id: url?.absoluteString) {
            await load()
        }
    }

    private func load() async {
        guard let url else {
            failed = true
            return
        }
        if image != nil { return }
        if let cached = ComicPageCache.shared.cached(url) {
            image = cached
            return
        }
        failed = false
        let auth: String? = {
            guard let username, !username.isEmpty else { return nil }
            return Data("\(username):\(password ?? "")".utf8).base64EncodedString()
        }()
        if let loaded = await ComicPageCache.shared.image(url, auth: auth) {
            image = loaded
        } else {
            failed = true
        }
    }
}
