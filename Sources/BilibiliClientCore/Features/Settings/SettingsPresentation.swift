import SwiftUI
#if os(iOS)
import UIKit
#endif

#if os(iOS)
/// 应用内设置的呈现开关（iOS）。
///
/// 两个入口共用同一个开关：顶栏齿轮（「我的」标签）与账户卡里的「设置」行。
/// 账户卡自己是一个 sheet / popover，没法在自己内部再弹一层设置——它先把自己
/// 收掉，再把开关置位交给根页去呈现，所以状态必须放在两者共同的上一层。
@MainActor
final class SettingsPresentation: ObservableObject {
    static let shared = SettingsPresentation()

    @Published var isPresented = false

    /// 从账户卡里进入设置：先收卡，等系统把 sheet/popover 的退场动画走完再弹设置。
    ///
    /// 同一帧里「关一个弹一个」在 iOS 上会被系统吞掉（新的呈现出现在正在退场的
    /// 控制器上，直接不显示），实测必须让出一拍。
    func presentFromAccountCard(dismiss: @escaping () -> Void) {
        dismiss()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 350_000_000)
            isPresented = true
        }
    }

    /// `-settings`：启动即弹出设置（截图验证用，与 `-account` 同一惯例）。
    static var launchPreview: Bool {
        ProcessInfo.processInfo.arguments.contains("-settings")
    }
}

extension View {
    /// 挂载应用内设置（全局唯一一份，挂在 `RootView` 的 TabView 上）。
    ///
    /// 两档形态，与账户卡的取舍一致：
    /// - **iPad / 规则宽度**：屏幕正中的浮动卡片（`SettingsCardPresenter`）；
    /// - **iPhone / 紧凑宽度**：系统上滑 sheet（可下拉拖走）。
    func biliSettingsSheet() -> some View {
        modifier(SettingsSheetHost())
    }
}

private struct SettingsSheetHost: ViewModifier {
    @ObservedObject private var presentation = SettingsPresentation.shared
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    /// iPad / 规则宽度：居中浮动卡片。
    private var usesCenteredCard: Bool { horizontalSizeClass == .regular }

    func body(content: Content) -> some View {
        content
            .background {
                // 卡片走自定义呈现（不可见宿主控制器），紧凑宽度下不挂载
                if usesCenteredCard {
                    SettingsCardPresenter(isPresented: $presentation.isPresented)
                        .frame(width: 0, height: 0)
                }
            }
            .sheet(isPresented: phoneSheetBinding) {
                // 显式注入：sheet 是独立呈现层，iOS 15 上不保证继承 EnvironmentObject
                // （缺了直接崩），与 macOS 的 `SystemSettingsRoot` 同一做法。
                IOSSettingsSheet()
                    .environmentObject(SessionStore.shared)
            }
            .task {
                // `-settings`：等首帧布局完成再弹。首帧就置位时会错过呈现时机
                //（与 `-account` 同一个坑），所以让出 600ms。
                guard SettingsPresentation.launchPreview, !presentation.isPresented else { return }
                try? await Task.sleep(nanoseconds: 600_000_000)
                presentation.isPresented = true
            }
    }

    /// 只在紧凑宽度下把开关接到 sheet 上：iPad 上这份绑定恒为 false，
    /// 于是居中卡片是唯一呈现者（否则同一状态会驱动两个呈现通道）。
    private var phoneSheetBinding: Binding<Bool> {
        Binding(
            get: { !usesCenteredCard && presentation.isPresented },
            set: { presented in
                if !presented, !usesCenteredCard { presentation.isPresented = false }
            }
        )
    }
}

// MARK: - iPad：屏幕正中的浮动卡片

