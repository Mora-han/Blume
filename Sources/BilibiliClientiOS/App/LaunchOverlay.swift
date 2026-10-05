import BilibiliClientCore
import SwiftUI

/// iOS 冷启动开屏遮罩：盖在首屏之上，等首屏有结果就淡出。
///
/// 和系统启动屏（`UILaunchScreen`）分工不同，两层缺一不可：
/// - 系统启动屏覆盖「进程起到首帧之间」，是编译期定死的静态图，收不了也换不了；
/// - 这一层覆盖「首帧起到首屏数据到位之间」——这段时间首屏还是骨架屏，遮罩负责把它盖住。
///
/// 底色与系统启动屏引用**同一份**颜色资源（`LaunchBackground`），所以两层交接看不到闪烁。
/// 图案只在遮罩这层出现：系统启动屏放不了图，因为图案可以在「设置 → 开屏」里指定某一张或
/// 全部随机，静态图跟不上（详见 scripts/build_ios_app.sh 里 `UILaunchScreen` 的注释）。
struct LaunchOverlay: View {
    @ObservedObject private var readiness = LaunchReadiness.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 本次进程内是否已经收过遮罩。初值直接取共享信号：SwiftUI 可能因为场景重建再造一次
    /// 这个视图（那时信号早已置位），遮罩不该在会话中途又冒出来盖住内容。
    @State private var finished: Bool

    /// 这次冷启动要显示的那张；设置为「关闭」时为 nil，遮罩整个不显示。
    @State private var poster: SplashPoster?

    /// 图案的显隐。系统启动屏没有图，图案是在首帧上直接出现的，不做淡入会「跳」一下。
    @State private var posterVisible = false

    init() {
        _finished = State(initialValue: LaunchReadiness.shared.firstScreenSettled)
        _poster = State(initialValue: SplashSetting.resolve(
            UserDefaults.standard.string(forKey: SplashSetting.key)))
    }

    var body: some View {
        if !finished, let poster {
            GeometryReader { proxy in
                ZStack {
                    Color("LaunchBackground", bundle: .main)

                    Image(poster.assetName, bundle: .main)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: proxy.size.width * Self.maxWidthRatio,
                               maxHeight: proxy.size.height * Self.maxHeightRatio)
                        .opacity(posterVisible ? 1 : 0)
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
            }
            .ignoresSafeArea()
            .transition(.opacity)
            // 纯装饰：VoiceOver 不该念到开屏上的东西
            .accessibilityHidden(true)
            .task {
                // 「减弱动态效果」下不做淡入（那本来就是系统要求少动画的场景）
                guard !reduceMotion else {
                    posterVisible = true
                    return
                }
                withAnimation(.easeOut(duration: 0.22)) { posterVisible = true }
            }
            .onChange(of: readiness.firstScreenSettled) { _, settled in
                guard settled else { return }
                withAnimation(reduceMotion ? .linear(duration: 0.12) : .easeOut(duration: 0.28)) {
                    finished = true
                }
            }
        }
    }

    /// 图案的尺寸上限（相对屏幕）。五张图内容宽高比在 0.60~0.97 之间，取 `scaledToFit` 摆进
    /// 这个盒子：竖长的那几张按宽度顶格（约屏幕宽的 68%），横宽的那张（款式四）按宽度顶格
    /// 后高度只占三成，视觉重量天然不同，不做额外补偿。
    ///
    /// 宽度比例取 0.68 还有个分辨率上的原因：3x 机型上 0.68 × 1206 ≈ 820px，与素材自身的
    /// 781~938px 基本 1:1，放大不超过 1.15 倍；取 0.74 就会把 722px 的那张拉到 1.2 倍以上。
    private static let maxWidthRatio: CGFloat = 0.68
    private static let maxHeightRatio: CGFloat = 0.58
}
