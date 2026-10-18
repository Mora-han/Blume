import SwiftUI

#if os(iOS)
import UIKit

/// 卡片封面 → 详情页画面盒的「App Store 式」hero 转场（**iOS 15 的原生实现**）。
///
/// ## 为什么需要它
/// iOS 18 起，SwiftUI 提供 `matchedTransitionSource` + `navigationTransition(.zoom)`
/// （见 `VideoHeroTransition.swift`）。iOS 15 没有这套 API，点卡片只能走系统默认的
/// 横向 push —— 旧档唯一还缺的那条观感对齐就是它。
///
/// 适用范围是 **iOS 15 的 `NavigationView`**：那是一条真正的 `UINavigationController`，
/// 转场会走 delegate 的 `animationControllerFor`。iOS 16/17 的 `NavigationStack` 自己
/// 包了转场（实测 push/pop 全程不询问 delegate 的 animator），所以那两个版本仍是系统
/// push —— 见 `CompatNavigation` 里的说明。iOS 18+ 有系统 zoom。
///
/// ## 为什么是「原生」而不是自绘
/// 系统那条 zoom 本身也是「源视图快照 + 从源矩形插值到目标矩形 + 圆角/阴影渐变」，
/// 只是它跑在 UIKit 的转场引擎里。这里用**同一套原生设施**复刻，不引入任何第三方库：
///
/// - `UIViewControllerAnimatedTransitioning`：UIKit 的转场协议，系统 push/pop 的同一个入口；
/// - `UINavigationControllerDelegate`：只接管「动画控制器」这一个问题，其余回调
///   原样转发给 SwiftUI 自己的 delegate（见 `HeroNavDelegateProxy`）；
/// - `UIView.resizableSnapshotView(from:afterScreenUpdates:withCapInsets:)`：
///   渲染服务器快照，视频层、图层效果都能取到；
/// - `UIView.animate(..., usingSpringWithDamping:)`：和系统 zoom 同量级的弹簧曲线。
///
/// 所以它接在系统导航里，导航栏、手势返回、生命周期全都还归 UIKit 管。
///
/// ## 端点怎么找
/// 两端各埋一个不可见、不参与交互的锚点视图（`HeroAnchorView`），转场时在视图树里
/// 按角色查找，几何直接 `convert(_:to:)` 取真实坐标——不猜任何 SwiftUI 布局常量：
///
/// | 角色 | 挂在哪 | 用途 |
/// | --- | --- | --- |
/// | `.cover(bvid:)` | 卡片封面盒子 | push 的源（按目的页 bvid 匹配）、pop 的落点 |
/// | `.page(bvid:)` | 详情页根 | pop 时读出当前页对应哪个 bvid |
/// | `.playerArea` | 详情页画面盒 | pop 的快照源（真实几何，含横屏/两栏） |
///
/// ## 降级（任何一条不满足都退回系统 push/pop，绝不因此崩）
/// - 取不到卡片锚点（列表模式的行、被回收的 cell、锚点滑出屏幕外）；
/// - 取不到窗口快照；
/// - 两栏版式（iPad 宽屏）里画面盒不通栏，几何对不上；
/// - 用户开了「减弱动态效果」；
/// - 手势驱动的返回（`interactivePopGestureRecognizer` 正在进行）：交给系统，
///   这样侧滑返回的手感一点都不变。
enum HeroZoomTransition {

    /// 这台机器上是否走自建 hero：必须**同时**满足「没有系统 zoom」（iOS 18+ 交给系统）
    /// 与「导航容器是旧档 `NavigationView`」（iOS 16/17 的 `NavigationStack` 拦不到转场，
    /// 判定依据与 `BiliNavigationStack` 选容器的那一行完全一致）。
    static var isActive: Bool {
        !BiliCompat.hasModern(.zoomTransition) && !BiliCompat.hasModern(.navigationStack)
    }

