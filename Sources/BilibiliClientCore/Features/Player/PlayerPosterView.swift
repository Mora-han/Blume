import SwiftUI

/// 播放盒的「封面海报」加载态：封面铺满 + 压暗 + 转圈与一行说明。
///
/// 为什么要有：从点开视频到真正出画之间隔着两段等待（详情接口、playurl + 首帧），
/// 这段时间原来是一整块纯黑，观感上像断了一下。铺上封面之后，点开卡片看到的就是
/// 这张封面，画面出来时原地切换，整段过程是连着的：
///
/// - iOS 15 的 hero 转场（`HeroZoomTransition`）正好落在这块盒子上，落地即同一张封面，
///   接缝完全消失；
/// - 换清晰度、换分P 这类「已经出过画」的短暂 loading 不要铺封面（否则画面会在封面与
///   视频之间来回闪），调用点传 `pic: nil` 即可回到原来的黑底 + 转圈。
///
/// 封面用 `.detail` 尺寸：这块盒子在 macOS / iPad 上可以到 900pt 宽，`@1280w` 才够清晰。
struct PlayerPosterView: View {
    /// 封面原始地址（接口里的 `pic`，可以是 `//i0.hdslb.com/...` 这种）；nil = 纯黑底
    let pic: String?
    /// 待机文案，与播放器自己的加载态保持一致
    var message: String = "正在加载播放地址…"

    private var coverURL: URL? {
        guard let pic, !pic.isEmpty else { return nil }
        return Formatters.https(pic)
    }

    var body: some View {
        ZStack {
            Color.black

            if let coverURL {
                RemoteImage(url: coverURL, variant: .detail)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(Color.black.opacity(0.35))
                    .clipped()
            }

            PlayerPlaceholderView(content: .loading(message),
                                  // 封面是深浅不定的照片：文字与转圈改用白色，黑色底上
                                  // 的次级灰在浅色封面里几乎看不见
                                  tone: coverURL == nil ? .page : .overMedia)
        }
    }
}
