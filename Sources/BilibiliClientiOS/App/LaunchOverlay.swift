import BilibiliClientCore
import SwiftUI

/// iOS 冷启动开屏遮罩：盖在首屏之上，等首屏有结果就淡出。
///
/// 和系统启动屏（`UILaunchScreen`）分工不同，两层缺一不可：
/// - 系统启动屏覆盖「进程起到首帧之间」，只能静态显示，收不了也改不了；
/// - 这一层覆盖「首帧起到首屏数据到位之间」——这段时间首屏还是骨架屏，遮罩负责把它盖住。
///
/// 底色与系统启动屏引用**同一份**颜色资源（`LaunchBackground`），logo 也都是
/// `LaunchLogo`、宽度按同一个常量：启动屏 → 遮罩 → 首屏 三次交接底色与 logo 位置完全一致，
/// 所以看到的是「logo 淡出、内容浮上来」，而不是三次闪一下。
struct LaunchOverlay: View {
    @ObservedObject private var readiness = LaunchReadiness.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 本次进程内是否已经收过遮罩。初值直接取共享信号：SwiftUI 可能因为场景重建再造一次
    /// 这个视图（那时信号早已置位），遮罩不该在会话中途又冒出来盖住内容。
    @State private var finished: Bool

    init() {
        _finished = State(initialValue: LaunchReadiness.shared.firstScreenSettled)
    }

    var body: some View {
        if !finished {
            ZStack {
                Color("LaunchBackground", bundle: .main)
                    .ignoresSafeArea()

                Image("LaunchLogo", bundle: .main)
                    .resizable()
                    .scaledToFit()
                    .frame(width: Self.logoWidth)
            }
            .transition(.opacity)
            // 纯装饰：VoiceOver 不该念到开屏上的东西
            .accessibilityHidden(true)
            .onChange(of: readiness.firstScreenSettled) { _, settled in
                guard settled else { return }
                withAnimation(reduceMotion ? .linear(duration: 0.12) : .easeOut(duration: 0.28)) {
                    finished = true
                }
            }
        }
    }

    /// 居中 logo 的显示宽度。必须与 `assets/LaunchScreen.xcassets/LaunchLogo.imageset`
    /// 里 @1x 那张图的像素宽度一致：系统启动屏按图片自身尺寸（像素 ÷ scale）铺，这里是
    /// 显式指定宽度，两边对不上就会在交接时看到 logo 一跳。
    private static let logoWidth: CGFloat = 140
}
