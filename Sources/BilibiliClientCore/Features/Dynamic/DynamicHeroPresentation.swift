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

/// 详情页内容的可见性：转场期间整页内容保持透明，只让「卡片快照」这一张位图在放大，
/// 动画结束后再把真正的页面淡入。这样 Hero 全程只需要动一张 `UIImageView`，
/// 不必去快照 / 逐帧重排整棵 SwiftUI 视图树（那正是 iOS 15 上卡成幻灯片的原因）。
@MainActor
final class HeroContentVisibility: ObservableObject {
    @Published var visible = false
}

/// 图文动态卡片 → 详情页的 App Store Today 式转场（Hero 驱动，iOS 15 起可用）。
///
/// **性能约束（重点）**：Hero 的动画由主线程逐帧推进，并且会对参与动画的视图做快照。
/// 早先直接把「整页 `UIHostingController.view`」交给 Hero 缩放，iOS 15 上要快照一张
/// 整屏、还在加载评论的 SwiftUI 页面，并逐帧改它的 bounds —— 主线程忙不过来，动画
/// 掉成一秒一格。现在改成：
///
/// 1. 点卡片时把卡片区域**一次性**渲染成一张 `UIImage`；
/// 2. 源端（列表页）与目的端（详情页）各放一张 `UIImageView` 用同一个 `hero.id` 配对，
///    Hero 只缩放这张位图（GPU 合成，成本与页面复杂度无关）；
/// 3. 详情页内容全程透明，Hero 动画结束后再淡入（`HeroContentVisibility`）。
///
/// 交互式返回沿用 Hero 官方 App Store 卡片示例的做法：内容在顶部时往下拖，
/// `dismiss` 后由 `Hero.shared.update/finish/cancel` 推进进度。
@MainActor
final class DynamicHeroPresenter: NSObject, ObservableObject {
    static let shared = DynamicHeroPresenter()

    /// 当前展开的动态 id；nil 表示没有呈现层。
    @Published private(set) var presentedID: String?

    /// 一次展开的全部状态，避免散成一堆 weak 字段。
    @MainActor
    private final class Session {
        let id: String
        let image: UIImage
        let sourceView: UIImageView
        let visibility = HeroContentVisibility()
        weak var hosting: HeroDetailHostingController?
        weak var shotView: UIImageView?
        weak var pageView: UIView?

        init(id: String, image: UIImage, sourceView: UIImageView) {
            self.id = id
            self.image = image
            self.sourceView = sourceView
        }

        var heroID: String { "dynamic-card-\(id)" }
    }

    private var session: Session?
    private weak var scrollView: UIScrollView?

    // MARK: - 展开

    func present(id: String, cardFrame: CGRect) {
        guard session == nil, !id.isEmpty else { return }
        guard let window = Self.keyWindow(),
              let presenter = Self.topmostViewController(in: window),
              let image = Self.captureImage(window: window, rect: cardFrame) else { return }

        let source = UIImageView(image: image)
        source.contentMode = .scaleAspectFill
        source.clipsToBounds = true
        source.layer.cornerRadius = 18
        source.layer.cornerCurve = .continuous
        source.frame = presenter.view.convert(cardFrame, from: window)
        source.hero.id = "dynamic-card-\(id)"
        source.hero.modifiers = [.cornerRadius(18)]
        presenter.view.addSubview(source)

        let session = Session(id: id, image: image, sourceView: source)
        let page = HeroDetailHostingController(
            rootView: DynamicHeroDetailPage(id: id,
                                            visibility: session.visibility,
                                            onClose: { [weak self] in self?.dismiss() })
        )
        page.modalPresentationStyle = .fullScreen
        page.view.backgroundColor = .clear
        page.isHeroEnabled = true
        // 默认转场（淡入/滑入）全部关掉：几何只由下面这张位图的配对转场负责
        page.heroModalAnimationType = .none
        page.onVanished = { [weak self] in self?.teardown() }

        // 目的端：整屏一张同样的卡片快照，Hero 把它从卡片矩形放大到全屏
        let shot = UIImageView(image: image)
        shot.contentMode = .scaleAspectFill
        shot.clipsToBounds = true
        shot.frame = page.view.bounds
        shot.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        shot.hero.id = session.heroID
        shot.hero.modifiers = [.cornerRadius(0), .spring(stiffness: 250, damping: 25)]
        page.view.addSubview(shot)

        session.hosting = page
        session.shotView = shot
        session.pageView = page.view
        self.session = session
        presentedID = id

        presenter.present(page, animated: true) { [weak self] in
            self?.finishPresentation()
        }
    }

