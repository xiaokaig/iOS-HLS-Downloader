import SwiftUI
import UIKit

// MARK: - 文件类型配色

extension DownloadFileCategory {
    /// 分类色：用在图标底、类型标签和序号徽标上，让一屏文件能靠颜色分开。
    var accent: Color {
        switch self {
        case .all: return .gray
        case .video: return .blue
        case .apps: return .purple
        case .audio: return .pink
        case .archives: return .orange
        case .documents: return .teal
        case .other: return .gray
        }
    }
}

// MARK: - 分享

struct ShareRequest: Identifiable {
    let id = UUID()
    let url: URL
}

struct FileShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

// MARK: - 已下载文件行

/// 「已下载」里的一行：类型图标（视频是缩略图）+ 两行标题 + 行尾上传。
/// 重名序号「(1)」单独渲染成徽标，标题截断也丢不掉它。
struct DownloadedFileRow: View {
    let url: URL
    let sizeText: String
    let dateText: String
    let isUploaded: Bool
    let isUploading: Bool
    let uploadProgress: Double
    let isPackaging: Bool
    /// 封装中的实时状态（"封装中 42%" / "分段转封装：3/9"），没有就是 nil。
    let packagingStatus: String?
    let onOpen: () -> Void
    let onUpload: () -> Void

    private var category: DownloadFileCategory { DownloadFileCategory.classify(url) }

    /// 把「名字 (2)」拆成主名和序号，序号交给徽标显示。
    private var nameParts: (base: String, index: Int?) {
        let raw = url.deletingPathExtension().lastPathComponent
        if raw.hasSuffix(")"), let open = raw.lastIndex(of: "("),
           let index = Int(raw[raw.index(after: open)..<raw.index(before: raw.endIndex)]) {
            let base = String(raw[..<open]).trimmingCharacters(in: .whitespaces)
            if !base.isEmpty { return (base, index) }
        }
        return (raw, nil)
    }

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onOpen) {
                HStack(spacing: 12) {
                    leading
                    VStack(alignment: .leading, spacing: 5) {
                        Text(nameParts.base)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        meta
                        if isUploading {
                            ProgressView(value: uploadProgress)
                                .progressViewStyle(.linear)
                                .tint(.blue)
                                .frame(height: 3)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(category != .video)

            Button(action: onUpload) {
                Image(systemName: uploadSymbol)
                    .font(.system(size: 18))
                    .foregroundStyle(isUploaded && !isUploading ? Color.green : Color.accentColor)
                    .frame(width: 38, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isUploading)
            .accessibilityLabel(isUploaded ? "重新上传到 AList" : "上传到 AList")
        }
        .padding(.vertical, 9)
        .padding(.horizontal, 12)
    }

    private var uploadSymbol: String {
        if isUploading { return "icloud.and.arrow.up.fill" }
        return isUploaded ? "checkmark.icloud.fill" : "icloud.and.arrow.up"
    }

    private var leading: some View {
        ZStack(alignment: .bottomTrailing) {
            Group {
                if category == .video {
                    LocalVideoThumbnail(url: url)
                } else {
                    FileTypeIcon(fileName: url.lastPathComponent)
                }
            }
            .frame(width: 64, height: 64)
            .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))

            if isUploaded {
                Text("AList")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.green))
                    .overlay(Capsule().stroke(.black.opacity(0.28), lineWidth: 0.6))
                    .offset(x: 3, y: 2)
            }

            if isPackaging {
                Image(systemName: "hourglass")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(4)
                    .background(Circle().fill(Color.orange))
                    .offset(x: 3, y: 2)
            }
        }
        .frame(width: 68, height: 68, alignment: .bottomTrailing)
    }

    private var meta: some View {
        HStack(spacing: 6) {
            Text(url.pathExtension.lowercased())
                .font(.caption2.weight(.semibold))
                .foregroundStyle(category.accent)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(category.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 4, style: .continuous))

            if let index = nameParts.index {
                Text("(\(index))")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(category.accent)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(category.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            }

            Text("\(sizeText) · \(dateText)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            if isPackaging, let packagingStatus = packagingStatus {
                Text(packagingStatus)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            }
        }
    }
}

// MARK: - 分类筛选胶囊

