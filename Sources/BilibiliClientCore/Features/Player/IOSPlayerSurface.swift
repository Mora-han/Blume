#if os(iOS)
import AVFoundation
import AVKit
import SwiftUI

/// iOS 播放画面：系统 `AVPlayerViewController`。
///
/// 与 macOS 版（`PlayerSurfaceView` / `DanmakuPlayerView`）的差别都是平台能力差异：
/// - iOS 没有 `AVPlayerView`，只有 `AVPlayerViewController`
/// - 播放控件用系统自带的（播放/进度/倍速/全屏/画中画），不再自绘液态玻璃控制栏
/// - macOS 的「分离为独立窗口」在 iOS 没有对应概念，改由系统**画中画**承担
///
/// 弹幕层照旧挂在 `contentOverlayView` 上 —— iOS 的 `AVPlayerViewController` 同样
/// 暴露这个属性，所以「弹幕压在画面之上、控件压在弹幕之上」的层级与 macOS 一致。
struct IOSPlayerSurface: UIViewControllerRepresentable {
    let player: AVPlayer
    /// 弹幕引擎；直播没有叠加弹幕时传 nil
    let engine: DanmakuEngine?
    let danmakuEnabled: Bool
    /// 弹幕外观/行为设置（不透明度、字号、显示区域、显示类型…）
    let danmakuSettings: DanmakuSettings
    /// 空降提示卡片；nil = 不显示
    let sponsorNotice: SponsorNotice?
    let onSponsorUndo: () -> Void
    let onSponsorDismiss: () -> Void
    /// 长按画面 → 2 倍速，松开恢复（见 `handleHoldPress`）；nil = 不接长按
    var onBeginHoldFastForward: (() -> Void)? = nil
    var onEndHoldFastForward: (() -> Void)? = nil
    /// 自绘控制栏配置：非 nil 时关掉系统控件条、挂上与 macOS 同款的自绘栏
    /// （进度/倍速/弹幕/画质/画中画/AirPlay/全屏），全屏入口改走 AVKit 转场
    /// selector、进出场动画保持原生。直播路径不传，沿用系统控件。
    var controls: PlayerBarConfig? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        // 系统全屏什么时候开始/结束，只有 AVKit 自己知道得最准 —— 交给 delegate，
        // 不要去猜 SwiftUI `onDisappear` 的语义（系统全屏也会让它触发）。
        controller.delegate = context.coordinator
        // 关掉「用户退出全屏就自动暂停」，见 Coordinator.disablePauseOnFullscreenExit
        context.coordinator.disablePauseOnFullscreenExit(controller)
        controller.videoGravity = .resizeAspect
        controller.allowsPictureInPicturePlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        // 「正在播放」统一由 SystemMediaCenter 上报，避免与 AVKit 互相覆盖
        controller.updatesNowPlayingInfoCenter = false

        if let engine, let overlay = controller.contentOverlayView {
            let danmaku = DanmakuOverlayView(engine: engine, player: player)
            danmaku.frame = overlay.bounds
            danmaku.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            danmaku.enabled = danmakuEnabled
            danmaku.apply(settings: danmakuSettings)
            overlay.addSubview(danmaku)
            context.coordinator.danmaku = danmaku
        }