    /// 动画结束：撤掉放大用的位图，淡入真正的详情页内容。
    private func finishPresentation() {
        guard let session else { return }
        session.shotView?.removeFromSuperview()
        withAnimation(.easeOut(duration: 0.16)) {
            session.visibility.visible = true
        }
    }

    // MARK: - 关闭

    func dismiss() {
        guard let session, let page = session.hosting else { return }
        withAnimation(.easeIn(duration: 0.12)) {
            session.visibility.visible = false
        }
        // 反向转场需要目的端（列表页）有配对视图：源端那张快照还在，直接复用；
        // 详情页这边重新放一张同尺寸位图，让 Hero 缩回卡片。
        if session.shotView?.superview == nil {
            let shot = UIImageView(image: session.image)
            shot.contentMode = .scaleAspectFill
            shot.clipsToBounds = true
            shot.frame = page.view.bounds
            shot.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            shot.hero.id = session.heroID
            shot.hero.modifiers = [.cornerRadius(0)]
            page.view.addSubview(shot)
            session.shotView = shot
        }
        page.dismiss(animated: true)
    }

    private func teardown() {
        guard let session else { return }
        session.sourceView.removeFromSuperview()
        presentedID = nil
        scrollView = nil
        self.session = nil
    }

    // MARK: - 交互式返回

    func attachDismissGestureIfNeeded() {
        guard let pageView = session?.pageView else { return }
        guard !(pageView.gestureRecognizers ?? []).contains(where: { $0 is UIPanGestureRecognizer }) else { return }
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.delegate = self
        pan.cancelsTouchesInView = false
        pageView.addGestureRecognizer(pan)
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard let pageView = session?.pageView else { return }
        let translation = gesture.translation(in: pageView)
        switch gesture.state {
        case .began:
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

    // MARK: - 工具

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

    /// 把窗口里卡片那一片一次性画成图片（只做一次，之后都是位图动画）。
    private static func captureImage(window: UIWindow, rect: CGRect) -> UIImage? {
        guard rect.width > 1, rect.height > 1 else { return nil }
        let renderer = UIGraphicsImageRenderer(size: rect.size)
        return renderer.image { context in
            context.cgContext.translateBy(x: -rect.minX, y: -rect.minY)
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
        }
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
        guard let pan = gesture as? UIPanGestureRecognizer, let pageView = session?.pageView else { return false }
        let velocity = pan.velocity(in: pageView)
        guard velocity.y > 0, abs(velocity.y) > abs(velocity.x) else { return false }
        if scrollView == nil { scrollView = Self.firstScrollView(in: pageView) }
        guard let scrollView else { return true }
        return scrollView.contentOffset.y <= 1
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }
}

/// 详情页宿主：动画结束后装上拖拽手势；离开屏幕时通知 presenter 收尾。
final class HeroDetailHostingController: UIHostingController<DynamicHeroDetailPage> {
    var onVanished: (() -> Void)?

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // 转场结束后再挂手势：presentation 期间挂上去会和 Hero 的进度互相打架
        DynamicHeroPresenter.shared.attachDismissGestureIfNeeded()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        onVanished?()
    }
}

/// 呈现层里的详情页：独立导航栈（详情页内的「查看原动态」等 push 仍在层内完成）+ 左上角关闭。
struct DynamicHeroDetailPage: View {
    let id: String
    @ObservedObject var visibility: HeroContentVisibility
    let onClose: () -> Void

    @State private var path: [AppRoute] = []
    @State private var programmatic: AppRoute?
    @StateObject private var tabVisibility = TabVisibility()
    @Namespace private var navHeroNS

    var body: some View {
        BiliNavigationStack(path: $path,
                            programmatic: $programmatic,
                            vis: tabVisibility,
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
        .environmentObject(tabVisibility)
        .background(Color(.systemBackground).ignoresSafeArea())
        // 转场期间整页透明：屏幕上只有那张放大的卡片快照
        .opacity(visibility.visible ? 1 : 0)
    }
}
#endif
