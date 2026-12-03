import SwiftUI
import UIKit

@MainActor
struct AppUpdateView: View {
    @StateObject private var updateService = AppUpdateService()
    @AppStorage("updateManifestURLOverride") private var manifestOverride = ""
    @State private var share: ShareRequest?

    var body: some View {
        List {
            Section("当前版本") {
                LabeledContent("版本", value: updateService.currentVersion)
                LabeledContent("构建号", value: String(updateService.currentBuild))
                LabeledContent("Commit", value: BuildIdentity.commit)
                LabeledContent("系统版本", value: "iOS \(UIDevice.current.systemVersion)")
            }
            Section("最新版本") {
                if let latest = updateService.latest {
                    LabeledContent("版本", value: latest.version)
                    LabeledContent("构建号", value: String(latest.build))
                    if !latest.releaseNotes.isEmpty {
                        Text(latest.releaseNotes).font(.subheadline).textSelection(.enabled)
                    }
                    if let publishedAt = updateService.publishedAtText {
                        LabeledContent("发布时间", value: publishedAt)
                    }
                    if updateService.hasUpdate {
                        if updateService.canInstallViaOTA {
                            Button {
                                updateService.openOTA()
                            } label: {
                                Label("立即更新（OTA 安装）", systemImage: "arrow.triangle.2.circlepath")
                                    .frame(maxWidth: .infinity, alignment: .center)
                            }
                            .disabled(updateService.isDownloading)
                        }
                        Button {
                            download(signed: true)
                        } label: {
                            Label(
                                updateService.canInstallViaOTA ? "下载安装包" : "下载更新包（交给签名工具）",
                                systemImage: "arrow.down.circle.fill"
                            )
                            .frame(maxWidth: .infinity, alignment: .center)
                        }
                        .disabled(updateService.isDownloading)
                    } else {
                        Label("当前已是最新版本", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                } else {
                    Text(updateService.status).foregroundStyle(.secondary)
                }
                if let error = updateService.errorMessage {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
                if updateService.isDownloading {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(updateService.status).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                Button {
                    download(signed: false)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("取未签名包")
                            Text("朋友用自己装的签名工具签完再安装")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "square.and.arrow.up")
                    }
                }
                .disabled(updateService.isDownloading)
            } header: {
                Text("给朋友")
            } footer: {
                Text("下载后弹系统分享面板：设备上装了什么签名工具就出现什么（轻松签、芒果签、Sideloadly 等），也可以先存到「文件」——本 App 的文件夹在「文件」里可见，再从签名工具里导入。")
            }
            Section {
                Button {
                    Task { await updateService.checkForUpdates() }
                } label: {
                    HStack {
                        Spacer()
                        if updateService.isChecking {
                            ProgressView().padding(.trailing, 8)
                            Text("正在检查…")
                        } else {
                            Label("检查更新", systemImage: "arrow.clockwise")
                        }
                        Spacer()
                    }
                }
                .disabled(updateService.isChecking || !updateService.isUpdateConfigured)
            }
            Section {
                TextField("填入更新源地址", text: $manifestOverride)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .font(.caption)
            } header: {
                Text("更新源")
            } footer: {
                Text("内置地址由构建时注入；没有内置时在这里填一个地址即可检查更新。")
            }
        }
        .navigationTitle("检查更新")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $share) { request in
            FileShareSheet(url: request.url)
        }
        .task {
            if updateService.latest == nil && updateService.errorMessage == nil {
                await updateService.checkForUpdates()
            }
        }
    }

    private func download(signed: Bool) {
        Task {
            if let url = await updateService.downloadPackage(unsigned: !signed) {
                share = ShareRequest(url: url)
            }
        }
    }
}