        // 自绘控制栏：关掉系统控件条，接管进度/倍速/弹幕/画质/画中画/AirPlay/全屏。
        // 挂在 contentOverlayView 上（弹幕层之上、空降卡之下），进出全屏时随覆盖层
        // 一起被系统搬进全屏呈现——进出场动画仍是 AVKit 原生的那条路径。
        if let controls, let overlay = controller.contentOverlayView {
            controller.showsPlaybackControls = false
            let model = PlayerBarModel()
            model.apply(controls)
            model.bind(player: player)
            model.supportsPictureInPicture = AVPictureInPictureController.isPictureInPictureSupported()
            model.onToggleFullscreen = { [weak controller] in
                guard let controller else { return }
                IOSPlayerSurface.toggleFullscreen(controller)
            }
            model.onTogglePictureInPicture = { [weak controller] in
                guard let controller else { return }
                IOSPlayerSurface.perform(controller, selector: "pictureInPictureButtonTapped:")
            }
            let host = PlayerControlsHostView(model: model)
            host.frame = overlay.bounds
            host.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            overlay.addSubview(host)
            context.coordinator.controlsModel = model
            context.coordinator.controlsHost = host
            // 拖进度条期间把预览时间喂给弹幕层（与 macOS 同一条「拖动跟手」链路）
            context.coordinator.danmaku?.scrubTime = { [weak model] in
                guard let model, model.isScrubbing else { return nil }
                return model.scrubPreview
            }
        }

        // 空降提示卡片也挂在 contentOverlayView 上：只有这样它才会跟着播放器
        // 一起进系统全屏（页面里的 SwiftUI 浮层在系统全屏时会被留在原地）。
        // 宿主视图按内容自适应尺寸并钉在右上角，因此卡片之外的区域不受影响。
        //
        // **只挂视图、不 addChild**：从前这里是 `controller.addChild(host)`，
        // 点系统全屏必然闪退——进全屏时 AVKit 把画面内容搬进一个新的
        // `AVFullScreenViewController`，宿主视图跟着搬过去，但它对应的
        // UIHostingController 的 parent 仍是 `AVPlayerViewController`，UIKit 直接抛
        // `UIViewControllerHierarchyInconsistency`
        // （"child view controller:<UIHostingController> should have parent view
        // controller:<AVFullScreenViewController> but actual parent is:<AVPlayerViewController>"）
        // 把进程 abort 掉。不 addChild 就没有这条父子关系，层级检查自然不成立地失败不了；
        // 提示卡的展示与 SwiftUI 更新只依赖视图在覆盖层里 + coordinator 持有 host，均不受影响。
        if let overlay = controller.contentOverlayView {
            let host = UIHostingController(rootView: AnyView(Self.emptyNotice))
            host.view.backgroundColor = .clear
            host.view.translatesAutoresizingMaskIntoConstraints = false
            overlay.addSubview(host.view)
            NSLayoutConstraint.activate([
                host.view.trailingAnchor.constraint(equalTo: overlay.trailingAnchor, constant: -14),
                host.view.topAnchor.constraint(equalTo: overlay.topAnchor, constant: 14),
            ])
            context.coordinator.noticeHost = host
        }
        // 手势双挂点：① controller.view——播放器根视图，页内**任何位置**的触摸
        // （画面、黑边、letterbox）命中链都包含它，才是原生控制栏「点哪都响应」
        // 的挂法；仅挂 contentOverlayView 时画面区域的触摸会被覆盖层之外的
        // AVKit 视图截走（实测：只有非画面区域可唤起）。② contentOverlayView——
        // 进全屏时它随覆盖层搬进全屏容器，而 controller.view 留在页内，
        // 全屏里的触摸靠它兜底。一次点按最多命中其中一个挂点的 recognizer，
        // handleBarTap 用 0.35s 时间戳去重，长按靠 holdActive 幂等。
        var gestureTargets: [UIView] = [controller.view]
        if let overlay = controller.contentOverlayView { gestureTargets.append(overlay) }
        var holdPairs: [(view: UIView, hold: UILongPressGestureRecognizer)] = []

        // 长按画面 2 倍速（松开恢复）；cancelsTouchesInView = false，面板按钮照旧
        if let begin = onBeginHoldFastForward, let end = onEndHoldFastForward {
            for target in gestureTargets {
                let hold = UILongPressGestureRecognizer(
                    target: context.coordinator,
                    action: #selector(Coordinator.handleHoldPress(_:))
                )
                hold.minimumPressDuration = 0.3
                hold.cancelsTouchesInView = false
                target.addGestureRecognizer(hold)
                holdPairs.append((target, hold))
                if context.coordinator.holdGesture == nil {
                    context.coordinator.holdGesture = hold
                }
            }
            context.coordinator.onBeginHold = begin
            context.coordinator.onEndHold = end
        }