/// 把 SwiftUI 的「居中卡片」交给 UIKit 呈现。
///
/// 为什么不用 iPad 的 `.sheet`（都在模拟器上实测过，写在仓库里免得再试）：
/// - `.presentationSizing(.fitted)` / `.form`：iPadOS 26 上被系统忽略，卡片被拉成**整页**；
/// - `.presentationDetents([.height(…)])`：生效了，但那是**贴着屏幕底边**升起的高度板，
///   不是「屏幕正中一张卡片」；
/// - `.popover`：会贴着右上角齿轮展开、尺寸被箭头位挤小；
/// - `fullScreenCover` + `.presentationBackground(.clear)`：能盖住标签栏，但透明底要
///   iOS 16.4 才有，iOS 15 上拿不到，等于两套代码两套观感。
///
/// 所以这一档用**自定义呈现**：`.custom` 的 `UIPresentationController` 自己决定
/// 卡片 frame（屏幕正中）+ 一层遮罩，iOS 13 起同一份代码、同一套观感。
private struct SettingsCardPresenter: UIViewControllerRepresentable {
    @Binding var isPresented: Bool

    func makeUIViewController(context: Context) -> PresenterViewController {
        PresenterViewController()
    }

    func updateUIViewController(_ controller: PresenterViewController, context: Context) {
        controller.sync(isPresented: isPresented)
    }

    final class PresenterViewController: UIViewController {
        private let transition = CardTransition()
        /// 上一次同步的目标状态：`updateUIViewController` 会在很多无关的刷新里被调用，
        /// 只在状态真的翻转时才呈现/收起（否则会反复 present 同一个控制器而报错）。
        private var presented = false

        override func viewDidLoad() {
            super.viewDidLoad()
            view.isUserInteractionEnabled = false
            view.backgroundColor = .clear
        }

        func sync(isPresented: Bool) {
            guard isPresented != presented else { return }
            presented = isPresented
            if isPresented {
                present()
            } else {
                dismiss(animated: true)
            }
        }

        private func present() {
            // 两种情况都等下一帧再试，系统同一时刻只接受一次呈现：
            // ① 宿主控制器还没挂进窗口（首帧 update 早于布局完成，此时 present 会被丢弃）；
            // ② 上一次的呈现还在收尾（动画未结束）。
            guard view.window != nil, presentedViewController == nil else {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.presented else { return }
                    self.present()
                }
                return
            }
            let card = UIHostingController(rootView: SettingsCard()
                .environmentObject(SessionStore.shared))
            card.view.backgroundColor = .clear
            card.modalPresentationStyle = .custom
            card.transitioningDelegate = transition
            present(card, animated: true)
        }
    }
}

