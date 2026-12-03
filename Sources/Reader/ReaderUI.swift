import SwiftUI
import UIKit

/// 阅读模块的统一视觉：纸底、墨字、一个朱红。所有新界面都从这里取值。
/// 每个色都是"随系统深浅切换"的动态色，夜间自动落到暖黑底。
enum ReaderTheme {
    static let paper = adaptive(light: 0xF4F1EA, dark: 0x12100E)
    static let paperDeep = adaptive(light: 0xEAE5D9, dark: 0x1C1917)
    static let shell = adaptive(light: 0xFBF9F4, dark: 0x1C1917)
    static let ink = adaptive(light: 0x191712, dark: 0xE8E3D8)
    static let dim = adaptive(light: 0x7A7263, dark: 0xA39C8E)
    static let faint = adaptive(light: 0x8C8577, dark: 0x8F887B)
    static let accent = adaptive(light: 0xBF3D28, dark: 0xD9533C)

    static var hairline: Color { ink.opacity(0.14) }
    static var hairlineSoft: Color { ink.opacity(0.08) }
    static var shadow: Color { Color.black.opacity(0.18) }

    static func adaptive(light: UInt32, dark: UInt32) -> Color {
        Color(uiColor: UIColor { trait in
            UIColor(hex: trait.userInterfaceStyle == .dark ? dark : light)
        })
    }
}

extension UIColor {
    convenience init(hex: UInt32) {
        self.init(
            red: CGFloat((hex >> 16) & 0xFF) / 255.0,
            green: CGFloat((hex >> 8) & 0xFF) / 255.0,
            blue: CGFloat(hex & 0xFF) / 255.0,
            alpha: 1
        )
    }
}

/// 左缘向右拖 = 返回上一层。NavigationStack 隐藏了系统导航栏时，
/// 系统的 edge-pop 手势会失效，这里补一个。
struct ReaderEdgeSwipeBack: ViewModifier {
    var action: () -> Void

    func body(content: Content) -> some View {
        content.simultaneousGesture(
            DragGesture(minimumDistance: 12, coordinateSpace: .global)
                .onEnded { value in
                    guard value.startLocation.x < 32,
                          value.translation.width > 80,
                          abs(value.translation.height) < 120 else { return }
                    action()
                }
        )
    }
}

extension View {
    func readerEdgeSwipeBack(_ action: @escaping () -> Void) -> some View {
        modifier(ReaderEdgeSwipeBack(action: action))
    }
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
        .shadow(color: ReaderTheme.shadow, radius: 9, x: 0, y: 6)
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
        .shadow(color: ReaderTheme.shadow, radius: 9, x: 0, y: 6)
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