        // 点按画面切换自绘控制栏显隐。与长按 2 倍速手势互斥：tap 等 hold 先失败
        // 才触发（快速点按不受影响，按住不放不会在松手时误切栏）。
        if context.coordinator.controlsModel != nil {
            for target in gestureTargets {
                let tap = UITapGestureRecognizer(target: context.coordinator,
                                                 action: #selector(Coordinator.handleBarTap(_:)))
                if let hold = holdPairs.first(where: { $0.view === target })?.hold {
                    tap.require(toFail: hold)
                }
                target.addGestureRecognizer(tap)
            }
        }

        // 调试钩子：`-playerDebug dump|fullscreen`（见 `PlayerDebugHooks`），正常启动无此参数
        PlayerDebugHooks.arm(controller: controller)
        return controller
    }

    /// 没有提示时用一个零尺寸视图，宿主就不会挡住任何点击。
    private static var emptyNotice: some View {
        Color.clear.frame(width: 0, height: 0)
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player {
            controller.player = player
            context.coordinator.controlsModel?.bind(player: player)
        }
        guard let danmaku = context.coordinator.danmaku else { return }
        if danmaku.player !== player {
            danmaku.player = player
        }
        danmaku.enabled = danmakuEnabled
        danmaku.apply(settings: danmakuSettings)
        // 控制栏每次更新都吃最新配置（画质列表、空降标记、弹幕开关状态…）
        if let controls {
            context.coordinator.controlsModel?.apply(controls)
        }

        if let host = context.coordinator.noticeHost {
            if let sponsorNotice {
                host.rootView = AnyView(
                    SponsorNoticeCard(notice: sponsorNotice,
                                      onUndo: onSponsorUndo,
                                      onDismiss: onSponsorDismiss)
                )
            } else {
                host.rootView = AnyView(Self.emptyNotice)
            }
        }
    }

    static func dismantleUIViewController(_ controller: AVPlayerViewController,
                                          coordinator: Coordinator) {
        coordinator.danmaku?.removeFromSuperview()
        coordinator.danmaku = nil
        coordinator.controlsHost?.removeFromSuperview()
        coordinator.controlsHost = nil
        coordinator.controlsModel = nil
        coordinator.holdGesture = nil
        coordinator.barTapGesture = nil
        // 只有真的 addChild 过（parent 非空）才走解挂流程，`-noticeMode view` 下不addChild
        if coordinator.noticeHost?.parent != nil {
            coordinator.noticeHost?.willMove(toParent: nil)
            coordinator.noticeHost?.removeFromParent()
        }
        coordinator.noticeHost?.view.removeFromSuperview()
        coordinator.noticeHost = nil
    }

    final class Coordinator: NSObject, AVPlayerViewControllerDelegate {
        var danmaku: DanmakuOverlayView?
        var noticeHost: UIHostingController<AnyView>?

        // MARK: 自绘控制栏（`controls` 非 nil 时创建）
        var controlsModel: PlayerBarModel?
        var controlsHost: PlayerControlsHostView?
        var holdGesture: UILongPressGestureRecognizer?
        var barTapGesture: UITapGestureRecognizer?

        // MARK: 长按画面 2 倍速
        /// 长按开始/结束的回调（宿主接到 PlayerController 的 hold 入口）
        var onBeginHold: (() -> Void)?
        var onEndHold: (() -> Void)?
        private var holdActive = false

