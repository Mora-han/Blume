import SwiftUI

/// 下拉刷新的统一入口。各信息流都是自定义排版的 `ScrollView`，塞不进 `List`，
/// 所以按系统分档：
///
/// - **macOS**：SwiftUI 的 `.refreshable` 挂在 `ScrollView` 上就能用，**保持原样**。
/// - **iOS 17+**：同样用 `.refreshable`。SwiftUI 会给 `ScrollView` 装上它自己的
///   `UIKitRefreshControl`（`UIRefreshControl` 的子类），手势、inset 动画与滚动位置
///   全由 SwiftUI 一家协调——这就是**原来那套原生下拉刷新动画**。
/// - **iOS 15 / 16**：`.refreshable` 只对 `List` / `Form` 生效，`ScrollView` 上拿不到
///   刷新控件；手动塞进去的系统 `UIRefreshControl` 又会被 SwiftUI 的滚动位置维护冲掉
///   （见下）。这两档用自建实现。
///
/// ## 为什么旧系统不能用系统的 `UIRefreshControl`
///
/// `UIRefreshControl` 的整套手感都建立在**改 `contentInset`** 上：触发时把内容整体
/// 下推一个控件高度（露出转圈），刷新结束时再把这一段收回去。这套机制对 UIKit 自己
/// 管理的列表没问题，但 SwiftUI 的 `ScrollView` 也在写同一个 `contentOffset`——
/// 刷新期间界面状态一变，两边就会轮流纠正滚动位置：内容先被系统下推、随后被 SwiftUI
/// 按自己的记录拉回、结束时再收一次 inset。iOS 15 的 SwiftUI 对滚动位置的记录
/// 更激进，表现就是那次很突兀的**内容弹跳**，控件本身还会被摆到错误坐标（转圈「飞走」）。
///
/// 旧系统的自建做法**完全不碰 `contentInset` / `contentOffset`**：
///
/// 1. 旁听底层 `UIScrollView` 的 `panGestureRecognizer`（只加 target，不抢手势）；
/// 2. 在内容区顶部浮一个小指示器：下拉时是随进度旋转的箭头，松手触发后转圈；
/// 3. 刷新结束只做淡出，不收回任何 inset。
///
/// 内容位置始终由系统弹性滚动自己接管，刷新开始与结束都没有第二个人去推它，
/// 因此不可能再出现「弹一下」。
extension View {
    @ViewBuilder
    func feedRefreshable(_ action: @escaping @Sendable () async -> Void) -> some View {
        #if os(macOS)
        refreshable(action: action)
        #else
        if #available(iOS 17.0, *) {
            refreshable(action: action)
        } else {
            background(PullToRefreshBackground(action: action))
        }
        #endif
    }
}

