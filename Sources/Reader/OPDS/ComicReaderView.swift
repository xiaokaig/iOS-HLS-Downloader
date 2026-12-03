import SwiftUI
import UIKit

/// 漫画阅读：OPDS-PSE 图片流，按页拉取，不在本地留存整本。
struct ComicReaderView: View {
    let entry: OPDSEntry

    @Environment(\.dismiss) private var dismiss
    @State private var page = 0
    @State private var controlsVisible = true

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
                withAnimation(.easeInOut(duration: 0.2)) {
                    controlsVisible.toggle()
                }
            }

            if controlsVisible {
                VStack {
                    HStack {
                        Button {
                            dismiss()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 15, weight: .semibold))
                                .padding(10)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                        Spacer()
                        Text("\(page + 1) / \(pageCount)")
                            .font(.caption.monospacedDigit())
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)

                    Spacer()

                    HStack(spacing: 26) {
                        Button {
                            page = max(0, page - 1)
                        } label: {
                            Label("上一页", systemImage: "chevron.left")
                        }
                        .disabled(page == 0)

                        Button {
                            page = min(pageCount - 1, page + 1)
                        } label: {
                            Label("下一页", systemImage: "chevron.right")
                        }
                        .disabled(page >= pageCount - 1)
                    }
                    .font(.caption)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, 22)
                }
                .foregroundStyle(.white)
            }
        }
        .statusBarHidden()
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