        /// 点按画面：切换控制栏显隐。点在面板/中央大键上的触摸留给按钮自己。
        @objc func handleBarTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view else { return }
            let point = gesture.location(in: view)
            // 点在控制面板/中央大键上不算（那是按钮自己的触摸）；画面其余区域
            // ——包括弹幕墙上——一律切换控制栏。曾经在这里按「hitTest 命中弹幕层
            // 就跳过」做过排除，但 DanmakuView.hitTest 对空区域返回的是**自身**
            // （不是 nil），弹幕带覆盖整个画面，导致排除恒成立、栏再也唤不醒。
            if let host = controlsHost,
               host.isPointInControls(host.convert(point, from: view)) { return }
            // 空降提示卡上的触摸留给卡片按钮（卡未展示时零尺寸，不会命中）
            if let notice = noticeHost,
               notice.view.bounds.contains(notice.view.convert(point, from: view)) { return }
            // 双挂点下同一次点按可能被两个 recognizer 各报一次：时间戳去重，
            // 否则「切隐藏」紧跟「切显现」等于没反应
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastBarToggleAt > 0.35 else { return }
            lastBarToggleAt = now
            // 手势回调由 UIKit 在主线程派发，进入 MainActor 语境再动状态中枢
            MainActor.assumeIsolated {
                controlsModel?.toggleBarOnTap()
            }
        }
        private var lastBarToggleAt: Double = 0

        /// 长按画面：按住 2 倍速，松开/取消时恢复按住前的播放状态。
        /// 与 macOS 长按右方向键同一套语义（暂停中按住 → 以 2 倍速起播）。
        @objc func handleHoldPress(_ gesture: UILongPressGestureRecognizer) {
            switch gesture.state {
            case .began:
                // 按在控制栏上不算长按：拖进度条、点按钮时不能误触 2 倍速
                if let host = controlsHost, let view = gesture.view,
                   host.isPointInControls(host.convert(gesture.location(in: view), from: view)) {
                    return
                }
                guard !holdActive else { return }
                holdActive = true
                onBeginHold?()
            case .ended, .cancelled, .failed:
                guard holdActive else { return }
                holdActive = false
                onEndHold?()
            default:
                break
            }
        }

        /// 播放器最近一次**进入暂停**的时刻：系统暂停可能发生在 `willEnd` 回调之前的
        /// 几帧里，光看回调那一刻的状态会漏（见 `wasPlayingBeforeExit`）
        private var pausedSince: Date?
        private var playbackObservation: NSKeyValueObservation?
        /// 退出全屏后纠偏「被系统暂停」的定时器
        private var resumeTimer: Timer?
        /// 纠偏窗口：系统的自动暂停发生在退出过渡里，留一点尾量即可
        private static let exitResumeWindow: TimeInterval = 1.0
        /// 纠偏轮询间隔
        private static let exitResumeStep: TimeInterval = 0.1
        /// 「刚刚还在播」的判定窗口
        private static let recentlyPlayingInterval: TimeInterval = 0.35

        deinit {
            resumeTimer?.invalidate()
            playbackObservation?.invalidate()
        }

        /// 关掉 AVKit 的「用户退出全屏就自动暂停播放」。
        ///
        /// `AVPlayerViewController` 的 `canPausePlaybackWhenExitingFullScreen` 默认是开着的，
        /// 并且**只对用户经系统控件/手势退出全屏生效**（程序化退出不会触发）—— 表现就是
        /// 「点了退出全屏，播放自己停了」。这个开关在公开头文件里没有，只能探测私有设置器，
        /// 与 macOS 侧调用 `enterFullScreen:` / `exitFullScreen:` 是同一套做法；
        /// 找不到（或改了名）也不影响正确性 —— `startResumeLoopIfNeeded` 会把已经
        /// 发生的暂停纠回来。
        func disablePauseOnFullscreenExit(_ controller: AVPlayerViewController) {
            let selector = NSSelectorFromString("setCanPausePlaybackWhenExitingFullScreen:")
            guard controller.responds(to: selector) else { return }
            typealias SetFlag = @convention(c) (AnyObject, Selector, Bool) -> Void
            let call = unsafeBitCast(controller.method(for: selector), to: SetFlag.self)
            call(controller, selector, false)
        }