    /// 与系统 zoom 同量级的时长。push 略长（要看清封面长出来），pop 略短（收回去要快）。
    static func duration(for direction: HeroZoomAnimator.Direction) -> TimeInterval {
        direction == .push ? 0.46 : 0.40
    }

    // MARK: - 几何

    /// 详情页画面盒（播放盒）在 `nav.view` 坐标系里的矩形。
    ///
    /// 与 `VideoDetailView.playerSection` 的真实布局逐项对齐：
    /// - 顶部紧贴导航栏下沿（`playerBlock` 的 `topPadding = 0`）；
    /// - 左右通栏（iOS 的 `horizontalPadding = 0`）；
    /// - 高度由 `PlayerAspectBox` 给出（与画面盒**同一份**函数，不复制常量）。
    ///
    /// 两栏版式（iPad 宽屏）里画面盒只占左栏、不通栏，这套几何不成立 —— 返回 nil，
    /// 让转场退回系统 push。
    static func playerBoxRect(in nav: UINavigationController) -> CGRect? {
        let container: UIView = nav.view
        let bounds = container.bounds
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        if bounds.width >= 820, nav.traitCollection.horizontalSizeClass == .regular {
            return nil
        }
        let bar = nav.navigationBar
        let top: CGFloat
        if bar.isHidden || bar.frame.height < 1 {
            top = container.safeAreaInsets.top
        } else {
            top = max(bar.frame.maxY, container.safeAreaInsets.top)
        }
        let windowSize = container.window?.bounds.size ?? bounds.size
        let height = PlayerAspectBox.height(windowSize: windowSize)
        guard top < bounds.height, height > 1 else { return nil }
        return CGRect(x: 0,
                      y: top,
                      width: bounds.width,
                      height: min(height, bounds.height - top))
    }

    // MARK: - 锚点查找

    /// 深度优先收集整棵视图树里的锚点（用栈迭代，不担心递归深度）。
    static func anchors(in root: UIView) -> [HeroAnchorView] {
        var result: [HeroAnchorView] = []
        var stack: [UIView] = [root]
        while let view = stack.popLast() {
            if let anchor = view as? HeroAnchorView { result.append(anchor) }
            stack.append(contentsOf: view.subviews)
        }
        return result
    }

    /// 按 bvid 找封面锚点。列表里同一个视频可能同时存在多份（不同标签栈都保活），
    /// 所以只在这棵子树里找，并且取面积最小的那个（最内层、最精确）。
    static func coverAnchor(in root: UIView, bvid: String) -> HeroAnchorView? {
        var best: (view: HeroAnchorView, area: CGFloat)?
        for anchor in anchors(in: root) {
            guard anchor.coverBvid == bvid else { continue }
            let area = anchor.bounds.width * anchor.bounds.height
            if best == nil || area < best!.area { best = (anchor, area) }
        }
        return best?.view
    }

    static func pageAnchor(in root: UIView) -> HeroAnchorView? {
        anchors(in: root).first { $0.pageBvid != nil }
    }

    static func playerAreaAnchor(in root: UIView) -> HeroAnchorView? {
        anchors(in: root).first { $0.isPlayerArea }
    }

    // MARK: - 生成转场

