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
        .onAppear { scheduleAutoHide() }
        .onDisappear { hideTask?.cancel() }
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
        let text = entry.pageStreamURL.replacingOccurrences(of: "{pageNumber}", with: "\(index + 1)")
        return URLSanitizer.make(text)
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
        failed = false
        var request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 30)
        if let username, !username.isEmpty {
            let token = Data("\(username):\(password ?? "")".utf8).base64EncodedString()
            request.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
        }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let loaded = UIImage(data: data) else {
                failed = true
                return
            }
            image = loaded
        } catch {
            failed = true
        }
    }
}
