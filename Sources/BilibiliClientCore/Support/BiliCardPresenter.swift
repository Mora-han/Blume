import SwiftUI
#if os(iOS)
import UIKit
#endif

#if os(iOS)
/// 以**居中卡片**呈现一张 SwiftUI 视图，并自带上下拖动与弹性反馈（iPad 用）。
///
/// 为什么不直接用 SwiftUI 的 `.sheet`：本 App 的根是 `TabView`（iPad 上
/// `sidebarAdaptable` 落成 `UITabBarController`），这套层级里 `.sheet` 会被呈现成
/// **整页** page sheet——`.presentationSizing(.fitted)` / `.form` 都被忽略
/// （13 吋 iPad 实测：铺满全屏，不是卡片）；`.presentationDetents([.height])` 虽然生效，
/// 但那是**贴着屏幕底边**升起的高度板，也不是「屏幕中间的卡片」。
///
/// 为什么也不用 `UIModalPresentationStyle.formSheet`：iPad 上的 formSheet 是**锁死**的
/// ——没有抓手、不接受下拉关闭、位置固定不动。用户要的是 App Store 账户卡那种
/// 「居中、能上下拖、松手回弹」的卡片，所以这里自己做一层 `.custom` 呈现：
///
/// - **居中**：卡片 frame 由容器定心算出来，不依赖系统；
/// - **跟手拖动**：向下 1:1 跟手，**向上**带阻尼（拖不太动，与系统 sheet 一致）；
/// - **松手丝滑**：按「拖过 1/4 卡高」或「向下甩得够快」判关闭，其余弹簧回位；
/// - **遮罩同步**：透明度随拖拽进度变化。
struct BiliCardPresenter<Card: View>: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    /// 卡片期望尺寸（屏幕放不下时按容器收敛）。
    var preferredSize: CGSize
    @ViewBuilder var card: () -> Card

    func makeUIViewController(context: Context) -> PresenterViewController {
        PresenterViewController()
    }

    func updateUIViewController(_ controller: PresenterViewController, context: Context) {
        controller.preferredSize = preferredSize
        controller.cardBuilder = { AnyView(card()) }
        controller.sync(isPresented: isPresented, binding: $isPresented)
    }

    final class PresenterViewController: UIViewController {
        var preferredSize: CGSize = CGSize(width: 540, height: 640)
        var cardBuilder: (() -> AnyView)?
        /// 上一次同步的目标状态：`updateUIViewController` 会因很多无关刷新被调用，
        /// 只在状态真的翻转时才呈现/收起（否则会重复 present 同一个控制器）。
        private var presented = false
        /// 正在收尾：避免「关闭动画没走完又要打开」时被系统丢弃。
        private var isDismissing = false
        private var presentationBinding: Binding<Bool>?

        private lazy var transition = CardTransition { [weak self] in
            self?.presented = false
            self?.presentationBinding?.wrappedValue = false
        }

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
            host.modalPresentationStyle = .custom
            host.transitioningDelegate = transition
            present(host, animated: true)
        }

        private func dismissCard() {
            isDismissing = true
            dismiss(animated: true) { [weak self] in
                self?.isDismissing = false
            }
        }
    }
}

extension View {
    /// 以居中卡片呈现视图：居中、可上下拖、松手带弹性回位（iPad 用）。
    ///
    /// - Parameters:
    ///   - isPresented: 呈现开关；拖拽/点遮罩关闭时自动写回 `false`。
    ///   - preferredSize: 卡片期望尺寸。
    ///   - card: 卡片内容。
    func biliCard<Card: View>(isPresented: Binding<Bool>,
                              preferredSize: CGSize,
                              @ViewBuilder card: @escaping () -> Card) -> some View {
        background {
            BiliCardPresenter(isPresented: isPresented,
                              preferredSize: preferredSize,
                              card: card)
                .frame(width: 0, height: 0)
        }
    }
}

// MARK: - 转场

/// 转场代理：呈现控制器 + 出现/消失动画。
private final class CardTransition: NSObject, UIViewControllerTransitioningDelegate {
    /// 用户拖拽 / 点遮罩关闭时回调（把 SwiftUI 侧的开关写回 false）。
    private let onDismiss: () -> Void

