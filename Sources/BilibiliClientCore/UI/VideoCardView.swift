import SwiftUI

/// 卡片是否处于「一行两个」的紧凑排版。
///
/// 由 `VideoFeedLayout` 在 iPhone 竖屏双列时注入：此时每张卡只有 ~161pt 宽，
/// 沿用单列的 16pt 标题与 10pt 内边距，标题每行只剩 6~7 个字、UP 主和播放量
/// 也会被挤到一起。卡片自己不认识「设置」，只读这个环境值决定用哪一档排版，
/// 这样骨架、真实卡片、以后新增的卡片变体都跟着同一处开关走。
private struct VideoCardCompactKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var videoCardCompact: Bool {
        get { self[VideoCardCompactKey.self] }
        set { self[VideoCardCompactKey.self] = newValue }
    }
}

/// 首页卡片（推荐/热门/分区排行通用），支持右上角排行序号。
struct VideoCardView: View {
    let bvid: String
    let title: String
    let pic: String
    let duration: Int
    let ownerName: String
    let viewCount: Int
    var badgeText: String?
    var rank: Int?
    @Environment(\.videoCardCompact) private var compact

    /// 标题字号：单列 16pt（callout），双列 15pt（subheadline）。
    private var titleFont: Font {
        compact ? .subheadline.weight(.medium) : .callout.weight(.medium)
    }

    /// 底部「UP 主 · 播放量」字号：双列下再收一档，避免两段文字贴在一起。
    private var metaFont: Font {
        compact ? .caption2 : .caption
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 6 : 8) {
            thumbnail

            ZStack(alignment: .topLeading) {
                // 隐藏的两行占位：短标题的卡片高度也与两行标题的卡片一致
                Text("\n")
                    .font(titleFont)
                    .lineLimit(2)
                    .hidden()
                Text(title)
                    .font(titleFont)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .foregroundStyle(.primary)
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)

            HStack(spacing: 8) {
                Text(ownerName.isEmpty ? "未知UP主" : ownerName)
                    .lineLimit(1)
                Spacer()
                if viewCount > 0 {
                    Image(systemName: "play.fill")
                    Text(Formatters.count(viewCount))
                }
            }
            .font(metaFont)
            .foregroundStyle(.secondary)
        }
        .padding(compact ? 8 : 10)
        .contentCard()
        .hoverScale(cornerRadius: 18)
    }

    private var thumbnail: some View {
        ZStack(alignment: .bottomTrailing) {
            // 封面盒子：固定 16:9，封面在盒子里 fill + 裁剪。
            //
            // 这里的 `.clipShape` 是必须的：`RemoteImage` 内部按 `.fill` 显示，
            // 源图比例与 16:9 不一致时必然要裁掉一部分。裁剪放在**盒子**上，
            // 而不是靠外层卡片的圆角去剪——外层只能裁到卡片自己的边界，
            // 裁不住一张已经溢出的图（那正是「卡片左右被吞」的观感来源）。
            Color.clear
                .aspectRatio(16 / 9, contentMode: .fit)
                .overlay {
                    RemoteImage(url: Formatters.https(pic), variant: .card)
                }
                .clipShape(RoundedRectangle(cornerRadius: compact ? 10 : 12, style: .continuous))

            if duration > 0 {
                Text(Formatters.duration(duration))
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 5))
                    .foregroundStyle(.white)
                    .padding(6)
            }
        }
        .overlay(alignment: .topLeading) {
            if let badgeText, !badgeText.isEmpty {
                Text(badgeText)
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(.pink.opacity(0.85), in: RoundedRectangle(cornerRadius: 6))
                    .foregroundStyle(.white)
                    .padding(6)
            }
        }
        .overlay(alignment: .topTrailing) {
            if let rank {
                Text("\(rank)")
                    .font(.caption.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(rankColor(rank), in: RoundedRectangle(cornerRadius: 6))
                    .padding(6)
            }
        }
    }

    private func rankColor(_ rank: Int) -> Color {
        switch rank {
        case 1: return Color(red: 0.95, green: 0.27, blue: 0.27)
        case 2: return Color(red: 0.95, green: 0.55, blue: 0.16)
        case 3: return Color(red: 0.95, green: 0.76, blue: 0.22)
        default: return .black.opacity(0.6)
        }
    }
}
