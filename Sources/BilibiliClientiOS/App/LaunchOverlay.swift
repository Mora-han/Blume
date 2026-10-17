import BilibiliClientCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// iOS 冷启动开屏遮罩：盖在首屏之上，等首屏有结果就淡出。
///
/// 系统启动屏（`UILaunchStoryboardName` → `iOSResources/LaunchScreen.storyboard`）已经画出
/// 「底色 + 图案」，这一层接着画**同一份**底色、同一张图、同一条布局规则（铺满整屏 + 等比缩放，
/// 图案在屏幕上的位置与大小完全由 `splash-art.png` 的画布留白决定），所以两层交接看不到任何
/// 变化：图案从第一帧就在，这里不需要淡入，只负责把首屏还在加载的骨架屏盖住，首屏有结果后
/// 整体淡出。
///
/// 改图的注意点：图案的占位比例烘在 `iOSResources/splash-art.png` 的画布里（图案占画布宽度
/// 的 68%，其余透明），两层都靠这条规则对齐；素材必须放在包里当散图，因为启动屏渲染器取不到
/// Assets.car 里按名字引用的图案，只能按文件名取包里的文件。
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

                #if canImport(UIKit)
                if let art = Self.art {
                    Image(uiImage: art)
                        .resizable()
                        .scaledToFit()
                }
                #endif
            }
            .ignoresSafeArea()
            .transition(.opacity)
            // 纯装饰：VoiceOver 不该念到开屏上的东西
            .accessibilityHidden(true)
            .biliOnChange(of: readiness.firstScreenSettled) { _, settled in
                guard settled else { return }
                dismiss()
            }
            .onAppear {
                // 兜底：遮罩只负责盖住「首屏还在加载」那一小段。若首屏压根不会加载
                // （例如调试用 `-tab 动态` 直接开在别的标签上，推荐流没有跑），
                // 这个信号永远不会来——超时自己收起，绝不让用户停在开屏上。
                guard !LaunchReadiness.shared.firstScreenSettled else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                    guard !LaunchReadiness.shared.firstScreenSettled else { return }
                    dismiss()
                }
            }
        }
    }

    private func dismiss() {
        withAnimation(reduceMotion ? .linear(duration: 0.12) : .easeOut(duration: 0.28)) {
            finished = true
        }
    }

    /// 图案。刻意不走 Assets.car，而是读包里的散图 `splash-art.png`：系统启动屏那一层只能
    /// 按文件名取包里的文件（从 Assets.car 按名字引用取不到），两层必须用同一份图，才不会在
    /// 交接时换图。也刻意不用 SwiftUI 的 `Image("splash-art.png")`——它解析不到包里的散文件，
    /// 得走 UIKit 自己读。
    #if canImport(UIKit)
    private static let art: UIImage? = {
        guard let path = Bundle.main.path(forResource: "splash-art", ofType: "png") else { return nil }
        return UIImage(contentsOfFile: path)
    }()
    #endif
}