    init(onDismiss: @escaping () -> Void) { self.onDismiss = onDismiss }

    func presentationController(forPresented presented: UIViewController,
                                presenting: UIViewController?,
                                source: UIViewController) -> UIPresentationController? {
        let controller = CardPresentationController(presentedViewController: presented,
                                                    presenting: presenting)
        controller.onDismiss = onDismiss
        return controller
    }

    func animationController(forPresented presented: UIViewController,
                             presenting: UIViewController,
                             source: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        CardAnimator(isPresenting: true)
    }

    func animationController(forDismissed dismissed: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        CardAnimator(isPresenting: false)
    }
}

/// 出现/消失：缩放 + 淡入淡出（拖拽由手势层处理，这里只管进出这一下）。
private final class CardAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    private let isPresenting: Bool

    init(isPresenting: Bool) { self.isPresenting = isPresenting }

    func transitionDuration(using context: UIViewControllerContextTransitioning?) -> TimeInterval { 0.34 }

    func animateTransition(using context: UIViewControllerContextTransitioning) {
        let container = context.containerView
        guard let target = context.view(forKey: isPresenting ? .to : .from) else {
            context.completeTransition(false)
            return
        }
        if isPresenting { container.addSubview(target) }
        target.transform = isPresenting ? CGAffineTransform(scaleX: 0.94, y: 0.94) : .identity
        target.alpha = isPresenting ? 0 : 1

        UIView.animate(withDuration: transitionDuration(using: context),
                       delay: 0,
                       usingSpringWithDamping: 0.88,
                       initialSpringVelocity: 0,
                       options: [.allowUserInteraction]) {
            if self.isPresenting {
                target.transform = .identity
                target.alpha = 1
            } else {
                target.transform = CGAffineTransform(scaleX: 0.94, y: 0.94)
                target.alpha = 0
            }
        } completion: { _ in
            target.transform = .identity
            target.alpha = 1
            context.completeTransition(!context.transitionWasCancelled)
        }
    }
}

// MARK: - 拖拽规则

/// 拖拽的纯函数规则：跟手位移、阻尼、关闭阈值、遮罩进度。
///
/// 抽出来单独放，是为了让「能拖、拖多远关、松手回不回弹」这套判断**不依赖手势环境**
/// 也能被直接验证（手势本身在模拟器/真机上的手感仍需人工过一遍）。
enum CardDragPolicy {
    /// 向上拖动时的阻尼系数（越小越拖不动）。系统 sheet 同样几乎拖不上去，
    /// 这样卡片不会飞出屏幕顶部。
    static let upwardRubberBand: CGFloat = 0.55
    /// 往下甩多快算「关闭」（pt/s）。
    static let dismissVelocity: CGFloat = 900

    /// 手势位移 → 实际卡片位移。向下 1:1 跟手，向上打折。
    static func offset(forTranslation translation: CGFloat) -> CGFloat {
        translation > 0 ? translation : translation * upwardRubberBand
    }

    /// 松手时是否关闭：拖过阈值，或往下甩得够快（甩的方向与位移同向才算）。
    static func shouldDismiss(offset: CGFloat,
                              velocity: CGFloat,
                              threshold: CGFloat,
                              dismissVelocity: CGFloat = CardDragPolicy.dismissVelocity) -> Bool {
        guard offset > 0 else { return false }
        return offset > threshold || velocity > dismissVelocity
    }

    /// 遮罩的「已拖掉多少」比例（0 = 未拖，1 = 到达关闭阈值）。
    static func maskingProgress(offset: CGFloat, threshold: CGFloat) -> CGFloat {
        guard threshold > 0 else { return 0 }
        return max(0, min(1, offset / threshold))
    }
}

// MARK: - 居中 + 遮罩 + 下拉手势

