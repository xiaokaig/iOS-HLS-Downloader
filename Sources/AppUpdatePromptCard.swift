import SwiftUI

/// 启动时的新版本提示。
/// 之前用系统 confirmationDialog，iPhone 上是从底部升起的一张 action sheet：
/// release notes 被压成一行，按钮贴在屏幕最下沿，看着像系统警告而不是应用自己的更新提示。
/// 这里换成居中的卡片，更新内容有独立可滚动区域。
struct AppUpdatePromptCard: View {
    let version: String
    let build: Int
    let releaseNotes: String
    let publishedAt: String?
    var primaryTitle: String = "立即更新"
    let onUpdate: () -> Void
    let onLater: () -> Void

    @State private var appeared = false

    private var trimmedNotes: String? {
        let value = releaseNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.38)
                .ignoresSafeArea()
                .onTapGesture { onLater() }

            VStack(spacing: 18) {
                icon

                VStack(spacing: 5) {
                    Text("发现新版本")
                        .font(.title3.weight(.semibold))
                    Text("版本 \(version) · 构建 \(build)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if let publishedAt, !publishedAt.isEmpty {
                        Text(publishedAt)
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }

                if let notes = trimmedNotes {
                    // 不用 ScrollView：内容短的时候它会给出一块和文字高度对不上的空白底，
                    // 看着像加载失败。直接按内容撑开，超长就截断（完整说明在「检查更新」页）。
                    Text(verbatim: notes)
                        .font(.footnote)
                        .foregroundStyle(.primary.opacity(0.72))
                        .lineSpacing(4)
                        .lineLimit(10)
                        .truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 11)
                        .background(
                            Color(uiColor: .secondarySystemBackground),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                        )
                }

                VStack(spacing: 4) {
                    Button(action: onUpdate) {
                        Text(primaryTitle)
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                    }
                    .buttonStyle(.borderedProminent)
                    .clipShape(Capsule())

                    Button("稍后", action: onLater)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity)
                }
            }
            .padding(22)
            .frame(maxWidth: 340)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(0.22), radius: 30, y: 12)
            .scaleEffect(appeared ? 1 : 0.94)
            .opacity(appeared ? 1 : 0)
            .padding(.horizontal, 24)
            .onAppear {
                withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) { appeared = true }
            }
        }
    }

    private var icon: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color.blue, Color.indigo],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: 62, height: 62)
                .shadow(color: Color.blue.opacity(0.35), radius: 12, y: 6)
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(.white)
        }
    }
}
