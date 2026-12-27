import SwiftUI

/// 卡片是否处于「一行两个」的紧凑排版。
private struct VideoCardCompactKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var videoCardCompact: Bool {
        get { self[VideoCardCompactKey.self] }
        set { self[VideoCardCompactKey.self] = newValue }
    }
}

/// 首页/列表视频卡片。
///
/// - **iOS / iPadOS**：极简无框信息流范式（YouTube / Apple TV 风格），封面直接满铺配 `.continuous`
///   超椭圆圆角与清爽留白，去掉多余边框与玻璃材质，最大化内容呼吸感与 120Hz 滚动帧率；
/// - **macOS**：保留桌面端实色/玻璃卡片与鼠标悬停缩放反馈。
struct VideoCardView: View, Equatable {
    let bvid: String
    let title: String
    let pic: String
    let duration: Int
    let ownerName: String
    let viewCount: Int
    var badgeText: String?
    var rank: Int?
    var relativeTime: String?
    @Environment(\.videoCardCompact) private var compact

    init(bvid: String,
         title: String,
         pic: String,
         duration: Int,
         ownerName: String,
         viewCount: Int,
         badgeText: String? = nil,
         rank: Int? = nil,
         relativeTime: String? = nil) {
        self.bvid = bvid
        self.title = title
        self.pic = pic
        self.duration = duration
        self.ownerName = ownerName
        self.viewCount = viewCount
        self.badgeText = badgeText
        self.rank = rank
        self.relativeTime = relativeTime
        VideoPreviewRegistry.register(bvid: bvid, pic: pic, title: title, ownerName: ownerName)
    }

    static func == (lhs: VideoCardView, rhs: VideoCardView) -> Bool {
        lhs.bvid == rhs.bvid
            && lhs.title == rhs.title
            && lhs.pic == rhs.pic
            && lhs.duration == rhs.duration
            && lhs.ownerName == rhs.ownerName
            && lhs.viewCount == rhs.viewCount
            && lhs.badgeText == rhs.badgeText
            && lhs.rank == rhs.rank
            && lhs.relativeTime == rhs.relativeTime
    }

    private var titleFont: Font {
        compact ? .subheadline.weight(.medium) : .callout.weight(.medium)
    }

    private var metaFont: Font {
        compact ? .caption2 : .caption
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 6 : 8) {
            thumbnail

            Text(title)
                .font(titleFont)
                .biliLineLimit(2, reservesSpace: true)
                .multilineTextAlignment(.leading)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .topLeading)

            // 确定性单次水平布局：彻底替代会触发双重测量的 `ViewThatFits`，
            // 确保双指捏合切换列数与 120Hz 快速滚动时每张卡片布局零额外试探开销。
            HStack(spacing: 4) {
                Text(metaOwnerText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if viewCount > 0 {
                    HStack(spacing: 2) {
                        Image(systemName: "play.fill")
                            .font(.system(size: compact ? 8 : 9))
                        Text(Formatters.count(viewCount))
                            .monospacedDigit()
                    }
                    .fixedSize()
                }
            }
            .font(metaFont)
            .foregroundStyle(.secondary)
        }
        #if os(macOS)
        .padding(compact ? 8 : 10)
        .contentCard()
        .hoverScale(cornerRadius: 18)
        #else
        .padding(.bottom, compact ? 4 : 6)
        .contentShape(Rectangle())
        #endif
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var metaOwnerText: String {
        let owner = ownerName.isEmpty ? "未知UP主" : ownerName
        if let relativeTime, !relativeTime.isEmpty {
            return "\(owner) · \(relativeTime)"
        }
        return owner
    }

    private var accessibilityText: String {
        var parts = [title]
        parts.append(ownerName.isEmpty ? "未知UP主" : ownerName)
        if viewCount > 0 { parts.append("\(Formatters.count(viewCount)) 次播放") }
        if duration > 0 { parts.append("时长 \(Formatters.duration(duration))") }
        if let badgeText, !badgeText.isEmpty { parts.append(badgeText) }
        return parts.joined(separator: "，")
    }

    private var thumbnail: some View {
        let radius: CGFloat = compact ? 10 : 14
        return ZStack(alignment: .bottomTrailing) {
            Color.clear
                .aspectRatio(16 / 9, contentMode: .fit)
                .overlay {
                    RemoteImage(url: Formatters.https(pic), variant: .card)
                }
                .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))

            if duration > 0 {
                Text(Formatters.duration(duration))
                    .font(.caption2.weight(.semibold))
                    .monospacedDigit()
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .foregroundStyle(.white)
                    .padding(6)
            }
        }
        .overlay(alignment: .topLeading) {
            if let badgeText, !badgeText.isEmpty {
                Text(badgeText)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.92), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .foregroundStyle(.white)
                    .padding(6)
            }
        }
        .overlay(alignment: .topTrailing) {
            if let rank {
                Text("\(rank)")
                    .font(.caption.bold())
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(rankColor(rank), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .padding(6)
            }
        }
    }

    /// 满足 WCAG AA（≥ 4.5:1）的高对比度排行徽标底色。
    private func rankColor(_ rank: Int) -> Color {
        switch rank {
        case 1: return Color(red: 0.78, green: 0.16, blue: 0.16)
        case 2: return Color(red: 0.75, green: 0.30, blue: 0.04)
        case 3: return Color(red: 0.60, green: 0.42, blue: 0.02)
        default: return .black.opacity(0.72)
        }
    }
}