/// 居中呈现的容器：遮罩、圆角、阴影，以及**上下拖拽手势**。
///
/// 手感对齐系统 sheet：
/// - 向下 1:1 跟手；**向上**带阻尼（`0.55` 折损），拖不太动；
/// - 松手按「拖过 1/4 卡高」或「向下速度 > 900pt/s」判关闭，否则弹簧回位；
/// - 遮罩透明度随下拉进度线性变化。
private final class CardPresentationController: UIPresentationController {
    /// 卡片尺寸：默认 560×760pt（与 App Store 账户卡同量级）。实际由调用方通过
    /// `preferredSize` 指定，屏幕放不下时按容器收敛（四周至少留 48pt）。
    private var preferredSize = CGSize(width: 560, height: 760)
    private let dimming = UIView()
    /// 阴影单独一层：卡片自己 `masksToBounds` 只负责圆角裁切，直接加阴影会被裁掉。
    private let shadowLayer = CALayer()
    private var pan: UIPanGestureRecognizer?
    /// 当前拖拽位移（卡片相对居中位置的 y 偏移）。布局与手势都读它，
    /// 保证「容器重新布局」与「手指正在拖」不会各说各话。
    private var dragOffset: CGFloat = 0

    /// 拖拽 / 点遮罩关闭时回调（写回 SwiftUI 开关）。
    var onDismiss: (() -> Void)?

    /// 下拉多少算「关闭」：卡高的 1/4。
    private var dismissThreshold: CGFloat { frameOfPresentedViewInContainerView.height / 4 }
    /// 往下甩多快算「关闭」（pt/s）。与 `CardDragPolicy` 同源，避免两处各写一个数。
    private var dismissVelocity: CGFloat { CardDragPolicy.dismissVelocity }

    override var frameOfPresentedViewInContainerView: CGRect {
        guard let container = containerView else { return .zero }
        let size = CGSize(width: min(preferredSize.width, container.bounds.width - 48),
                          height: min(preferredSize.height, container.bounds.height - 48))
        return CGRect(x: (container.bounds.width - size.width) / 2,
                      y: (container.bounds.height - size.height) / 2,
                      width: size.width,
                      height: size.height)
    }

