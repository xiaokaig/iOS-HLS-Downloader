import SwiftUI

@MainActor
struct AppUpdateView: View {
    @StateObject private var updateService = AppUpdateService()

    var body: some View {
        List {
            Section("当前版本") {
                LabeledContent("版本", value: updateService.currentVersion)
                LabeledContent("构建号", value: String(updateService.currentBuild))
            }
            Section("最新版本") {
                if let latest = updateService.latest {
                    LabeledContent("版本", value: latest.version)
                    LabeledContent("构建号", value: String(latest.build))
                    if !latest.releaseNotes.isEmpty {
                        Text(latest.releaseNotes).font(.subheadline).textSelection(.enabled)
                    }
                    if let publishedAt = latest.publishedAt, !publishedAt.isEmpty {
                        LabeledContent("发布时间", value: publishedAt)
                    }
                    if updateService.hasUpdate {
                        Button { updateService.openOTA() } label: {
                            Label("立即更新", systemImage: "arrow.down.circle.fill")
                                .frame(maxWidth: .infinity, alignment: .center)
                        }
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
                .disabled(updateService.isChecking)
            }
        }
        .navigationTitle("检查更新")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if updateService.latest == nil && updateService.errorMessage == nil {
                await updateService.checkForUpdates()
            }
        }
    }
}