    /// 决定这次 push/pop 用不用 hero；用则把快照与两端几何都准备好。
    ///
    /// 快照必须在这里取（转场开始前，屏幕上还是**出发页面**的样子）；
    /// 落点几何则留到 `animateTransition` 里现算 —— pop 的目标页那时才被挂进容器。
    static func make(nav: UINavigationController,
                     operation: UINavigationController.Operation,
                     from fromVC: UIViewController,
                     to toVC: UIViewController) -> HeroZoomAnimator? {
        guard isActive, !UIAccessibility.isReduceMotionEnabled else { return nil }
        guard let fromView = fromVC.viewIfLoaded, fromView.window != nil,
              fromView.bounds.width > 0 else { return nil }

        switch operation {
        case .push:
            // 源端 = 目的页 bvid 对应的那张卡片。目的页的根锚点在这一刻**已经建好**
            // （实测：`toVC.viewIfLoaded` 非 nil、锚点已在树里），所以不需要任何
            // 「记下用户点的是哪张卡」的旁路——直接按 bvid 在出发页里找同款封面。
            // 找不到（列表行没锚点、卡片被回收、程序化直达）就退回系统 push。
            guard let toView = toVC.viewIfLoaded,
                  let bvid = pageAnchor(in: toView)?.pageBvid,
                  let cover = visibleCover(in: fromView, bvid: bvid),
                  let target = playerBoxRect(in: nav),
                  let snapshot = cover.window.resizableSnapshotView(from: cover.windowRect,
                                                                    afterScreenUpdates: false,
                                                                    withCapInsets: .zero)
            else { return nil }
            return HeroZoomAnimator(direction: .push,
                                    snapshot: snapshot,
                                    startHost: cover.view,
                                    startRect: cover.view.bounds,
                                    startRadius: cover.view.coverCornerRadius,
                                    endHost: nav.view,
                                    endRect: target,
                                    endRadius: 0,
                                    duration: duration(for: .push))

        case .pop:
            // pop 的两端页面**都还在视图树里**：出发页是详情页（已完全布局），
            // 目标页是下面那张列表（一直保活，锚点还在原处）。
            guard let page = pageAnchor(in: fromView), let bvid = page.pageBvid,
                  let toView = toVC.viewIfLoaded,
                  let cover = coverAnchor(in: toView, bvid: bvid)
            else { return nil }
            let player = playerAreaAnchor(in: fromView)
            let startHost: UIView = player ?? nav.view
            let startRect: CGRect
            if let player {
                startRect = player.bounds
            } else if let box = playerBoxRect(in: nav) {
                startRect = box
            } else {
                return nil
            }
            guard let window = startHost.window else { return nil }
            let sourceRect = startHost.convert(startRect, to: nil)
            guard sourceRect.width > 1, sourceRect.height > 1,
                  window.bounds.contains(sourceRect),
                  let snapshot = window.resizableSnapshotView(from: sourceRect,
                                                              afterScreenUpdates: false,
                                                              withCapInsets: .zero)
            else { return nil }
            return HeroZoomAnimator(direction: .pop,
                                    snapshot: snapshot,
                                    startHost: startHost,
                                    startRect: startRect,
                                    startRadius: 0,
                                    endHost: cover,
                                    endRect: cover.bounds,
                                    endRadius: cover.coverCornerRadius,
                                    duration: duration(for: .pop))

        case .none:
            return nil
        @unknown default:
            return nil
        }
    }

    /// 出发页里「完整落在安全区内」的那张封面。
    ///
    /// 只认完全可见的：快照是按这块矩形裁的，被导航栏或标签栏压住一截的卡片，裁出来
    /// 会把那层半透明栏一起烘进快照（放大过程中能明显看出来）。按**安全区**判而不是
    /// 窗口边界：本 App 的标签栏是悬浮在内容上的，内容会从它底下穿过去，只比窗口边界
    /// 挡不住这种情况。同一个 bvid 在页面上出现多次时取面积最小的（最内层、最精确）。
    static func visibleCover(in root: UIView, bvid: String) -> (view: HeroAnchorView, windowRect: CGRect, window: UIWindow)? {
        let safeArea = root.convert(root.safeAreaLayoutGuide.layoutFrame, to: nil)
        var best: (view: HeroAnchorView, windowRect: CGRect, window: UIWindow, area: CGFloat)?
        for anchor in anchors(in: root) where anchor.coverBvid == bvid {
            guard let window = anchor.window, anchor.bounds.width > 1, anchor.bounds.height > 1 else { continue }
            let rect = anchor.convert(anchor.bounds, to: nil)
            guard rect.width > 1, rect.height > 1, safeArea.contains(rect) else { continue }
            let area = rect.width * rect.height
            if best == nil || area < best!.area {
                best = (anchor, rect, window, area)
            }
        }
        guard let best else { return nil }
        return (best.view, best.windowRect, best.window)
    }
}

