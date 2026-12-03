import SwiftUI

/// 阅读模块的统一视觉：纸底、墨字、一个朱红。所有新界面都从这里取值。
enum ReaderTheme {
    static let paper = Color(red: 0.957, green: 0.945, blue: 0.918)
    static let paperDeep = Color(red: 0.918, green: 0.898, blue: 0.851)
    static let shell = Color(red: 0.984, green: 0.976, blue: 0.957)
    static let ink = Color(red: 0.098, green: 0.090, blue: 0.071)
    static let dim = Color(red: 0.478, green: 0.447, blue: 0.388)
    static let faint = Color(red: 0.549, green: 0.522, blue: 0.467)
    static let accent = Color(red: 0.749, green: 0.239, blue: 0.157)

    static var hairline: Color { ink.opacity(0.12) }
    static var hairlineSoft: Color { ink.opacity(0.07) }
}

/// 封面：直角、投影落纸，不描边。是整个模块唯一的"画面"。
struct ReaderCover: View {
    let url: String?
    var width: CGFloat
    var height: CGFloat
    var corner: CGFloat = 1

    var body: some View {
        Group {
            AsyncImage(url: URLSanitizer.make(url ?? "")) { phase in
                if let image = phase.image {
                    image.resizable().scaledToFill()
                } else {
                    ReaderTheme.paperDeep
                        .overlay(
                            Image(systemName: "book.closed")
                                .font(.system(size: width * 0.22))
                                .foregroundStyle(ReaderTheme.faint)
                        )
                }
            }
        }
        .frame(width: width, height: height)
        .clipped()
        .background(ReaderTheme.paperDeep)
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 9, x: 0, y: 6)
    }
}

/// 网格里的封面：宽度吃满容器，固定 2:3。
struct ReaderCoverTile: View {
    let url: String?

    var body: some View {
        Group {
            AsyncImage(url: URLSanitizer.make(url ?? "")) { phase in
                if let image = phase.image {
                    image.resizable().scaledToFill()
                } else {
                    ReaderTheme.paperDeep
                        .overlay(
                            Image(systemName: "book.closed")
                                .font(.system(size: 26))
                                .foregroundStyle(ReaderTheme.faint)
                        )
                }
            }
        }
        .aspectRatio(2.0 / 3.0, contentMode: .fit)
        .frame(maxWidth: .infinity)
        .clipped()
        .background(ReaderTheme.paperDeep)
        .clipShape(RoundedRectangle(cornerRadius: 1, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 9, x: 0, y: 6)
    }
}

/// 主按钮：朱红胶囊，全宽。
struct ReaderPrimaryButton: View {
    let title: String
    var systemImage: String?
    var busy = false
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if busy {
                    ProgressView().tint(.white).controlSize(.small)
                } else if let systemImage {
                    Image(systemName: systemImage).font(.system(size: 14, weight: .medium))
                }
                Text(title).font(.system(size: 15, weight: .medium))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 48)
            .foregroundStyle(Color(red: 0.988, green: 0.973, blue: 0.945))
            .background(ReaderTheme.accent, in: Capsule())
            .shadow(color: ReaderTheme.accent.opacity(0.35), radius: 12, x: 0, y: 8)
        }
        .buttonStyle(.plain)
        .disabled(busy)
    }
}

/// 次按钮：一条发丝线围出来的空心胶囊。
struct ReaderGhostButton: View {
    let title: String
    var systemImage: String?
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                if let systemImage {
                    Image(systemName: systemImage).font(.system(size: 13))
                }
                Text(title).font(.system(size: 13))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .foregroundStyle(ReaderTheme.dim)
            .background(
                Capsule().strokeBorder(ReaderTheme.hairline, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
}

/// 圆形图标按钮：34 见方，细边。
struct ReaderIconButton: View {
    let systemImage: String
    var size: CGFloat = 34
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: size * 0.42, weight: .medium))
                .foregroundStyle(ReaderTheme.ink)
                .frame(width: size, height: size)
                .background(Circle().strokeBorder(ReaderTheme.hairline, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }
}

/// 小节标签：字距拉开的十号小字。
struct ReaderSectionLabel: View {
    let text: String
    var trailing: String?
    var trailingAction: (() -> Void)?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(text)
                .font(.system(size: 10.5, weight: .semibold))
                .tracking(1.6)
                .foregroundStyle(ReaderTheme.dim)
            Spacer(minLength: 8)
            if let trailing {
                Button(trailing) { trailingAction?() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5))
                    .foregroundStyle(ReaderTheme.faint)
            }
        }
        .padding(.horizontal, 22)
    }
}

/// OPDS 导航条目（"全部系列""最新"这类）——一行，不做卡片。
struct ReaderNavRow: View {
    let title: String
    var subtitle: String?
    var systemImage: String = "chevron.forward"

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(ReaderTheme.ink)
                    .lineLimit(2)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(ReaderTheme.dim)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.forward")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(ReaderTheme.faint)
        }
        .padding(.vertical, 13)
        .contentShape(Rectangle())
    }
}

extension View {
    /// 纸底 + 墨字，一次性套给整屏。
    func readerPaperBackground() -> some View {
        self
            .background(ReaderTheme.paper.ignoresSafeArea())
            .foregroundStyle(ReaderTheme.ink)
            .tint(ReaderTheme.accent)
    }
}