    override func presentationTransitionWillBegin() {
        guard let container = containerView else { return }
        let frame = frameOfPresentedViewInContainerView

        dimming.frame = container.bounds
        dimming.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        dimming.backgroundColor = UIColor.black.withAlphaComponent(0.28)
        dimming.alpha = 0
        dimming.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(dismissTapped)))
        container.insertSubview(dimming, at: 0)

        shadowLayer.frame = frame
        shadowLayer.backgroundColor = UIColor.clear.cgColor
        shadowLayer.shadowColor = UIColor.black.cgColor
        shadowLayer.shadowOpacity = 0.22
        shadowLayer.shadowRadius = 34
        shadowLayer.shadowOffset = CGSize(width: 0, height: 16)
        shadowLayer.shadowPath = cornerPath(for: frame.size)
        container.layer.insertSublayer(shadowLayer, above: dimming.layer)

        presentedView?.layer.cornerRadius = 30
        presentedView?.layer.cornerCurve = .continuous
        presentedView?.layer.masksToBounds = true

        installPanIfNeeded()

        presentedViewController.transitionCoordinator?.animate { _ in
            self.dimming.alpha = 1
        } completion: { _ in
            // 探针必须等转场结束：presentationTransitionWillBegin 里 presentedView
            // 还没进层级、transform 会被随后的布局覆盖（实测那时改了没效果）。
            self.applyDragProbeIfNeeded()
        }
    }

    /// `-dragCard <pt>`：呈现后把卡片按真实拖拽路径拉到指定位移并停住，用于截图验证
    /// 「跟手位移 + 遮罩淡出」这一帧。走的是与手势完全相同的 `layoutCard` + `applyDimming`，
    /// 不是另写一套。
    private func applyDragProbeIfNeeded() {
        let args = ProcessInfo.processInfo.arguments
        guard let idx = args.firstIndex(of: "-dragCard"), idx + 1 < args.count,
              let points = Double(args[idx + 1]), let presentedView else { return }
        let offset = CardDragPolicy.offset(forTranslation: CGFloat(points))
        // 动画到目标位移，让截图落在稳定的一帧（而不是立即跳变）。
        UIView.animate(withDuration: 0.5) {
            self.dragOffset = offset
            self.layoutCard(presentedView, offset: offset)
            self.applyDimming(offset: offset)
        }
    }

    override func dismissalTransitionWillBegin() {
        presentedViewController.transitionCoordinator?.animate { _ in
            self.dimming.alpha = 0
        }
    }

    override func containerViewWillLayoutSubviews() {
        guard let presentedView else { return }
        layoutCard(presentedView, offset: dragOffset)
    }

    /// 卡片的**唯一**摆放入口：基准 frame（居中） + 当前拖拽位移。
    ///
    /// 不用 `transform` 表达位移：容器布局回调（`containerViewWillLayoutSubviews`）
    /// 每次都会重设 `frame`，而 `frame` 与 `transform` 互相派生——重设 frame 会把
    /// transform 折算进去再写回，位移于是被吃掉（实测：拖拽探针下拉 120pt，
    /// 遮罩正确淡出但卡片纹丝不动）。改成直接算 frame，布局与手势写同一处状态。
    private func layoutCard(_ presentedView: UIView, offset: CGFloat) {
        let base = frameOfPresentedViewInContainerView
        presentedView.frame = base.offsetBy(dx: 0, dy: offset)
        // 阴影不跟位移走不行（会留在原地），但它的 frame 用基准值 + 同一个 offset。
        shadowLayer.frame = base.offsetBy(dx: 0, dy: offset)
        shadowLayer.shadowPath = cornerPath(for: base.size)
    }

    private func cornerPath(for size: CGSize) -> CGPath {
        UIBezierPath(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 30).cgPath
    }

    // MARK: 下拉手势

    private func installPanIfNeeded() {
        guard pan == nil, let presentedView else { return }
        let recognizer = UIPanGestureRecognizer(target: self, action: #selector(handlePan))
        recognizer.cancelsTouchesInView = false
        presentedView.addGestureRecognizer(recognizer)
        pan = recognizer
    }

    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
        guard let presentedView, let container = containerView else { return }
        let translation = recognizer.translation(in: container).y
        let velocity = recognizer.velocity(in: container).y

        switch recognizer.state {
        case .began, .changed:
            dragOffset = CardDragPolicy.offset(forTranslation: translation)
            layoutCard(presentedView, offset: dragOffset)
            applyDimming(offset: dragOffset)

        case .ended, .cancelled:
            let offset = CardDragPolicy.offset(forTranslation: translation)
            if CardDragPolicy.shouldDismiss(offset: offset,
                                            velocity: velocity,
                                            threshold: dismissThreshold,
                                            dismissVelocity: dismissVelocity) {
                dismissFromDrag(presentedView: presentedView, velocity: velocity, container: container)
            } else {
                springBack(presentedView: presentedView)
            }

        default:
            break
        }
    }

    /// 遮罩随下拉进度淡出：拖到关闭阈值时正好淡到 0。
    private func applyDimming(offset: CGFloat) {
        dimming.alpha = 1 - CardDragPolicy.maskingProgress(offset: offset, threshold: dismissThreshold)
    }

    /// 松手弹簧回位（未达阈值）。
    private func springBack(presentedView: UIView) {
        UIView.animate(withDuration: 0.42,
                       delay: 0,
                       usingSpringWithDamping: 0.82,
                       initialSpringVelocity: 0,
                       options: [.allowUserInteraction]) {
            self.dragOffset = 0
            self.layoutCard(presentedView, offset: 0)
            self.dimming.alpha = 1
        }
    }

    /// 拖过阈值：顺着速度滑出屏幕下方，再真正 dismiss。
    private func dismissFromDrag(presentedView: UIView, velocity: CGFloat, container: UIView) {
        let remaining = container.bounds.height + presentedView.frame.height
        // 速度越快动画越短，手感是「甩出去」而不是「被拖走」。
        let duration = max(0.18, min(0.32, remaining / max(velocity, 600)))
        UIView.animate(withDuration: duration, delay: 0, options: [.curveEaseIn]) {
            self.dragOffset = remaining
            self.layoutCard(presentedView, offset: remaining)
            self.dimming.alpha = 0
        } completion: { _ in
            self.onDismiss?()
            self.presentedViewController.dismiss(animated: false)
        }
    }

    /// 点遮罩关闭：把开关一并写回 false（否则状态停在「已呈现」，下次不再弹出）。
    @objc private func dismissTapped() {
        onDismiss?()
        presentedViewController.dismiss(animated: true)
    }
}
#endif