// MARK: - 锚点视图

/// 锚点角色。三种角色共用同一个 `UIView` 子类，查找时按角色过滤。
enum HeroAnchorRole {
    /// 卡片封面（push 的源 / pop 的落点）
    case cover(bvid: String, cornerRadius: CGFloat)
    /// 详情页根（pop 时读出 bvid）
    case page(bvid: String)
    /// 详情页画面盒（pop 的快照源）
    case playerArea
}

/// 不可见、不参与交互的几何锚点（尺寸跟着所挂的那块布局走）。
///
/// 为什么要有它：SwiftUI 没有「把某个子视图的窗口坐标交给转场」的公开接口，
/// 而 `UIViewRepresentable` 给出的这个 `UIView` 就是那段 SwiftUI 布局在 UIKit 里的
/// 真实落点 —— 直接把它的 `bounds` 换算成窗口坐标即可，不用猜任何常量。
final class HeroAnchorView: UIView {
    var role: HeroAnchorRole = .playerArea

    /// 封面 bvid（非封面角色为 nil）
    var coverBvid: String? {
        if case .cover(let bvid, _) = role { return bvid.isEmpty ? nil : bvid }
        return nil
    }

    /// 页面 bvid（非页面角色为 nil）
    var pageBvid: String? {
        if case .page(let bvid) = role { return bvid.isEmpty ? nil : bvid }
        return nil
    }

    var isPlayerArea: Bool {
        if case .playerArea = role { return true }
        return false
    }