        /// 全屏期间盯住播放状态，记下「什么时候被按的暂停」（只记时间，不改变任何状态）。
        ///
        /// 缓冲（`waitingToPlayAtSpecifiedRate`）按「还想播」算，不算暂停。
        private func startTrackingPlayback(_ controller: AVPlayerViewController) {
            guard let player = controller.player else { return }
            playbackObservation?.invalidate()
            pausedSince = player.timeControlStatus == .paused ? Date() : nil
            playbackObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
                guard let self else { return }
                self.pausedSince = player.timeControlStatus == .paused ? (self.pausedSince ?? Date()) : nil
            }
        }

        private func stopTrackingPlayback() {
            playbackObservation?.invalidate()
            playbackObservation = nil
            pausedSince = nil
        }

        /// 退出全屏前在播吗：现在还想播（播放中/缓冲中），或者刚刚（`recentlyPlayingInterval`
        /// 内）才被按了暂停 —— 后者兜住「系统在 `willEnd` 回调之前就已经把播放器暂停了」的顺序。
        /// 用户在全屏里主动按的暂停距他再点退出通常远超过这个窗口，所以不会被误恢复。
        private func wasPlayingBeforeExit(_ player: AVPlayer) -> Bool {
            if player.timeControlStatus != .paused { return true }
            guard let pausedSince else { return false }
            return Date().timeIntervalSince(pausedSince) < Self.recentlyPlayingInterval
        }

        /// 退出全屏前在播的话，把系统「退出即暂停」造成的暂停纠回来。
        ///
        /// 退出前本来就暂停的（用户在全屏里按了暂停）不动。窗口很短：系统暂停发生在退出
        /// 过渡里，这期间内嵌控件还没交回用户，不会跟用户随后的操作打架。
        private func startResumeLoopIfNeeded(_ controller: AVPlayerViewController) {
            resumeTimer?.invalidate()
            resumeTimer = nil
            guard let player = controller.player, wasPlayingBeforeExit(player) else { return }
            let deadline = Date().addingTimeInterval(Self.exitResumeWindow)
            let timer = Timer(timeInterval: Self.exitResumeStep, repeats: true) { [weak self, weak player] timer in
                guard let player, Date() < deadline else {
                    timer.invalidate()
                    self?.resumeTimer = nil
                    return
                }
                if player.timeControlStatus != .playing, player.rate == 0 {
                    player.play()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            resumeTimer = timer
            timer.fire()
        }

        /// 系统全屏开始：先把「系统正在全屏」标上。
        /// 页面随后收到的 `onDisappear` 因此知道自己只是被盖住，
        /// 不会去停播放、清弹幕 —— 那正是「点全屏就自动暂停 + 弹幕立刻消失」的来源。
        func playerViewController(
            _ playerViewController: AVPlayerViewController,
            willBeginFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator
        ) {
            if PlayerDebugHooks.mode != nil {
                PlayerDebugHooks.log("delegate: willBeginFullScreenPresentation")
            }
            PlayerPresentationState.shared.setSystemFullscreen(true)
            MainActor.assumeIsolated {
                controlsModel?.setFullscreen(true)
            }
            // 进入全屏的这一刻再关一次：退出时读这个开关的就是这个实例
            disablePauseOnFullscreenExit(playerViewController)
            startTrackingPlayback(playerViewController)
        }

        /// 系统全屏结束：等退出动画真正跑完再解除标记，
        /// 过渡途中页面收到的 `onAppear` / `onDisappear` 都不会去动播放器。
        func playerViewController(
            _ playerViewController: AVPlayerViewController,
            willEndFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator
        ) {
            if PlayerDebugHooks.mode != nil {
                PlayerDebugHooks.log("delegate: willEndFullScreenPresentation")
            }
            startResumeLoopIfNeeded(playerViewController)
            coordinator.animate(alongsideTransition: nil) { [weak self] _ in
                if PlayerDebugHooks.mode != nil {
                    PlayerDebugHooks.log("delegate: willEnd completion")
                }
                PlayerPresentationState.shared.setSystemFullscreen(false)
                MainActor.assumeIsolated {
                    self?.controlsModel?.setFullscreen(false)
                }
                self?.stopTrackingPlayback()
            }
        }

        /// 退出全屏前告诉系统「内嵌那套 UI 还在原位」，它才会走**原生的一路缩回原位**
        /// 动画；这里报 false（或者内嵌 UI 已经不存在）就只剩下滑渐隐。
        /// 播放器全程没被拆，所以恒为 true。
        func playerViewController(
            _ playerViewController: AVPlayerViewController,
            restoreUserInterfaceForFullScreenExitWithCompletionHandler completionHandler: @escaping (Bool) -> Void
        ) {
            if PlayerDebugHooks.mode != nil {
                let view = playerViewController.view!
                var chain: [String] = []
                var node = view.superview
                while let current = node, chain.count < 5 {
                    chain.append("\(type(of: current))")
                    node = current.superview
                }
                PlayerDebugHooks.log("restore: window=\(view.window.map { "\($0.frame)" } ?? "nil")"
                    + " frame=\(view.frame) inWindow=\(view.convert(view.bounds, to: nil))"
                    + " chain=[\(chain.joined(separator: "->"))]")
            }
            // AVKit 以这一刻量到的内嵌视图几何作为退出动画的目标帧。全屏期间整棵
            // 内嵌视图树脱离窗口，同步交差时它常常还没挂回来，目标量错就变成
            // 「先缩到屏幕中间、再跳回原位」的两段式动画。推迟一拍让恢复挂接与
            // 布局先行，再交差——原生动画才能从全屏位一路连续缩回原位。
            DispatchQueue.main.async {
                completionHandler(true)
            }
        }
    }

    // MARK: - 全屏 / 画中画入口（探测私有 selector）

    /// 进/出全屏切换。`showsPlaybackControls = false` 后系统按钮不存在，改走
    /// AVKit 自己的转场 selector（与 macOS 侧 `enterFullScreen:` 的探测是同一套
    /// 做法），进出场动画仍是系统原生路径。
    static func toggleFullscreen(_ controller: AVPlayerViewController) {
        let exiting = PlayerPresentationState.shared.isSystemFullscreen
        let names = exiting
            ? ["exitFullscreen:", "exitFullScreenAnimated:completionHandler:",
               "exitFullScreenWithCompletion:"]
            : ["enterFullScreen:", "enterFullScreenAnimated:completionHandler:",
               "enterFullScreenWithCompletion:"]
        if PlayerDebugHooks.mode != nil {
            PlayerDebugHooks.log("toggle: exiting=\(exiting) trying=\(names.joined(separator: ","))")
        }
        for name in names where perform(controller, selector: name) {
            if PlayerDebugHooks.mode != nil {
                PlayerDebugHooks.log("toggle: hit \(name)")
            }
            return
        }
        if PlayerDebugHooks.mode != nil {
            PlayerDebugHooks.log("toggle: NO CANDIDATE RESPONDS")
        }
    }

    /// 按名字调用控制器上的 selector（单参 sender 或带 Bool + completion 两种形态）；
    /// 返回是否命中。候选列表里单参形态在前，正常系统上走不到 block 分支。
    @discardableResult
    static func perform(_ controller: AVPlayerViewController, selector name: String) -> Bool {
        let selector = NSSelectorFromString(name)
        guard controller.responds(to: selector) else { return false }
        if name.contains("completionHandler") || name.contains("WithCompletion") {
            typealias Transition = @convention(c) (AnyObject, Selector, Bool,
                                                   @convention(block) () -> Void) -> Void
            let call = unsafeBitCast(controller.method(for: selector), to: Transition.self)
            call(controller, selector, true, {})
        } else {
            _ = controller.perform(selector, with: nil)
        }
        return true
    }
}
#endif