#if os(iOS)
/// 把下拉手势接到 SwiftUI `ScrollView` 底层的 `UIScrollView` 上。
///
/// 难点只有一个：**怎么可靠地拿到那个 `UIScrollView`**。
/// SwiftUI 把 `.background` 放成 ScrollView 的兄弟节点，父链上走不到它，
/// 所以这里用两步定位：
/// 1. 先沿父链找（万一锚点就在 ScrollView 内部）；
/// 2. 否则从窗口根往下找**包含锚点中心、且面积最小**的 `UIScrollView`。
///    `.background` 会被撑成 ScrollView 的大小，所以面积最小者就是它本身。
///
/// 挂载时序同样有两个坑，`AnchorView.attachIfNeeded()` 的注释里有详细说明。
private struct PullToRefreshBackground: UIViewRepresentable {
    var action: @Sendable () async -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(action: action)
    }

    func makeUIView(context: Context) -> AnchorView {
        let anchor = AnchorView(coordinator: context.coordinator)
        // 布局可能还没完成，第一次找不到就稍后重试几次
        anchor.scheduleAttachmentAttempts()
        return anchor
    }

    func updateUIView(_ anchor: AnchorView, context: Context) {
        context.coordinator.action = action
        anchor.attachIfNeeded()
    }

    static func dismantleUIView(_ anchor: AnchorView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class AnchorView: UIView {
        let coordinator: Coordinator
        private weak var attachedTo: UIScrollView?
        private var attempts = 0

        init(coordinator: Coordinator) {
            self.coordinator = coordinator
            super.init(frame: .zero)
            isHidden = true
            isUserInteractionEnabled = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            attachIfNeeded()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            attachIfNeeded()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            attachIfNeeded()
        }

        func scheduleAttachmentAttempts() {
            for delay in [0.05, 0.2, 0.5, 1.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.attachIfNeeded()
                }
            }
        }

        /// 确保手势此刻**真的**接在目标 `UIScrollView` 上；已经接好则是一次指针比较的廉价返回。
        ///
        /// 这里刻意不能只判断「是否接过了」：推入详情页时 SwiftUI 会重建页面层级，
        /// 底层 `UIScrollView` 有可能换一个新的，而锚点还指着旧的。因此每次布局回调
        /// 都核对一遍目标是否还是同一个（`Coordinator.isAttached(to:)`）。
        func attachIfNeeded() {
            if let current = attachedTo, coordinator.isAttached(to: current) {
                // 位置可能因旋转 / 导航栏显隐变了，顺带把指示器摆正
                coordinator.refreshLayout()
                return
            }
            guard attempts < 60 else { return }
            attempts += 1
            guard let scrollView = locateScrollView() else { return }
            coordinator.attach(to: scrollView)
            // 内容不满一屏时也要能下拉
            scrollView.alwaysBounceVertical = true
            attachedTo = scrollView
        }

        private func locateScrollView() -> UIScrollView? {
            // 1) 父链
            var node: UIView? = superview
            while let current = node {
                if let scrollView = current as? UIScrollView { return scrollView }
                node = current.superview
            }
            // 2) 从窗口根找「包含锚点中心且面积最小」的 UIScrollView
            guard let window else { return nil }
            let center = convert(CGPoint(x: bounds.midX, y: bounds.midY), to: window)
            var best: (view: UIScrollView, area: CGFloat)?
            func walk(_ view: UIView) {
                if let scrollView = view as? UIScrollView {
                    let frameInWindow = scrollView.convert(scrollView.bounds, to: window)
                    if frameInWindow.contains(center) {
                        let area = frameInWindow.width * frameInWindow.height
                        if best == nil || area < best!.area {
                            best = (scrollView, area)
                        }
                    }
                }
                view.subviews.forEach(walk)
            }
            walk(window)
            return best?.view
        }
    }

    /// 下拉手势 → 指示器 → 刷新任务的接线板。
    ///
    /// 只观察 `panGestureRecognizer` 的状态，不装 `UIRefreshControl`、不改
    /// `contentInset`，也不主动写 `contentOffset`：滚动位置完全归系统。
    final class Coordinator: NSObject {
        var action: @Sendable () async -> Void

        private(set) weak var scrollView: UIScrollView?
        private var indicator: PullRefreshIndicator?
        private var isRefreshing = false
        private var isArmed = false
        /// 最近一次拖拽更新时的下拉距离。松手瞬间 `contentOffset` 可能已经开始回弹，
        /// 用最后这一帧手指位置判断是否越过阈值才准（也让「拉过头再往回收到阈值内」
        /// 不会误触发刷新）。
        private var lastPull: CGFloat = 0
        /// 触发阈值，与系统下拉刷新的手感对齐（约 60pt）。
        private let threshold: CGFloat = 64
        /// 刷新动作最短展示时间：动作若被页面的「单飞」守卫立刻返回，
        /// 一闪而过比没有反馈更奇怪。
        private let minimumRefreshDuration: Double = 0.45
        private let feedback = UIImpactFeedbackGenerator(style: .light)

        init(action: @escaping @Sendable () async -> Void) {
            self.action = action
        }

        func isAttached(to scrollView: UIScrollView) -> Bool {
            self.scrollView === scrollView
        }

        func attach(to scrollView: UIScrollView) {
            guard self.scrollView !== scrollView else {
                refreshLayout()
                return
            }
            detach()
            self.scrollView = scrollView
            scrollView.panGestureRecognizer.addTarget(self, action: #selector(handlePan(_:)))

            let indicator = PullRefreshIndicator()
            indicator.isHidden = true
            scrollView.superview?.addSubview(indicator)
            self.indicator = indicator
            refreshLayout()
        }

        func detach() {
            scrollView?.panGestureRecognizer.removeTarget(self, action: #selector(handlePan(_:)))
            indicator?.removeFromSuperview()
            indicator = nil
            scrollView = nil
            isRefreshing = false
            isArmed = false
            lastPull = 0
        }

        /// 把指示器摆到内容区顶部（导航栏之下）。
        ///
        /// 指示器挂在 `UIScrollView` 的父视图上、而不是滚动内容里：它不随内容滚动，
        /// 也不参与 SwiftUI 的布局，所以无论列表怎么变高度都不会被带着动。
        func refreshLayout() {
            guard let scrollView, let indicator else { return }
            guard let host = scrollView.superview else { return }
            if indicator.superview !== host {
                host.addSubview(indicator)
            }
            // 只在确实被别的子视图压住时才调整层级，避免在布局回调里做多余的重排
            if host.subviews.last !== indicator {
                host.bringSubviewToFront(indicator)
            }

            let frame = scrollView.convert(scrollView.bounds, to: host)
            let size = indicator.bounds.size
            // `adjustedContentInset.top` 就是内容区实际开始的位置（导航栏 / 安全区之下）。
            // 它若为 0，说明内容本来就贴着 ScrollView 顶边（ScrollView 自己让开了顶栏），
            // 此时直接贴顶即可——不要再叠一层宿主 safeArea，那会把指示器压到第一行上。
            let topInset = max(0, scrollView.adjustedContentInset.top)
            let target = CGRect(x: frame.midX - size.width / 2,
                                y: frame.minY + topInset + 6,
                                width: size.width,
                                height: size.height)
            if indicator.frame != target { indicator.frame = target }
        }

        @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
            guard let scrollView, let indicator else { return }
            switch pan.state {
            case .began:
                lastPull = 0
                isArmed = false
                feedback.prepare()
            case .changed:
                let distance = pullDistance(of: scrollView)
                lastPull = distance
                guard !isRefreshing else { return }
                let armed = distance >= threshold
                if armed, !isArmed {
                    // 越过阈值给一次轻触感，与系统下拉刷新的反馈一致
                    feedback.impactOccurred()
                }
                isArmed = armed
                indicator.setPullProgress(min(1, distance / threshold), armed: armed)
                refreshLayout()
            case .ended, .cancelled, .failed:
                let distance = max(lastPull, pullDistance(of: scrollView))
                lastPull = 0
                isArmed = false
                guard !isRefreshing else { return }
                if distance >= threshold {
                    beginRefresh()
                } else {
                    indicator.setPullProgress(0, armed: false)
                    refreshLayout()
                }
            default:
                break
            }
        }

        /// 当前被手指拉出的距离（已经扣掉内容区顶部 inset）。
        private func pullDistance(of scrollView: UIScrollView) -> CGFloat {
            max(0, -(scrollView.contentOffset.y + scrollView.adjustedContentInset.top))
        }

        private func beginRefresh() {
            isRefreshing = true
            indicator?.setRefreshing(true)
            refreshLayout()

            let work = action
            let minimum = minimumRefreshDuration
            Task { @MainActor [weak self] in
                let started = CACurrentMediaTime()
                await work()
                let elapsed = CACurrentMediaTime() - started
                if elapsed < minimum {
                    let remaining = minimum - elapsed
                    try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                }
                self?.endRefresh()
            }
        }

        private func endRefresh() {
            isRefreshing = false
            indicator?.setRefreshing(false)
        }
    }
}

