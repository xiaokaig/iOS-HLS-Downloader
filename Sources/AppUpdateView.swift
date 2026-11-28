import SwiftUI
import UIKit

private struct PublishedAppVersion: Decodable {
    let version: String
    let build: String
    let releaseNotes: String
    let otaUrl: String
    let publishedAt: String?
}

@MainActor
struct AppUpdateView: View {
    private let manifestURL = URL(string: "https://alist.xiaokaig.top/d/iOS-HLS-Downloader/latest.json")!
    @State private var latest: PublishedAppVersion?
    @State private var isChecking = false
    @State private var status = "点击按钮检查最新版本"
    @State private var errorMessage: String?

    private var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "未知"
    }

    private var currentBuild: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
    }

    private var hasUpdate: Bool {
        guard let latest else { return false }
        let remoteBuild = Int(latest.build) ?? 0
        let localBuild = Int(currentBuild) ?? 0
        return remoteBuild > localBuild
    }

    var body: some View {
        List {
            Section("当前版本") {
                LabeledContent("版本", value: currentVersion)
                LabeledContent("构建号", value: currentBuild)
            }
            Section("最新版本") {
                if let latest {
                    LabeledContent("版本", value: latest.version)
                    LabeledContent("构建号", value: latest.build)
                    if !latest.releaseNotes.isEmpty {
                        Text(latest.releaseNotes)
                            .font(.subheadline)
                            .textSelection(.enabled)
                    }
                    if hasUpdate {
                        Button {
                            openOTA()
                        } label: {
                            Label("立即更新", systemImage: "arrow.down.circle.fill")
                                .frame(maxWidth: .infinity, alignment: .center)
                        }
                    } else {
                        Label("当前已是最新版本", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                } else {
                    Text(status).foregroundStyle(.secondary)
                }
                if let errorMessage {
                    Text(errorMessage).font(.caption).foregroundStyle(.red)
                }
            }
            Section {
                Button {
                    Task { await checkForUpdates() }
                } label: {
                    HStack {
                        Spacer()
                        if isChecking {
                            ProgressView().padding(.trailing, 8)
                            Text("正在检查…")
                        } else {
                            Label("检查更新", systemImage: "arrow.clockwise")
                        }
                        Spacer()
                    }
                }
                .disabled(isChecking)
            }
        }
        .navigationTitle("检查更新")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func checkForUpdates() async {
        isChecking = true
        errorMessage = nil
        defer { isChecking = false }
        do {
            var request = URLRequest(url: manifestURL)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = 15
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw URLError(.badServerResponse)
            }
            let decoded = try JSONDecoder().decode(PublishedAppVersion.self, from: data)
            guard URL(string: decoded.otaUrl)?.scheme == "itms-services" else {
                throw URLError(.cannotParseResponse)
            }
            latest = decoded
            status = "检查完成"
        } catch {
            errorMessage = "检查更新失败：\(error.localizedDescription)"
        }
    }

    private func openOTA() {
        guard let latest, let url = URL(string: latest.otaUrl) else { return }
        UIApplication.shared.open(url)
    }
}