/// 卡片的转场代理：呈现控制器 + 动画器。
///
/// 与 v1.10.5 那张账户卡同源（圆角 30、居中、material 底），只是按设置页的行数放大。
private final class CardTransition: NSObject, UIViewControllerTransitioningDelegate {
    func presentationController(forPresented presented: UIViewController,
                               presenting: UIViewController?,
                               source: UIViewController) -> UIPresentationController? {
        let controller = CardPresentationController(presentedViewController: presented,
                                                    presenting: presenting)
        // 点遮罩关闭时把开关打回 false，否则状态停在「已呈现」，下次点齿轮不再弹出。
        controller.onDismiss = { SettingsPresentation.shared.isPresented = false }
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

/// 居中 + 遮罩的呈现控制器。
private final class CardPresentationController: UIPresentationController {
    /// 卡片尺寸：宽 620pt（与账户卡的量法同源）；高 720pt 在 11/13 吋 iPad 上都留出
    /// 上下各约 15% 的屏幕余量，看起来是「一张卡」而不是「半个屏幕」。
    private let preferredSize = CGSize(width: 620, height: 720)
    private let dimming = UIView()
    /// 阴影：单独一层（卡片自己 `masksToBounds` 只负责圆角裁切，直接给它加阴影会被裁掉）。
    private let shadowLayer = CALayer()
    /// 点遮罩关闭（与系统 sheet 点外部收起同一手感）。
    var onDismiss: (() -> Void)?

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

        // 阴影画在卡片下方同一位置上：radius 34 / y 16 与账户卡的 SwiftUI shadow 参数一致。
        shadowLayer.frame = frame
        shadowLayer.backgroundColor = UIColor.clear.cgColor
        shadowLayer.shadowColor = UIColor.black.cgColor
        shadowLayer.shadowOpacity = 0.22
        shadowLayer.shadowRadius = 34
        shadowLayer.shadowOffset = CGSize(width: 0, height: 16)
        shadowLayer.shadowPath = UIBezierPath(roundedRect: CGRect(origin: .zero, size: frame.size),
                                              cornerRadius: 30).cgPath
        container.layer.insertSublayer(shadowLayer, above: dimming.layer)

        // 卡片本体：只管圆角裁切（阴影在上一步单独画好）
        presentedView?.layer.cornerRadius = 30
        presentedView?.layer.cornerCurve = .continuous
        presentedView?.layer.masksToBounds = true
        presentedViewController.transitionCoordinator?.animate { _ in
            self.dimming.alpha = 1
        }
    }

    override func dismissalTransitionWillBegin() {
        presentedViewController.transitionCoordinator?.animate { _ in
            self.dimming.alpha = 0
        }
    }

    override func containerViewWillLayoutSubviews() {
        guard let presentedView else { return }
        let frame = frameOfPresentedViewInContainerView
        presentedView.frame = frame
        shadowLayer.frame = frame
        shadowLayer.shadowPath = UIBezierPath(roundedRect: CGRect(origin: .zero, size: frame.size),
                                              cornerRadius: 30).cgPath
    }

    /// 点遮罩关闭：把开关一并打回 false。
    /// 只 dismiss 控制器而不动开关，会让 `SettingsPresentation.isPresented` 停在 true，
    /// 下次再点齿轮时 `sync` 判定「状态没变」而不再是呈现 —— 表现为设置再也打不开。
    @objc private func dismissTapped() {
        onDismiss?()
        presentedViewController.dismiss(animated: true)
    }
}

/// 呈现/收起动画：缩放 + 淡入淡出（与系统 sheet 的轻量感一致）。
private final class CardAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    private let isPresenting: Bool

    init(isPresenting: Bool) { self.isPresenting = isPresenting }

    func transitionDuration(using context: UIViewControllerContextTransitioning?) -> TimeInterval { 0.32 }

    func animateTransition(using context: UIViewControllerContextTransitioning) {
        let container = context.containerView
        guard let target = context.view(forKey: isPresenting ? .to : .from) else {
            context.completeTransition(false)
            return
        }
        if isPresenting { container.addSubview(target) }
        target.transform = isPresenting ? CGAffineTransform(scaleX: 0.94, y: 0.94) : .identity

        UIView.animate(withDuration: transitionDuration(using: context),
                       delay: 0,
                       usingSpringWithDamping: 0.9,
                       initialSpringVelocity: 0,
                       options: [.allowUserInteraction]) {
            target.transform = self.isPresenting ? .identity : CGAffineTransform(scaleX: 0.94, y: 0.94)
            target.alpha = self.isPresenting ? 1 : 0
        } completion: { _ in
            target.transform = .identity
            target.alpha = 1
            context.completeTransition(!context.transitionWasCancelled)
        }
    }
}

// MARK: - 卡片内容

/// 卡片本体：标题栏 + 关闭按钮 + 设置内容（系统分组列表）。
private struct SettingsCard: View {
    @ObservedObject private var presentation = SettingsPresentation.shared
    @EnvironmentObject private var session: SessionStore

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            IOSSettingsView()
                .environmentObject(session)
        }
        .background(.regularMaterial)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text("设置")
                .font(.headline)
            Spacer(minLength: 0)
            Button {
                presentation.isPresented = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 30, height: 30)
                    .background(Color.primary.opacity(0.06), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }
}
#endif
