import SwiftUI

/// 100% 原生远程图片视图（`BiliImages` 驱动，零第三方依赖）。
///
/// - 同步命中内存缓存时首帧直接渲染，零占位闪烁；
/// - 未命中时通过 `.task(id:)` 异步拉取与 ImageIO 后台预解码，离开视口自动取消；
/// - 首次异步落图平滑淡入（尊重系统「减弱动态效果」），滚动回看命中缓存直接显示；
/// - 彻底移除旧版 `ShownImages.keys` 永久内存泄漏与切标签 `.id(revealGeneration)` 重建 Hack。
struct RemoteImage: View {
    let url: URL?
    let variant: Formatters.ImageVariant
    let contentMode: ContentMode
    private let requestURL: URL?
    private let maxPixelSize: Int

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var loadedImage: PlatformImage?
    @State private var loadedURL: URL?
    @State private var shouldFadeIn = false

    init(url: URL?,
         variant: Formatters.ImageVariant = .card,
         contentMode: ContentMode = .fill) {
        self.url = url
        self.variant = variant
        self.contentMode = contentMode
        self.requestURL = Formatters.sized(url, variant)
        self.maxPixelSize = BiliImages.maxPixelSize(for: variant)
    }

    var body: some View {
        let target = requestURL
        let displayImage: PlatformImage? = {
            if let loadedImage, loadedURL == target {
                return loadedImage
            }
            if let target {
                return BiliImages.cachedImage(for: target)
            }
            return nil
        }()

        Color.clear
            .overlay {
                if let displayImage {
                    platformSwiftUIImage(displayImage)
                        .resizable()
                        .aspectRatio(contentMode: contentMode)
                        .transition(shouldFadeIn && !reduceMotion ? .opacity : .identity)
                } else {
                    placeholder
                }
            }
            .clipped()
            .task(id: target) {
                guard let target else {
                    loadedImage = nil
                    loadedURL = nil
                    return
                }
                if let cached = BiliImages.cachedImage(for: target) {
                    shouldFadeIn = false
                    loadedURL = target
                    loadedImage = cached
                    return
                }
                let fetched = await BiliImages.loadImage(url: target, maxPixelSize: maxPixelSize)
                guard !Task.isCancelled, let fetched else { return }
                if reduceMotion {
                    shouldFadeIn = false
                    loadedURL = target
                    loadedImage = fetched
                } else {
                    shouldFadeIn = true
                    withAnimation(.easeOut(duration: 0.22)) {
                        loadedURL = target
                        loadedImage = fetched
                    }
                }
            }
    }

    private func platformSwiftUIImage(_ image: PlatformImage) -> Image {
        #if os(iOS)
        Image(uiImage: image)
        #else
        Image(nsImage: image)
        #endif
    }

    private var placeholder: some View {
        #if os(iOS)
        Rectangle().fill(Color(uiColor: .tertiarySystemFill))
        #else
        Rectangle().fill(.quaternary.opacity(0.55))
        #endif
    }
}
