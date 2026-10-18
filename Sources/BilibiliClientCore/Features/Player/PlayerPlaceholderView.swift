import SwiftUI

/// 播放区占位态（16:9 黑底 + 图标/文案 + 可选重试）。
///
/// 视频播放页与直播间详情页原本各抄一份「加载中 / 未开播 / 加载失败」的黑底占位，
/// 图标、文案、重试按钮的样式全靠人工对齐（`LivePlayerSurface` 里还曾有第三份，
/// 那份永远走不到，已删）。这里收口成一份，两页共用。
struct PlayerPlaceholderView: View {
    enum Content {
        /// 连接中：转圈 + 一行说明
        case loading(String)
        /// 未开播：图标 + 标题 + 副文案
        case offline(icon: String, title: String, subtitle: String?)
        /// 加载失败：图标 + 标题 + 错误详情 + 重试
        case failed(icon: String, title: String, detail: String?, retry: () async -> Void)
    }

    let content: Content

    /// 底色档位：纯黑底用系统次级色；铺了封面（`PlayerPosterView`）就换成白色 ——
    /// 浅色封面上那层次级灰几乎看不见。
    var tone: Tone = .page

    enum Tone {
        case page
        case overMedia
    }

    private var primaryColor: Color {
        tone == .overMedia ? .white : .primary
    }

    private var secondaryColor: Color {
        tone == .overMedia ? Color.white.opacity(0.82) : .secondary
    }

    var body: some View {
        switch content {
        case .loading(let title):
            VStack(spacing: 10) {
                ProgressView()
                    .tint(tone == .overMedia ? .white : nil)
                Text(title)
                    .font(.caption)
                    .foregroundStyle(secondaryColor)
                    // 封面是照片，压暗之后仍可能是一块浅色底：给白字补一点投影保证可读
                    .shadow(color: .black.opacity(tone == .overMedia ? 0.45 : 0), radius: 4)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case let .offline(icon, title, subtitle):
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.largeTitle)
                    .foregroundStyle(secondaryColor)
                Text(title).font(.headline).foregroundStyle(primaryColor)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(secondaryColor)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case let .failed(icon, title, detail, retry):
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.largeTitle)
                    .foregroundStyle(secondaryColor)
                Text(title).font(.headline).foregroundStyle(primaryColor)
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(secondaryColor)
                        .multilineTextAlignment(.center)
                }
                Button("重试") {
                    Task { await retry() }
                }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