struct FileCategoryChips: View {
    let counts: [DownloadFileCategory: Int]
    @Binding var selection: DownloadFileCategory

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(DownloadFileCategory.allCases) { category in
                    let count = counts[category] ?? 0
                    let isSelected = selection == category
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) { selection = category }
                    } label: {
                        HStack(spacing: 5) {
                            Text(category.rawValue)
                            if count > 0 {
                                Text("\(count)")
                                    .font(.caption2.weight(.semibold))
                                    .opacity(isSelected ? 0.85 : 0.6)
                            }
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(isSelected ? Color.white : Color.primary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(
                            Capsule().fill(isSelected
                                           ? AnyShapeStyle(Color.accentColor)
                                           : AnyShapeStyle(Color(uiColor: .secondarySystemGroupedBackground)))
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }
}

// MARK: - 排序

enum FileSortOrder: String, CaseIterable, Identifiable {
    case time = "时间"
    case name = "名称"
    case size = "大小"

    var id: String { rawValue }
}

// MARK: - 分组

struct FileGroup: Identifiable {
    let title: String
    let files: [URL]
    /// Section 身份必须稳定。以前直接用 title 当 id，"共 N 个文件" 会随文件数变化，
    /// 每加一个文件 Section 就被判成"删旧建新"，同时行数也变，
    /// UICollectionView 就报 Invalid Number of Items 直接 abort。
    /// 现在聚合分组固定用 "all"，按时间分组用分组名（今天/昨天/…）。
    let id: String

    init(id: String? = nil, title: String, files: [URL]) {
        self.title = title
        self.files = files
        self.id = id ?? title
    }
}

// MARK: - 文件类型图标

/// 非视频文件的类型图标：IPA 用苹果标、APK 用安卓机器人、压缩包用拉链文档，
/// 统一做成圆角渐变底 + 白色字形。原来那颗空心方框既看不出类型也没有辨识度。
struct FileTypeIcon: View {
    let fileName: String

    private var ext: String {
        (fileName as NSString).pathExtension.lowercased()
    }

    private enum Kind {
        case ios, android, video, archive, document, audio, generic
    }

    private var kind: Kind {
        switch ext {
        case "ipa": return .ios
        case "apk", "xapk": return .android
        case "mp4", "m4v", "mov", "webm", "mkv", "avi", "flv", "ts", "m3u8": return .video
        case "zip", "rar", "7z", "tar", "gz", "bz2", "xz": return .archive
        case "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "rtf", "md",
             "csv", "pages", "numbers", "key": return .document
        case "mp3", "m4a", "aac", "wav", "flac", "ogg", "opus", "aiff": return .audio
        default: return .generic
        }
    }

    private var tint: Color {
        switch kind {
        case .ios: return Color(red: 0.09, green: 0.48, blue: 0.98)
        case .android: return Color(red: 0.20, green: 0.76, blue: 0.34)
        case .video: return Color(red: 0.30, green: 0.45, blue: 0.95)
        case .archive: return Color(red: 0.95, green: 0.56, blue: 0.16)
        case .document: return Color(red: 0.10, green: 0.60, blue: 0.58)
        case .audio: return Color(red: 0.93, green: 0.33, blue: 0.55)
        case .generic: return Color(white: 0.42)
        }
    }

    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            ZStack {
                RoundedRectangle(cornerRadius: side * 0.23, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [tint.opacity(0.98), tint.opacity(0.62)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                glyph(side: side)
            }
            .frame(width: side, height: side)
        }
    }

    @ViewBuilder
    private func glyph(side: CGFloat) -> some View {
        switch kind {
        case .ios:
            Image(systemName: "apple.logo")
                .font(.system(size: side * 0.46, weight: .medium))
                .foregroundStyle(.white)
        case .android:
            AndroidRobot(eyeColor: tint)
                .frame(width: side * 0.62, height: side * 0.62)
        case .video:
            Image(systemName: "play.rectangle.fill")
                .font(.system(size: side * 0.40, weight: .medium))
                .foregroundStyle(.white)
        case .archive:
            Image(systemName: "doc.zipper")
                .font(.system(size: side * 0.46, weight: .semibold))
                .foregroundStyle(.white)
        case .document:
            Image(systemName: "doc.text.fill")
                .font(.system(size: side * 0.42, weight: .medium))
                .foregroundStyle(.white)
        case .audio:
            Image(systemName: "music.note")
                .font(.system(size: side * 0.44, weight: .bold))
                .foregroundStyle(.white)
        case .generic:
            Image(systemName: "doc.fill")
                .font(.system(size: side * 0.42, weight: .medium))
                .foregroundStyle(.white)
        }
    }
}

/// 安卓机器人：两根天线 + 圆角方头 + 两只眼睛（眼睛挖成底色，不是白色）。
private struct AndroidRobot: View {
    let eyeColor: Color

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            ZStack {
                ForEach([-1.0, 1.0], id: \.self) { direction in
                    Capsule()
                        .fill(.white)
                        .frame(width: w * 0.06, height: h * 0.30)
                        .rotationEffect(.degrees(direction * 28))
                        .offset(x: direction * w * 0.20, y: -h * 0.26)
                }
                RoundedRectangle(cornerRadius: w * 0.24, style: .continuous)
                    .fill(.white)
                    .frame(width: w * 0.82, height: h * 0.60)
                    .offset(y: h * 0.13)
                HStack(spacing: w * 0.15) {
                    Circle().fill(eyeColor).frame(width: w * 0.075, height: w * 0.075)
                    Circle().fill(eyeColor).frame(width: w * 0.075, height: w * 0.075)
                }
                .offset(y: h * 0.09)
            }
        }
    }
}