    /// 封面在卡片里的圆角：快照从它起手、也缩回它，边缘才对得上。
    var coverCornerRadius: CGFloat {
        if case .cover(_, let radius) = role { return radius }
        return 0
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        // 纯几何锚点：不画、不挡触摸、不进无障碍树
        isUserInteractionEnabled = false
        isOpaque = false
        backgroundColor = .clear
        isAccessibilityElement = false
        accessibilityElementsHidden = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

private struct HeroAnchorHost: UIViewRepresentable {
    let role: HeroAnchorRole

    func makeUIView(context: Context) -> HeroAnchorView {
        let view = HeroAnchorView()
        view.role = role
        return view
    }

    func updateUIView(_ uiView: HeroAnchorView, context: Context) {
        uiView.role = role
    }
}

extension View {
    /// 卡片封面锚点。`bvid` 为空（列表项可能缺）、或系统自带 zoom 时原样返回。
    @ViewBuilder
    func heroCoverAnchor(_ bvid: String?, cornerRadius: CGFloat = 12) -> some View {
        if HeroZoomTransition.isActive, let bvid, !bvid.isEmpty {
            background { HeroAnchorHost(role: .cover(bvid: bvid, cornerRadius: cornerRadius)) }
        } else {
            self
        }
    }

    /// 详情页根锚点：push 时读出目的页是哪个 bvid（据此找到源卡片），
    /// pop 时据此知道「缩回哪张卡片」。
    @ViewBuilder
    func heroPageMarker(_ bvid: String) -> some View {
        if HeroZoomTransition.isActive, !bvid.isEmpty {
            background { HeroAnchorHost(role: .page(bvid: bvid)) }
        } else {
            self
        }
    }

    /// 详情页画面盒锚点：pop 的快照源。挂在盒子上，几何即真实几何
    /// （横屏、两栏、iPad 都对）。
    @ViewBuilder
    func heroPlayerArea() -> some View {
        if HeroZoomTransition.isActive {
            background { HeroAnchorHost(role: .playerArea) }
        } else {
            self
        }
    }
}

// MARK: - 动画器

/// 系统导航转场里的一段原生 hero 动画：快照从源矩形长到目标矩形、圆角与阴影同步渐变。
/// 其余（导航栏、返回手势、生命周期）全都还是 UIKit 的。
final class HeroZoomAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    enum Direction { case push, pop }

    private let direction: Direction
    /// 出发画面的快照（转场开始前从窗口取，见 `HeroZoomTransition.make`）
    private let snapshot: UIView
    private let startHost: UIView
    private let startRect: CGRect
    private let startRadius: CGFloat
    private let endHost: UIView?
    private let endRect: CGRect?
    private let endRadius: CGFloat
    private let duration: TimeInterval

    init(direction: Direction,
         snapshot: UIView,
         startHost: UIView,
         startRect: CGRect,
         startRadius: CGFloat,
         endHost: UIView?,
         endRect: CGRect?,
         endRadius: CGFloat,
         duration: TimeInterval) {
        self.direction = direction
        self.snapshot = snapshot
        self.startHost = startHost
        self.startRect = startRect
        self.startRadius = startRadius
        self.endHost = endHost
        self.endRect = endRect
        self.endRadius = endRadius
        self.duration = duration
        super.init()
    }

    func transitionDuration(using transitionContext: UIViewControllerContextTransitioning?) -> TimeInterval {
        duration
    }

    func animateTransition(using transitionContext: UIViewControllerContextTransitioning) {
        let container = transitionContext.containerView
        guard let toView = transitionContext.view(forKey: .to) else {
            transitionContext.completeTransition(false)
            return
        }
        let fromView = transitionContext.view(forKey: .from)

        // 目标页先落到最终位置：pop 时目标页在下面，锚点要按最终布局换算。
        if let toVC = transitionContext.viewController(forKey: .to) {
            let frame = transitionContext.finalFrame(for: toVC)
            toView.frame = frame.isEmpty ? container.bounds : frame
        }

        switch direction {
        case .push:
            // 出发页保持不透明、目标页从 0 淡入：两层始终盖满屏幕，中间不会露出容器底色
            // （深浅色下都不会闪一下黑/白）。快照在最上层，它比原封面大之后就把原封面盖住了。
            toView.alpha = 0
            container.addSubview(toView)
        case .pop:
            // 目标页（列表）在下面，出发页（详情）在上面淡出，快照继续在最上层缩回卡片。
            if let fromView {
                container.insertSubview(toView, belowSubview: fromView)
            } else {
                container.addSubview(toView)
            }
            toView.layoutIfNeeded()
        }

        // 导航栏必须压在页面之上：push 的 `addSubview` 会把目标页盖到栏上面，
        // 结果整段转场里栏是本页半透明背景后面的一层（返回键、标题都发灰）。
        // 栏是容器里的兄弟视图，提到最前即可；转场结束后 UIKit 会自己归位。
        let bar = (transitionContext.viewController(forKey: .to)
                   ?? transitionContext.viewController(forKey: .from))?.navigationController?.navigationBar
        if let bar, bar.superview === container {
            container.bringSubviewToFront(bar)
        }

        let start = startHost.convert(startRect, to: container)
        let end: CGRect
        if let endHost, let endRect {
            end = endHost.convert(endRect, to: container)
        } else {
            end = start
        }

        // 快照放在一层「影子容器」里：容器负责位置/缩放与阴影，快照自己负责圆角裁剪
        // （同一层既 masksToBounds 又画阴影是画不出来的）。
        //
        // 缩放用 `transform` 而不是逐帧改 `frame`：`frame` 动画只插值**容器**的呈现层，
        // 容器里的子视图是立刻按模型值（终态尺寸）重排的 —— 实测那样会让快照在动画
        // 中途被拉成 4:1 的扁片（容器还在小尺寸、内容已经是终态大小）。用 transform
        // 缩放整层，内容与容器严格同步，落地瞬间尺寸也精确等于目标矩形。
        guard start.width > 0, start.height > 0 else {
            toView.alpha = 1
            fromView?.alpha = 1
            transitionContext.completeTransition(!transitionContext.transitionWasCancelled)
            return
        }
        let box = UIView(frame: start)
        box.isUserInteractionEnabled = false
        box.backgroundColor = .clear
        box.layer.shadowColor = UIColor.black.cgColor
        box.layer.shadowOffset = CGSize(width: 0, height: 10)
        box.layer.shadowRadius = 18
        box.layer.shadowOpacity = direction == .push ? 0.28 : 0

        snapshot.frame = box.bounds
        snapshot.layer.cornerRadius = startRadius
        snapshot.layer.cornerCurve = .continuous
        snapshot.layer.masksToBounds = true
        box.addSubview(snapshot)
        container.addSubview(box)

        let scale = CGAffineTransform(scaleX: end.width / start.width,
                                      y: end.height / start.height)
        UIView.animate(withDuration: duration,
                       delay: 0,
                       usingSpringWithDamping: 0.88,
                       initialSpringVelocity: 0.15,
                       options: [.allowUserInteraction, .beginFromCurrentState]) {
            box.center = CGPoint(x: end.midX, y: end.midY)
            box.transform = scale
            box.layer.shadowOpacity = 0
            self.snapshot.layer.cornerRadius = self.endRadius
            switch self.direction {
            case .push:
                toView.alpha = 1
            case .pop:
                fromView?.alpha = 0
            }
        } completion: { _ in
            box.removeFromSuperview()
            toView.alpha = 1
            fromView?.alpha = 1
            transitionContext.completeTransition(!transitionContext.transitionWasCancelled)
        }
    }
}

// MARK: - 导航代理

/// 只接管「动画控制器」这一个问题，其余回调原样转发给 SwiftUI 自己的 delegate。
///
/// 转发用 Objective-C 的消息转发（`forwardingTarget(for:)` + `responds(to:)`）：
/// SwiftUI 的导航 delegate 是私有的，但它实现的方法（`willShow` / `didShow` …）照样
/// 会被问到 —— 我们没实现的选择子一律转给它，行为与没换 delegate 时一致。
final class HeroNavDelegateProxy: NSObject, UINavigationControllerDelegate {
    private weak var wrapped: UINavigationControllerDelegate?
    private weak var nav: UINavigationController?
    /// UIKit 只持有动画器的强引用到转场结束；这里再兜一层，避免中途被释放。
    private var animator: HeroZoomAnimator?

