#if os(iOS)
import Hero
import SwiftUI
import UIKit

/// 卡片在窗口坐标里的矩形：点开时交给 Hero 当放大起点（见 `DynamicCardView`）。
struct DynamicCardFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        value = nextValue()
    }
}

/// 图文动态卡片 → 详情页的 App Store Today 式转场。
///
/// 用 Hero（`ThirdParty/Hero`，MIT）做动画，而不用 `navigationTransition(.zoom)`：
/// 后者是 iOS 18 才有的 API，iOS 15~17 会直接退化成横向 push。
///
/// 实现方式：
/// - 详情页装进一个 `UIHostingController` 里，**整页**作为 Hero 的动画对象：
///   呈现时从卡片所在的矩形（`cardFrame`）按比例放大到整屏，圆角 18 → 0，
///   用 Hero 的 spring 曲线；关闭时反向缩回卡片矩形。
/// - `heroModalAnimationType = .none`：不要 Hero 默认的淡入/滑入，几何全由
///   `hero.modifiers` 里的 `.beginWith` 决定（与 Hero 官方 App Store 卡片示例
///   里「.none + 自己给 modifier」是同一套路）。
/// - 交互式返回：页面顶部往下拖（内容在顶部时）走 `Hero.shared.update/finish/cancel`，
///   托动手感与 App Store 一致；页面里有「关闭」按钮作为兜底。
///
/// 为什么不是「卡片里的图片自己长大」：那需要卡片和详情页里的图片都是**真实的
/// UIKit 视图**（`UIImageView.hero.id` 配对）。本 App 的卡片与详情页都是 SwiftUI，
/// 没有可配对的 UIView；整页缩放是这套技术栈下最接近的形态，且同样能拖回去。
@MainActor
final class DynamicHeroPresenter: NSObject, ObservableObject {
    static let shared = DynamicHeroPresenter()

    /// 当前展开的动态 id；nil 表示没有呈现层。
    @Published private(set) var presentedID: String?

    private weak var hosting: HeroHostingController?
    private weak var pageView: UIView?
    private weak var scrollView: UIScrollView?

    /// 展开一条动态。`cardFrame` 是卡片在窗口坐标里的矩形（SwiftUI `.global`）。
    func present(id: String, cardFrame: CGRect) {
        guard presentedID == nil, !id.isEmpty else { return }
        guard let window = Self.keyWindow(),
              let presenter = Self.topmostViewController(in: window) else { return }

        let page = HeroHostingController(
            rootView: DynamicHeroDetailPage(id: id, onClose: { [weak self] in self?.dismiss() })
        )
        page.onDisappear = { [weak self] in
            guard let self, self.presentedID == id else { return }
            self.presentedID = nil
            self.pageView = nil
            self.scrollView = nil
            self.hosting = nil
        }
        page.modalPresentationStyle = .fullScreen
        page.view.backgroundColor = .systemBackground

        // Hero：整页从卡片矩形放大到位。
        page.isHeroEnabled = true
        page.heroModalAnimationType = .none
        let screen = window.bounds
        let scale = min(max(cardFrame.width / max(screen.width, 1), 0.2), 1)
        let dx = cardFrame.midX - screen.midX
        let dy = cardFrame.midY - screen.midY
        page.view.hero.modifiers = [
            .beginWith(modifiers: [.scale(scale), .translate(x: dx, y: dy), .cornerRadius(18)]),
            .cornerRadius(0),
            .spring(stiffness: 250, damping: 25),
        ]

        presentedID = id
        hosting = page
        pageView = page.view
        presenter.present(page, animated: true) { [weak self] in
            self?.attachDismissGesture()
        }
    }

    func dismiss() {
        guard let hosting else { return }
        hosting.dismiss(animated: true)
    }

    // MARK: - 交互式返回

    private func attachDismissGesture() {
        guard let pageView else { return }
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.delegate = self
        pan.cancelsTouchesInView = false
        pageView.addGestureRecognizer(pan)
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard let pageView else { return }
        let translation = gesture.translation(in: pageView)
        switch gesture.state {
        case .began:
            // Hero 的交互式转场由「先发起 dismiss、再逐帧喂进度」驱动
            dismiss()
        case .changed:
            Hero.shared.update(translation.y / max(pageView.bounds.height, 1))
        default:
            let velocity = gesture.velocity(in: pageView)
            let progress = (translation.y + velocity.y) / max(pageView.bounds.height, 1)
            if progress > 0.35 {
                Hero.shared.finish()
            } else {
                Hero.shared.cancel()
            }
        }
    }

    // MARK: - 查找

    private static func keyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.flatMap(\.windows).first(where: \.isKeyWindow)
            ?? scenes.flatMap(\.windows).first
    }

    private static func topmostViewController(in window: UIWindow) -> UIViewController? {
        var top = window.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }

    /// SwiftUI 的 ScrollView 底下是 UIScrollView：找到它才能判断「内容是否在顶部」。
    private static func firstScrollView(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView { return scroll }
        for subview in view.subviews {
            if let scroll = firstScrollView(in: subview) { return scroll }
        }
        return nil
    }
}

extension DynamicHeroPresenter: UIGestureRecognizerDelegate {
    /// 只在「内容在顶部 + 手指往下划」时接管，否则把手势留给页面滚动。
    func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard let pan = gesture as? UIPanGestureRecognizer, let pageView else { return false }
        let velocity = pan.velocity(in: pageView)
        guard velocity.y > 0, abs(velocity.y) > abs(velocity.x) else { return false }
        // 懒查一次：呈现完成时 SwiftUI 的 UIScrollView 可能还没挂进来
        if scrollView == nil { scrollView = Self.firstScrollView(in: pageView) }
        guard let scrollView else { return true }
        return scrollView.contentOffset.y <= 1
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }
}

/// 详情页宿主：离开屏幕时回调，供 presenter 清理状态。
final class HeroHostingController: UIHostingController<DynamicHeroDetailPage> {
    var onDisappear: (() -> Void)?

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        onDisappear?()
    }
}

/// 呈现层里的详情页：独立导航栈（详情页内的「查看原动态」等 push 仍在层内完成）+ 左上角关闭。
struct DynamicHeroDetailPage: View {
    let id: String
    let onClose: () -> Void

    @State private var path: [AppRoute] = []
    @State private var programmatic: AppRoute?
    @StateObject private var visibility = TabVisibility()
    @Namespace private var navHeroNS

    var body: some View {
        BiliNavigationStack(path: $path,
                            programmatic: $programmatic,
                            vis: visibility,
                            heroNS: navHeroNS) {
            DynamicDetailView(id: id)
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button(action: onClose) {
                            Image(systemName: "xmark")
                        }
                        .accessibilityLabel("关闭")
                    }
                }
        }
        .environmentObject(visibility)
        .background(Color(.systemBackground))
    }
}
#endif
