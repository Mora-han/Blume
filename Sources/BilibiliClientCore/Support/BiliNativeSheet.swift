import SwiftUI
#if os(iOS)
import UIKit
#endif

#if os(iOS)
/// 用**系统原生 sheet**呈现一张卡片（iPad 上呈现为居中的 form sheet）。
///
/// 刻意不自绘任何东西——呈现方式、出现动画、拖拽关闭、松手回弹、遮罩、圆角
/// 全部交给 UIKit：`UIModalPresentationStyle.formSheet` 在 iPad 上就是
/// 「屏幕正中一张卡 + 从屏幕底端滑上来」的原生形态，与 App Store 点右上角头像
/// 弹出账户卡的表现完全一致。
///
/// 之前那一版是自建的 `.custom` 呈现（自己算 frame、自绘遮罩、自接 pan 手势、
/// 自己做缩放渐显动画），看起来「从中间长出来」而不是从底部滑上来，手感也与系统
/// 有差距。用户明确要求「完全调用最原生的控件」，于是整体删掉自绘部分。
///
/// 为什么要绕开 SwiftUI 的 `.sheet`：本 App 的根是 `TabView`（iPad 上
/// `sidebarAdaptable` 落成 `UITabBarController`），这套层级里 SwiftUI 的 `.sheet`
/// 会被呈现成**整页**，`.presentationSizing(.fitted/.form)` 都被系统忽略
/// （13 吋 iPad 实测：铺满全屏）。所以这里直接给 UIKit 指定 `formSheet`，
/// 走系统自己的呈现控制器与转场动画器。
struct BiliNativeSheet<Card: View>: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    /// 卡片期望尺寸（`preferredContentSize`；超屏时由系统收敛）。
    var preferredSize: CGSize
    /// 是否允许下拉关闭（系统自带交互式关闭）。
    var allowsDragToDismiss: Bool = true
    @ViewBuilder var card: () -> Card

    func makeUIViewController(context: Context) -> PresenterViewController {
        PresenterViewController()
    }

    func updateUIViewController(_ controller: PresenterViewController, context: Context) {
        controller.preferredSize = preferredSize
        controller.allowsDragToDismiss = allowsDragToDismiss
        controller.cardBuilder = { AnyView(card()) }
        controller.sync(isPresented: isPresented, binding: $isPresented)
    }

    final class PresenterViewController: UIViewController, UIAdaptivePresentationControllerDelegate {
        var preferredSize: CGSize = CGSize(width: 560, height: 760)
        var allowsDragToDismiss = true
        var cardBuilder: (() -> AnyView)?
        /// 上一次同步的目标状态：`updateUIViewController` 会因很多无关刷新被调用，
        /// 只在状态真的翻转时才呈现/收起（否则会重复 present 同一个控制器）。
        private var presented = false
        /// 正在收尾：避免「关闭动画没走完又要打开」时被系统丢弃。
        private var isDismissing = false
        private var presentationBinding: Binding<Bool>?

        override func viewDidLoad() {
            super.viewDidLoad()
            // 宿主只是「呈现发起者」的落点，本身不参与交互。
            view.isUserInteractionEnabled = false
            view.backgroundColor = .clear
        }

        func sync(isPresented: Bool, binding: Binding<Bool>) {
            presentationBinding = binding
            guard isPresented != presented else { return }
            presented = isPresented
            if isPresented {
                presentCard()
            } else {
                dismissCard()
            }
        }

        private func presentCard() {
            // 三种情况都等下一帧再试，系统同一时刻只接受一次呈现：
            // ① 宿主还没进窗口（首帧 update 早于布局完成）；② 收尾动画未结束；
            // ③ 已经有别的呈现。
            guard view.window != nil, !isDismissing, presentedViewController == nil else {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.presented else { return }
                    self.presentCard()
                }
                return
            }
            guard let card = cardBuilder?() else { return }
            let host = UIHostingController(rootView: card)
            host.view.backgroundColor = .clear
            // **系统原生 formSheet**：iPad 上居中、从底端滑入、自带拖拽关闭与回弹。
            // 不设 transitioningDelegate，转场动画由系统提供。
            host.modalPresentationStyle = .formSheet
            host.preferredContentSize = preferredSize
            // 下拉关闭交给系统；系统拖拽关闭后要把开关写回 false。
            host.isModalInPresentation = !allowsDragToDismiss
            host.presentationController?.delegate = self
            present(host, animated: true)
        }

        private func dismissCard() {
            isDismissing = true
            dismiss(animated: true) { [weak self] in
                self?.isDismissing = false
            }
        }

        /// 用户下拉关闭 / 点外部收起：把绑定写回 false，
        /// 否则状态停在「已呈现」，下次再点入口就不再弹出。
        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            presented = false
            presentationBinding?.wrappedValue = false
        }
    }
}

extension View {
    /// 用系统原生 sheet 呈现卡片（iPad 上是居中的 form sheet，从屏幕底端滑上来）。
    ///
    /// - Parameters:
    ///   - isPresented: 呈现开关；系统拖拽关闭时会自动写回 `false`。
    ///   - preferredSize: 卡片期望尺寸（`formSheet` 居中，尺寸只影响大小）。
    ///   - card: 卡片内容。
    func biliNativeSheet<Card: View>(isPresented: Binding<Bool>,
                                     preferredSize: CGSize,
                                     @ViewBuilder card: @escaping () -> Card) -> some View {
        background {
            BiliNativeSheet(isPresented: isPresented,
                            preferredSize: preferredSize,
                            card: card)
                .frame(width: 0, height: 0)
        }
    }
}
#endif
