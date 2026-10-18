import SwiftUI

struct MediaListRow: View {
    let coverURL: String
    let title: String
    let line2: String
    let line3: String
    var durationText: String?
    var progress: Double?
    /// 封面所属视频的 bvid：只有视频条目才给，用来接 hero 转场
    /// （iOS 15 的卡片 → 详情 zoom，见 `HeroZoomTransition`）。直播、动态等条目留空。
    var bvid: String?
    var body: some View {
        HStack(spacing: 12) {
            ZStack(alignment: .bottomTrailing) {
                RemoteImage(url: Formatters.https(coverURL), variant: .card)
                    .frame(width: 132, height: 78)
                    .cornerRadius(10, style: .circular)
                if let durationText {
                    Text(durationText)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 5))
                        .foregroundStyle(.white)
                        .padding(5)
                }
            }
            // hero 转场的源：圆角与封面的 `.cornerRadius(10)` 一致
            .heroCoverAnchor(bvid, cornerRadius: 10)

            VStack(alignment: .leading, spacing: 5) {
                Text(title)
                    .font(.callout.weight(.medium))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .foregroundStyle(.primary)
                Text(line2)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(line3)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                if let progress, progress > 0 {
                    ProgressView(value: min(progress, 1))
                        .tint(.pink)
                        .scaleEffect(y: 0.7)
                }
            }

            Spacer()
        }
        .padding(10)
        .contentCard(cornerRadius: 14)
        .hoverScale(scale: 1.01, cornerRadius: 14)
        // 同 `VideoCardView`：登记封面，详情页首帧就能铺上（见 `VideoCoverCache`）
        .onAppear { VideoCoverCache.shared.store(bvid: bvid ?? "", pic: coverURL) }
    }
}