    init(nav: UINavigationController) {
        self.nav = nav
        self.wrapped = nav.delegate
        super.init()
    }

    deinit {
        if let nav, nav.delegate === self {
            nav.delegate = wrapped
        }
    }

    func navigationController(_ navigationController: UINavigationController,
                              animationControllerFor operation: UINavigationController.Operation,
                              from fromVC: UIViewController,
                              to toVC: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        // 手势驱动的返回交给系统：那条 side-swipe 的跟手插值只有系统 animator 配得上，
        // 换成自建的就只能整段播完，手感立刻变差。
        if operation == .pop, let gesture = navigationController.interactivePopGestureRecognizer,
           gesture.state == .began || gesture.state == .changed {
            return nil
        }
        guard let animator = HeroZoomTransition.make(nav: navigationController,
                                                     operation: operation,
                                                     from: fromVC,
                                                     to: toVC) else { return nil }
        self.animator = animator
        return animator
    }

    override func responds(to aSelector: Selector!) -> Bool {
        if super.responds(to: aSelector) { return true }
        return wrapped?.responds(to: aSelector) ?? false
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if wrapped?.responds(to: aSelector) == true { return wrapped }
        return super.forwardingTarget(for: aSelector)
    }
}

#if DEBUG
/// 视觉回归钩子：`-heroProbe <bvid|auto>`。
///
/// 模拟器没有触摸注入，点不了卡片，hero 转场就没法截图核对。这里等首页封面渲染好
/// （6s）之后，按「点开卡片 → 返回」的真实路径各跑一遍（返回在 10s），给截图留出
/// 足够的窗口。`auto` 取当前页第一张有锚点的封面。
///
/// 与 `-playerDebug fullscreen` / `-openDeep` 同类：正常启动零影响，Release 构建里
/// 整段不存在。
enum HeroDebugProbe {
    private static var armed = false