/// 悬浮的刷新指示器：下拉时箭头随进度旋转，越过阈值箭头翻转，刷新中转圈。
///
/// 用系统材质（`UIBlurEffect`）做底，深浅色自动跟随；纯展示，不接收触摸。
private final class PullRefreshIndicator: UIView {
    private let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemThickMaterial))
    private let arrow = UIImageView(image: UIImage(systemName: "arrow.down",
                                                  withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)))
    private let spinner = UIActivityIndicatorView(style: .medium)
    private var isSpinning = false

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 38, height: 38))
        isUserInteractionEnabled = false
        backgroundColor = .clear

        blur.frame = bounds
        blur.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        blur.layer.cornerRadius = 19
        blur.layer.cornerCurve = .continuous
        blur.clipsToBounds = true
        addSubview(blur)

        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.12
        layer.shadowRadius = 8
        layer.shadowOffset = CGSize(width: 0, height: 2)

        arrow.tintColor = .secondaryLabel
        arrow.contentMode = .center
        arrow.frame = bounds
        arrow.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(arrow)

        spinner.color = .secondaryLabel
        spinner.hidesWhenStopped = true
        spinner.frame = bounds
        spinner.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(spinner)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// 下拉过程中的进度（0…1）：0 隐藏，1 = 已越过阈值（松手即刷新）。
    func setPullProgress(_ progress: CGFloat, armed: Bool) {
        guard !isSpinning else { return }
        if progress <= 0.02 {
            isHidden = true
            return
        }
        // 上一次刷新结束的淡出动画可能还没走完，先停掉，避免它把这次的箭头又淡没
        layer.removeAllAnimations()
        isHidden = false
        alpha = min(1, progress * 1.8)
        spinner.stopAnimating()
        arrow.isHidden = false
        // 越过阈值箭头朝上，提示「松手就刷新」
        arrow.transform = CGAffineTransform(rotationAngle: armed ? .pi : 0)
    }

    /// 刷新中：转圈，保持完全可见；结束后淡出。
    func setRefreshing(_ refreshing: Bool) {
        if refreshing {
            isSpinning = true
            isHidden = false
            alpha = 1
            arrow.isHidden = true
            arrow.transform = .identity
            spinner.startAnimating()
        } else {
            isSpinning = false
            spinner.stopAnimating()
            arrow.isHidden = false
            arrow.transform = .identity
            UIView.animate(withDuration: 0.2, animations: { [weak self] in
                self?.alpha = 0
            }, completion: { [weak self] _ in
                self?.isHidden = true
            })
        }
    }
}
#endif
