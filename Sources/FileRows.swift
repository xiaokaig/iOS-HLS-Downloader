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
                    Image(systemName: category.symbol)
                        .font(.system(size: 21))
                        .foregroundStyle(category.accent)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(category.accent.opacity(0.12))
                }
            }
            .frame(width: 56, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            if isUploaded {
                Text("AList")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.green))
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
        .frame(width: 60, height: 60, alignment: .bottomTrailing)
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
    var id: String { title }
}