    static func armIfNeeded(nav: UINavigationController) {
        guard !armed else { return }
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "-heroProbe"), index + 1 < args.count else { return }
        armed = true
        let requested = args[index + 1]
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard let topView = nav.topViewController?.viewIfLoaded else { return }
            let bvid: String?
            if requested == "auto" {
                // 取**最上面那张完整可见**的卡片：树序里第一个锚点可能是屏幕底部
                // 被标签栏压住的那张，它不满足转场的前置条件。
                let safeArea = topView.convert(topView.safeAreaLayoutGuide.layoutFrame, to: nil)
                let candidates = HeroZoomTransition.anchors(in: topView).compactMap { anchor -> (String, CGRect)? in
                    guard let bvid = anchor.coverBvid else { return nil }
                    let rect = anchor.convert(anchor.bounds, to: nil)
                    guard rect.width > 1, rect.height > 1, safeArea.contains(rect) else { return nil }
                    return (bvid, rect)
                }
                bvid = candidates.min { $0.1.minY < $1.1.minY }?.0
            } else {
                bvid = requested
            }
            guard let bvid, !bvid.isEmpty else { return }
            AppRouter.shared.path = [AppRoute(video: bvid)]
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            AppRouter.shared.path = []
        }
    }
}
#endif

// MARK: - 安装

/// 把上面那套接进 SwiftUI 的导航容器。
///
/// 挂在导航栈**根页**的背景上：零尺寸、不可见，只负责在进入窗口后顺着响应链找回
/// 自己所在的 `UINavigationController`，替它装一个 `HeroNavDelegateProxy`。
/// SwiftUI 如果之后又把自己的 delegate 装回去，`updateUIView` / 布局会再包一次。
final class HeroTransitionHostView: UIView {
    private var proxy: HeroNavDelegateProxy?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        installIfNeeded()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        installIfNeeded()
    }

    private func installIfNeeded() {
        guard window != nil, let nav = enclosingNavigationController else { return }
        #if DEBUG
        HeroDebugProbe.armIfNeeded(nav: nav)
        #endif
        // 已经是我们的代理（或代理的代理）就不再套
        if nav.delegate is HeroNavDelegateProxy { return }
        let proxy = HeroNavDelegateProxy(nav: nav)
        nav.delegate = proxy
        self.proxy = proxy
    }

    private var enclosingNavigationController: UINavigationController? {
        var responder: UIResponder? = self
        while let current = responder {
            if let nav = current as? UINavigationController { return nav }
            responder = current.next
        }
        return nil
    }
}

private struct HeroTransitionHost: UIViewRepresentable {
    func makeUIView(context: Context) -> HeroTransitionHostView {
        HeroTransitionHostView()
    }

    func updateUIView(_ uiView: HeroTransitionHostView, context: Context) {
        // delegate 若被 SwiftUI 换回去，这次布局会重新包上
        uiView.setNeedsLayout()
    }
}

extension View {
    /// 在导航栈根页挂上 hero 转场的导航代理。iOS 18+ 原样返回（那边有系统 zoom）。
    @ViewBuilder
    func biliHeroTransitionHost() -> some View {
        if HeroZoomTransition.isActive {
            background {
                HeroTransitionHost()
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
            }
        } else {
            self
        }
    }
}

#else

// macOS：没有这套形态（窗口导航、无 zoom 转场），调用点保持原样。
extension View {
    func heroCoverAnchor(_ bvid: String?, cornerRadius: CGFloat = 12) -> some View { self }
    func heroPageMarker(_ bvid: String) -> some View { self }
    func heroPlayerArea() -> some View { self }
    func biliHeroTransitionHost() -> some View { self }
}

#endif
