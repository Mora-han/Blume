import SwiftUI

/// 列表视图通用的视频行组件（推荐/热门/搜索/收藏/历史/稍后再看/UP 主页共用）。
///
/// iOS 采用无框清爽排版 + 同心 `.continuous` 圆角；macOS 保留卡片与悬停放大。
struct MediaListRow: View, Equatable {
    let coverURL: String
    let title: String
    let line2: String
    let line3: String
    var durationText: String?
    /// 播放进度 0…1（历史记录 / 稍后再看）
    var progress: Double?

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack(alignment: .bottomTrailing) {
                RemoteImage(url: Formatters.https(coverURL), variant: .card)
                    .frame(width: 140, height: 79)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                if let durationText, !durationText.isEmpty {
                    Text(durationText)
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .foregroundStyle(.white)
                        .padding(5)
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(2)
                    .foregroundStyle(.primary)

                Text(line2)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Text(line3)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)

                if let progress, progress > 0 {
                    ProgressView(value: min(max(progress, 0), 1))
                        .tint(.accentColor)
                        .frame(maxWidth: 160)
                }
            }

            Spacer(minLength: 0)
        }
        #if os(macOS)
        .padding(10)
        .contentCard(cornerRadius: 14)
        .hoverScale(scale: 1.01, cornerRadius: 14)
        #else
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        #endif
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        var parts = [title, line2, line3]
        if let durationText, !durationText.isEmpty { parts.append("时长 \(durationText)") }
        return parts.filter { !$0.isEmpty }.joined(separator: "，")
    }
}
