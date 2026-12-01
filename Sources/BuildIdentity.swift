import SwiftUI
import UIKit

enum BuildIdentity {
    private static let info = Bundle.main.infoDictionary ?? [:]

    static let appVersion = info["CFBundleShortVersionString"] as? String ?? "未知"
    static let buildNumber = info["CFBundleVersion"] as? String ?? "LOCAL"
    static let internalVersion = "DEV-\(buildNumber)"
    static let commit: String = {
        let value = (info["InternalGitCommit"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? "LOCAL" : String(value.prefix(7))
    }()

    static var copyText: String {
        "HLS 下载器\n应用版本：\(appVersion)\n内部版本：\(internalVersion)\n构建编号：\(buildNumber)\nGit Commit：\(commit)"
    }

    static func copyToPasteboard() {
        UIPasteboard.general.string = copyText
    }
}

struct BuildIdentityBadge: View {
    var body: some View {
        Button(action: BuildIdentity.copyToPasteboard) {
            VStack(spacing: 3) {
                Text("内部版本 \(BuildIdentity.internalVersion)")
                    .font(.caption.weight(.medium).monospaced())
                Text("Commit \(BuildIdentity.commit) · 点击复制构建信息")
                    .font(.caption2.monospaced())
            }
            .foregroundStyle(.secondary)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("复制构建信息")
    }
}

/// 下载能力说明的统一数据源：设置页「下载与转封装」与「检查更新」页都从这里取，
/// 以后支持范围变化只改这里，不会出现两个页面各说一套。
///
/// 这里只给数据和一行渲染，不给整段多行视图：`List` 只把 `ForEach`/`Group` 拆成多行，
/// 把多个 `Label` 包进一个自定义 View 会被当成一行堆叠；单行 View 放在 `ForEach` 里是安全的。
enum DownloadCapabilities {
    /// 三态而不是布尔：原来的「尽力尝试」是空心勾，不能和完整支持混成一种。
    enum Support {
        case full          // 完整支持：实心勾
        case bestEffort    // 尽力尝试：空心勾
        case unsupported   // 不支持：叉号并置灰
    }

    struct Item: Identifiable {
        let title: String
        let support: Support
        var id: String { title }
    }

    static let items: [Item] = [
        Item(title: "HLS VOD 播放列表", support: .full),
        Item(title: "AES-128 加密", support: .full),
        Item(title: "TS 兼容播放（VLC）", support: .full),
        Item(title: "TS 无损封装 MP4（尽力尝试）", support: .bestEffort),
        Item(title: "直播 / DRM / SAMPLE-AES", support: .unsupported),
    ]
}

/// 能力表的一行，只在「下载与转封装」页展示，图标与置灰规则只有一份。
struct DownloadCapabilityRow: View {
    let item: DownloadCapabilities.Item

    var body: some View {
        switch item.support {
        case .full:
            Label(item.title, systemImage: "checkmark.circle.fill")
        case .bestEffort:
            Label(item.title, systemImage: "checkmark.circle")
        case .unsupported:
            Label(item.title, systemImage: "xmark.circle")
                .foregroundStyle(.secondary)
        }
    }
}
