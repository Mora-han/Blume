#if os(iOS)
import AVFoundation
import AVKit
import MediaPlayer
import SwiftUI
import UIKit

/// 100% 公开 API 的 iOS 原生视频播放器桥接（零私有 AVKit selector、零 `AVPlayerViewController` 劫持）。
///
/// 架构（路线 B）：
/// - 底层直接使用 `AVPlayerLayer` 容器（`PlayerLayerView`），零私有子层遍历；
/// - 画中画走公开 `AVPictureInPictureController(playerLayer:)`，并开启 `canStartPictureInPictureAutomaticallyFromInline`；
/// - 锁屏/退后台无 PiP 时自动解绑 `playerLayer.player`，支持真正后台音频续播；
/// - 全屏通过公开的 `FullscreenPlayerViewController` + 弹簧缩放转场无缝搬运同一棵 `stageView`（画面 + 弹幕 + 控制栏），
///   退出全屏不触发系统自动暂停，无需任何轮询纠偏定时器。
struct IOSPlayerSurface: UIViewControllerRepresentable {
    let player: AVPlayer
    let engine: DanmakuEngine?
    let danmakuEnabled: Bool
    let danmakuSettings: DanmakuSettings
    let config: IOSPlayerSurfaceConfig
    var posterURL: URL? = nil

    func makeUIViewController(context: Context) -> IOSPlayerViewController {
        let controller = IOSPlayerViewController()
        controller.apply(player: player,
                         engine: engine,
                         danmakuEnabled: danmakuEnabled,
                         danmakuSettings: danmakuSettings,
                         config: config,
                         posterURL: posterURL)
        return controller
    }

    func updateUIViewController(_ controller: IOSPlayerViewController, context: Context) {
        controller.apply(player: player,
                         engine: engine,
                         danmakuEnabled: danmakuEnabled,
                         danmakuSettings: danmakuSettings,
                         config: config,
                         posterURL: posterURL)
    }
}

// MARK: - AVPlayerLayer 原生视图

private final class PlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer {
        // `layerClass` 固定为 `AVPlayerLayer.self`
        layer as! AVPlayerLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        playerLayer.videoGravity = .resizeAspect
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

// MARK: - 播放器控制器

@MainActor
final class IOSPlayerViewController: UIViewController {
    private static var nextDebugID = 0
    let debugInstanceID: Int = {
        nextDebugID += 1
        return nextDebugID
    }()

    let model = IOSPlayerBarModel()

    /// 统一舞台容器：内嵌与全屏共用这同一棵视图（画面 + 弹幕 + 控制栏），搬运零闪断。
    private let stageView = UIView()
    private let videoView = PlayerLayerView()
    /// 无缝首帧封面过渡层：在 `AVPlayerLayer.isReadyForDisplay` 变为 true 前稳稳盖住黑屏，
    /// 视频第一帧就绪瞬间 0.18s 平滑淡出，彻底消除「封面 → 黑屏 → 出画面」割裂感。
    private let posterImageView: UIImageView = {
        let iv = UIImageView()
        iv.contentMode = .scaleAspectFill
        iv.clipsToBounds = true
        iv.backgroundColor = .clear
        iv.isUserInteractionEnabled = false
        iv.alpha = 0
        return iv
    }()
    private var currentPosterURL: URL?
    private var posterLoadTask: Task<Void, Never>?
    private var readyForDisplayObservation: NSKeyValueObservation?
    private var controlsHost: UIHostingController<IOSPlayerControlOverlay>?
    private var danmakuOverlay: DanmakuOverlayView?
    private weak var danmakuEngine: DanmakuEngine?
    private var danmakuEnabled = true
    private var danmakuSettings = DanmakuSettings.current

    private var player: AVPlayer?
    private var pipController: AVPictureInPictureController?
    private var pipPossibleObservation: NSKeyValueObservation?
    private var pipActiveObservation: NSKeyValueObservation?
    private var isDetachedForBackgroundAudio = false
    private var wasPlayingBeforeInterruption = false

    private(set) var isFullscreen = false
    private var isEmbeddedFullscreen = false
    private var onExitEmbeddedFullscreen: (@MainActor () -> Void)?
    private weak var fullscreenVC: FullscreenPlayerViewController?
    private var audioSessionObservers: [NSObjectProtocol] = []
    private var lifecycleObservers: [NSObjectProtocol] = []

    private let lightHaptic = UIImpactFeedbackGenerator(style: .light)
    private let mediumHaptic = UIImpactFeedbackGenerator(style: .medium)

    private enum PanMode {
        case undecided
        case scrub(startTime: Double, duration: Double)
        case brightness(startValue: Double)
        case volume(startValue: Double)
    }

    private var panMode: PanMode = .undecided
    private var panStartPoint: CGPoint = .zero
    private var lastPanSeekAt: CFTimeInterval = 0
    private lazy var hiddenVolumeView: MPVolumeView = {
        let v = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 1, height: 1))
        v.alpha = 0.001
        return v
    }()
    private var volumeSlider: UISlider? {
        hiddenVolumeView.subviews.first(where: { $0 is UISlider }) as? UISlider
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        stageView.backgroundColor = .black
        stageView.clipsToBounds = true
        stageView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stageView)
        pin(stageView, to: view)

        videoView.translatesAutoresizingMaskIntoConstraints = false
        stageView.addSubview(videoView)
        pin(videoView, to: stageView)

        posterImageView.translatesAutoresizingMaskIntoConstraints = false
        stageView.addSubview(posterImageView)
        pin(posterImageView, to: stageView)

        readyForDisplayObservation = videoView.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
            let ready = layer.isReadyForDisplay
            Task { @MainActor [weak self] in
                self?.handleReadyForDisplay(ready)
            }
        }

        installControlsOverlay()
        installGestures()
        installAudioSession()
        installLifecycleObservers()

        model.onToggleFullscreen = { [weak self] in self?.toggleFullscreen() }
        model.onTogglePictureInPicture = { [weak self] in self?.togglePictureInPicture() }
        model.pictureInPictureActiveProvider = { [weak self] in
            self?.pipController?.isPictureInPictureActive ?? false
        }

        if let player {
            bindPlayerToLayer(player)
        }
        rebuildDanmakuOverlayIfNeeded()
        PlayerDebugHooks.arm(playerController: self)
    }

    override var canBecomeFirstResponder: Bool { true }

    override var keyCommands: [UIKeyCommand]? {
        Self.makePlayerKeyCommands(target: self)
    }

    static func makePlayerKeyCommands(target: AnyObject) -> [UIKeyCommand] {
        let cmds: [(String, Selector, String)] = [
            (" ", #selector(IOSPlayerViewController.kbTogglePlay), "播放 / 暂停"),
            (UIKeyCommand.inputLeftArrow, #selector(IOSPlayerViewController.kbSeekBack), "快退 5 秒"),
            (UIKeyCommand.inputRightArrow, #selector(IOSPlayerViewController.kbSeekForward), "快进 5 秒"),
            ("f", #selector(IOSPlayerViewController.kbToggleFullscreen), "切换全屏"),
            ("d", #selector(IOSPlayerViewController.kbToggleDanmaku), "开关弹幕"),
            ("[", #selector(IOSPlayerViewController.kbSpeedDown), "降低倍速"),
            ("]", #selector(IOSPlayerViewController.kbSpeedUp), "提高倍速"),
        ]
        return cmds.map { input, action, title in
            let cmd = UIKeyCommand(input: input, modifierFlags: [], action: action)
            cmd.discoverabilityTitle = title
            cmd.wantsPriorityOverSystemBehavior = true
            return cmd
        }
    }

    @objc func kbTogglePlay() { model.togglePlay(pokingActivity: true) }
    @objc func kbSeekBack() { model.seekBy(-5) }
    @objc func kbSeekForward() { model.seekBy(5) }
    @objc func kbToggleFullscreen() { toggleFullscreen() }
    @objc func kbToggleDanmaku() {
        guard model.hasDanmakuToggle else { return }
        model.toggleDanmaku()
    }
    @objc func kbSpeedDown() { model.stepSpeed(delta: -1) }
    @objc func kbSpeedUp() { model.stepSpeed(delta: 1) }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        model.resumeTicking()
        becomeFirstResponder()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if !isFullscreen {
            model.pauseTicking()
        }
    }

    deinit {
        for observer in audioSessionObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        for observer in lifecycleObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        pipPossibleObservation?.invalidate()
        pipActiveObservation?.invalidate()
        readyForDisplayObservation?.invalidate()
        posterLoadTask?.cancel()
        if isFullscreen {
            let vc = fullscreenVC
            fullscreenVC = nil
            Task { @MainActor in
                vc?.dismiss(animated: false)
                PlayerPresentationState.shared.setFullscreen(false)
            }
        }
    }

    // MARK: - SwiftUI 同步入口

    func apply(player: AVPlayer,
               engine: DanmakuEngine?,
               danmakuEnabled: Bool,
               danmakuSettings: DanmakuSettings,
               config: IOSPlayerSurfaceConfig,
               posterURL: URL? = nil) {
        let playerChanged = self.player !== player
        self.player = player
        self.danmakuEnabled = danmakuEnabled
        self.danmakuSettings = danmakuSettings
        self.isEmbeddedFullscreen = config.isEmbeddedFullscreen
        self.onExitEmbeddedFullscreen = config.onExitEmbeddedFullscreen
        updatePoster(url: posterURL)

        if isViewLoaded {
            if playerChanged {
                bindPlayerToLayer(player)
            }
            if danmakuEngine !== engine {
                danmakuEngine = engine
                rebuildDanmakuOverlayIfNeeded()
            } else if let overlay = danmakuOverlay {
                syncDanmakuOverlay(overlay)
            }
        } else {
            danmakuEngine = engine
        }

        model.apply(config)
        if config.isEmbeddedFullscreen {
            model.setFullscreen(true)
        }
        model.bind(player: player)
    }

    private func updatePoster(url: URL?) {
        let target = url.flatMap { Formatters.sized($0, .card) } ?? url
        guard target != currentPosterURL else { return }
        currentPosterURL = target
        posterLoadTask?.cancel()
        posterLoadTask = nil

        guard let target else {
            posterImageView.image = nil
            posterImageView.alpha = 0
            return
        }
        // 同步 0ms 查内存缓存：卡片刚放大进来时缓存 100% 命中，彻底避免任何 1 帧黑屏闪烁！
        if let cached = BiliImages.cachedImage(for: target) {
            posterImageView.image = cached
            if !videoView.playerLayer.isReadyForDisplay {
                posterImageView.alpha = 1
            }
            return
        }
        // 切换新视频时立刻清掉旧封面，避免异步加载期间残留上一部视频的缩略图
        posterImageView.image = nil
        posterImageView.alpha = 0
        posterLoadTask = Task { @MainActor [weak self] in
            let loaded = await BiliImages.loadImage(url: target, maxPixelSize: 960)
            guard let self, !Task.isCancelled, self.currentPosterURL == target, let loaded else { return }
            self.posterImageView.image = loaded
            if !self.videoView.playerLayer.isReadyForDisplay {
                self.posterImageView.alpha = 1
            }
        }
    }

    private func handleReadyForDisplay(_ ready: Bool) {
        if ready {
            guard posterImageView.alpha > 0 else { return }
            UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
                self.posterImageView.alpha = 0
            }
        } else if posterImageView.image != nil {
            posterImageView.alpha = 1
        }
    }

    private func syncDanmakuOverlay(_ overlay: DanmakuOverlayView) {
        overlay.player = player
        overlay.enabled = danmakuEnabled
        overlay.apply(settings: danmakuSettings)
    }

    // MARK: - 播放器与画中画绑定

    private func bindPlayerToLayer(_ player: AVPlayer) {
        isDetachedForBackgroundAudio = false
        videoView.playerLayer.player = player
        handleReadyForDisplay(videoView.playerLayer.isReadyForDisplay)
        setupPictureInPictureIfSupported()
        if let overlay = danmakuOverlay {
            syncDanmakuOverlay(overlay)
        }
    }

    private func setupPictureInPictureIfSupported() {
        pipPossibleObservation?.invalidate()
        pipActiveObservation?.invalidate()
        pipController = nil

        guard AVPictureInPictureController.isPictureInPictureSupported(),
              let controller = AVPictureInPictureController(playerLayer: videoView.playerLayer) else {
            model.isPictureInPicturePossible = false
            return
        }
        controller.delegate = self
        // 仅在允许后台续播时退回桌面自动开启画中画，确保「关闭后台音频播放」设置真正生效
        let allowBackground = UserDefaults.standard.object(forKey: "backgroundAudioPlayback") as? Bool ?? true
        controller.canStartPictureInPictureAutomaticallyFromInline = allowBackground
        pipController = controller

        pipPossibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] ctrl, _ in
            let possible = ctrl.isPictureInPicturePossible
            Task { @MainActor in
                self?.model.isPictureInPicturePossible = possible
            }
        }
        pipActiveObservation = controller.observe(\.isPictureInPictureActive, options: [.initial, .new]) { [weak self] ctrl, _ in
            let active = ctrl.isPictureInPictureActive
            Task { @MainActor in
                self?.model.setPictureInPictureActive(active)
            }
        }
    }

    func togglePictureInPicture() {
        guard let pipController else { return }
        if pipController.isPictureInPictureActive {
            pipController.stopPictureInPicture()
        } else if pipController.isPictureInPicturePossible {
            pipController.startPictureInPicture()
        }
    }

    // MARK: - 控制层与弹幕层

    private func installControlsOverlay() {
        let host = UIHostingController(rootView: IOSPlayerControlOverlay(model: model))
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(host)
        stageView.addSubview(host.view)
        pin(host.view, to: stageView)
        host.didMove(toParent: self)
        controlsHost = host
    }

    private func rebuildDanmakuOverlayIfNeeded() {
        danmakuOverlay?.removeFromSuperview()
        danmakuOverlay = nil
        guard let engine = danmakuEngine else { return }
        let overlay = DanmakuOverlayView(engine: engine, player: player)
        overlay.translatesAutoresizingMaskIntoConstraints = false
        // 弹幕挂在画面之上、控制栏之下
        if let controlsView = controlsHost?.view {
            stageView.insertSubview(overlay, belowSubview: controlsView)
        } else {
            stageView.addSubview(overlay)
        }
        pin(overlay, to: stageView)
        syncDanmakuOverlay(overlay)
        danmakuOverlay = overlay
    }

    // MARK: - 公开 API 全屏进出

    func toggleFullscreen() {
        if isEmbeddedFullscreen {
            onExitEmbeddedFullscreen?()
            return
        }
        if isFullscreen {
            exitFullscreen()
        } else {
            enterFullscreen()
        }
    }

    private func enterFullscreen() {
        guard !isFullscreen, fullscreenVC == nil else { return }
        // 进全屏前先同步收起可能打开的倍速/画质/弹幕 popover，防止与全屏模态冲突
        IOSNativeCardPresenter.shared.dismissNow(animated: false)
        model.closeCard()

        guard let presenter = topMostPresenter(),
              presenter.presentedViewController == nil,
              !presenter.isBeingDismissed else { return }

        isFullscreen = true
        PlayerPresentationState.shared.setFullscreen(true)
        // Safari / AVKit 同款节奏：缩放动画开始前先藏起控制栏与弹幕，等落定后再切换全屏态并柔和淡入
        model.setTransitioning(true)
        danmakuOverlay?.alpha = 0
        lightHaptic.impactOccurred()

        // 关键修复：搬运 stageView 前必须先将子控制器 controlsHost 从本控制器解绑，
        // 否则 UIHostingController 视图进入 FullscreenPlayerViewController 而父控制器仍是本对象，
        // 会直接触发 UIKit UIViewControllerHierarchyInconsistency 闪退。
        if let host = controlsHost, host.parent === self {
            host.willMove(toParent: nil)
            host.removeFromParent()
        }

        let sourceFrame = view.convert(view.bounds, to: nil)
        let target = FullscreenPlayerViewController(
            ownerController: self,
            stageView: stageView,
            controlsHost: controlsHost,
            sourceContainer: view,
            sourceFrameInWindow: sourceFrame,
            onEnterComplete: { [weak self] in
                guard let self else { return }
                self.model.setFullscreen(true)
                self.model.setTransitioning(false)
                UIView.animate(withDuration: 0.18) {
                    self.danmakuOverlay?.alpha = 1
                }
            },
            onDismissComplete: { [weak self] in
                self?.finishExitFullscreen()
            }
        )
        // `.overFullScreen` 让底层视频详情页在全屏期间保持存活，退出全屏时背景渐透、画面丝滑缩回原位（与 Safari 一致）
        target.modalPresentationStyle = .overFullScreen
        target.modalPresentationCapturesStatusBarAppearance = true
        target.transitioningDelegate = target
        fullscreenVC = target

        // iPhone 进入全屏时请求横屏（iPad 尊重用户当前方向）
        if UIDevice.current.userInterfaceIdiom == .phone,
           let scene = view.window?.windowScene {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight))
        }

        presenter.present(target, animated: true)
    }

    private func exitFullscreen() {
        guard isFullscreen, let target = fullscreenVC else { return }
        IOSNativeCardPresenter.shared.dismissNow()
        model.closeCard()
        model.setTransitioning(true)
        danmakuOverlay?.alpha = 0
        lightHaptic.impactOccurred()
        target.detachControlsHost()
        target.dismiss(animated: true)
    }

    private func finishExitFullscreen() {
        isFullscreen = false
        fullscreenVC = nil
        PlayerPresentationState.shared.setFullscreen(false)

        if stageView.superview !== view {
            stageView.removeFromSuperview()
            stageView.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(stageView)
            pin(stageView, to: view)
        }
        if let host = controlsHost, host.parent !== self {
            host.willMove(toParent: nil)
            host.removeFromParent()
            addChild(host)
            host.didMove(toParent: self)
        }
        model.setFullscreen(false)
        model.setTransitioning(false)
        UIView.animate(withDuration: 0.18) {
            self.danmakuOverlay?.alpha = 1
        }
        if UIDevice.current.userInterfaceIdiom == .phone,
           let scene = view.window?.windowScene {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
        }
    }

    private func topMostPresenter() -> UIViewController? {
        var top: UIViewController? = view.window?.rootViewController ?? self
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }

    // MARK: - 手势交互（单点显隐 / 双击左右 ±15s 与居中暂停 / 长按 2× / 捏合填充）

    private func installGestures() {
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
        singleTap.numberOfTapsRequired = 1
        singleTap.delegate = self

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.delegate = self
        singleTap.require(toFail: doubleTap)

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.3
        longPress.delegate = self

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinch.delegate = self

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self

        stageView.addGestureRecognizer(singleTap)
        stageView.addGestureRecognizer(doubleTap)
        stageView.addGestureRecognizer(longPress)
        stageView.addGestureRecognizer(pinch)
        stageView.addGestureRecognizer(pan)
        view.addSubview(hiddenVolumeView)
    }

    @objc private func handleSingleTap(_ gesture: UITapGestureRecognizer) {
        model.toggleBarVisibility()
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        guard !model.isLocked else {
            model.toggleBarVisibility()
            return
        }
        let location = gesture.location(in: stageView)
        let width = max(stageView.bounds.width, 1)
        lightHaptic.impactOccurred()
        if !model.isLive && location.x < width * 0.28 {
            let target = max((player?.currentTime().seconds ?? 0) - 15, 0)
            model.seek(to: target)
            model.showTransientHUD(.toast(text: "快退 15 秒", symbol: "gobackward.15"))
        } else if !model.isLive && location.x > width * 0.72 {
            let duration = player?.currentItem?.duration.seconds ?? .infinity
            let current = player?.currentTime().seconds ?? 0
            let target = duration.isFinite ? min(current + 15, duration) : current + 15
            model.seek(to: target)
            model.showTransientHUD(.toast(text: "快进 15 秒", symbol: "goforward.15"))
        } else {
            model.togglePlay(pokingActivity: false)
        }
    }

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard !model.isLive, !model.isLocked else { return }
        switch gesture.state {
        case .began:
            mediumHaptic.impactOccurred()
            model.beginHoldFastForward()
        case .ended, .cancelled, .failed:
            model.endHoldFastForward()
        default:
            break
        }
    }

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        guard !model.isLocked, gesture.state == .ended else { return }
        if gesture.scale > 1.12, videoView.playerLayer.videoGravity != .resizeAspectFill {
            lightHaptic.impactOccurred()
            videoView.playerLayer.videoGravity = .resizeAspectFill
            model.showTransientHUD(.toast(text: "填充画面", symbol: "arrow.up.left.and.arrow.down.right"))
        } else if gesture.scale < 0.88, videoView.playerLayer.videoGravity != .resizeAspect {
            lightHaptic.impactOccurred()
            videoView.playerLayer.videoGravity = .resizeAspect
            model.showTransientHUD(.toast(text: "适应画面", symbol: "arrow.down.right.and.arrow.up.left"))
        }
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard !model.isLocked else { return }
        let translation = gesture.translation(in: stageView)
        switch gesture.state {
        case .began:
            panMode = .undecided
            panStartPoint = gesture.location(in: stageView)
        case .changed:
            if case .undecided = panMode {
                guard hypot(translation.x, translation.y) >= 10 else { return }
                if abs(translation.x) > abs(translation.y) {
                    guard !model.isLive else { return }
                    let current = player?.currentTime().seconds ?? 0
                    let dur = player?.currentItem?.duration.seconds ?? 0
                    guard dur.isFinite && dur > 0 else { return }
                    let start = current.isFinite ? current : 0
                    panMode = .scrub(startTime: start, duration: dur)
                    model.beginScrub(initialPosition: start, knownDuration: dur)
                } else {
                    if panStartPoint.x < stageView.bounds.width * 0.5 {
                        let current = Double(stageView.window?.windowScene?.screen.brightness ?? 0.5)
                        panMode = .brightness(startValue: current)
                    } else {
                        let current = Double(volumeSlider?.value ?? AVAudioSession.sharedInstance().outputVolume)
                        panMode = .volume(startValue: current)
                    }
                }
            }

            switch panMode {
            case .undecided:
                break
            case .scrub(let startTime, let duration):
                let width = max(stageView.bounds.width, 200)
                // 横滑全屏约覆盖 120 秒（短视频按总时长比例缩放）
                let span = min(max(duration, 30), 150)
                let delta = Double(translation.x / width) * span
                let target = min(max(startTime + delta, 0), duration)
                model.setGestureHUD(.scrub(target: target, duration: duration, delta: target - startTime))
                // 走统一的 scrubPreview 状态机：拖动期间锁定进度条 1:1 跟手不回弹，并按 120ms 节流预览画面
                model.updateScrub(target, wakingBar: false)
            case .brightness(let startValue):
                let height = max(stageView.bounds.height, 160)
                let next = min(max(startValue - Double(translation.y / height), 0), 1)
                stageView.window?.windowScene?.screen.brightness = CGFloat(next)
                model.setGestureHUD(.brightness(next))
            case .volume(let startValue):
                let height = max(stageView.bounds.height, 160)
                let next = min(max(startValue - Double(translation.y / height), 0), 1)
                volumeSlider?.value = Float(next)
                model.setGestureHUD(.volume(next))
            }
        case .ended, .cancelled, .failed:
            if case .scrub(let startTime, let duration) = panMode {
                if gesture.state == .ended {
                    let width = max(stageView.bounds.width, 200)
                    let span = min(max(duration, 30), 150)
                    let delta = Double(translation.x / width) * span
                    let target = min(max(startTime + delta, 0), duration)
                    model.endScrub(targetOverride: target, wakingBar: false)
                    lightHaptic.impactOccurred()
                } else {
                    model.cancelScrub()
                }
            }
            panMode = .undecided
            model.setGestureHUD(nil)
        default:
            break
        }
    }

    // MARK: - 音频会话与后台续播

    private func installAudioSession() {
        activateAudioSession()
        let center = NotificationCenter.default
        audioSessionObservers.append(
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                guard let info = note.userInfo,
                      let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch type {
                    case .began:
                        self.wasPlayingBeforeInterruption = (self.player?.timeControlStatus == .playing)
                    case .ended:
                        let shouldResume = (info[AVAudioSessionInterruptionOptionKey] as? UInt)
                            .map { AVAudioSession.InterruptionOptions(rawValue: $0).contains(.shouldResume) } ?? false
                        if self.wasPlayingBeforeInterruption, shouldResume {
                            self.player?.play()
                        }
                        self.wasPlayingBeforeInterruption = false
                    @unknown default:
                        break
                    }
                }
            }
        )
        audioSessionObservers.append(
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
                guard let rawReason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                      AVAudioSession.RouteChangeReason(rawValue: rawReason) == .oldDeviceUnavailable else { return }
                Task { @MainActor [weak self] in
                    self?.player?.pause()
                }
            }
        )
        audioSessionObservers.append(
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.activateAudioSession()
                }
            }
        )
    }

    private func activateAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback)
            try session.setActive(true)
        } catch {
            AppLog.player.warning("音频会话设置失败：\(error.localizedDescription)")
        }
    }

    /// 退到后台且未开启画中画时临时解绑 `AVPlayerLayer.player`，避免系统在切后台瞬间自动暂停音频；
    /// 回到前台后无缝重新挂回画面层。
    private func installLifecycleObservers() {
        let center = NotificationCenter.default
        lifecycleObservers.append(
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let pipActive = self.pipController?.isPictureInPictureActive ?? false
                    let allowBackground = UserDefaults.standard.object(forKey: "backgroundAudioPlayback") as? Bool ?? true
                    // 实时同步自动 PiP 开关，避免用户在播放中途修改设置后仍被旧值接管
                    self.pipController?.canStartPictureInPictureAutomaticallyFromInline = allowBackground
                    guard !pipActive, self.player?.timeControlStatus == .playing else { return }
                    if allowBackground {
                        // 未进入画中画时解绑视频渲染层，保持后台音频续播
                        self.videoView.playerLayer.player = nil
                        self.isDetachedForBackgroundAudio = true
                    } else {
                        self.player?.pause()
                    }
                }
            }
        )
        lifecycleObservers.append(
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isDetachedForBackgroundAudio else { return }
                    self.videoView.playerLayer.player = self.player
                    self.isDetachedForBackgroundAudio = false
                }
            }
        )
    }

    private func pin(_ child: UIView, to container: UIView) {
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            child.topAnchor.constraint(equalTo: container.topAnchor),
            child.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }

    // MARK: - DEBUG 诊断辅助（仅供 PlayerDebugHooks 编译使用）

    var debugOverlayDescription: String {
        "stage=\(stageView.bounds) fullscreen=\(isFullscreen) pip=\(pipController?.isPictureInPictureActive ?? false)"
    }

    func debugDumpLayerOrder() -> String {
        stageView.subviews.map { "\(type(of: $0))(\($0.frame))" }.joined(separator: " -> ")
    }

    func debugStartPictureInPicture() {
        pipController?.startPictureInPicture()
    }

    func debugStopPictureInPicture() {
        pipController?.stopPictureInPicture()
    }
}

// MARK: - UIGestureRecognizerDelegate

extension IOSPlayerViewController: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if model.isBarShown, model.barTop > 0 {
            let point = touch.location(in: stageView)
            if point.y >= model.barTop {
                return false
            }
        }
        return true
    }
}

// MARK: - AVPictureInPictureControllerDelegate

extension IOSPlayerViewController: @preconcurrency AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        model.setPictureInPictureActive(true)
    }

    func pictureInPictureControllerWillStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        model.setPictureInPictureActive(false)
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        model.setPictureInPictureActive(false)
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        completionHandler(true)
    }
}

// MARK: - 全屏容器与弹簧缩放转场（100% 公开 UIKit API）

@MainActor
private final class FullscreenPlayerViewController: UIViewController, UIViewControllerTransitioningDelegate {
    weak var ownerController: IOSPlayerViewController?
    let stageView: UIView
    weak var controlsHost: UIViewController?
    weak var sourceContainer: UIView?
    let sourceFrameInWindow: CGRect
    let onEnterComplete: () -> Void
    let onDismissComplete: () -> Void

    init(ownerController: IOSPlayerViewController,
         stageView: UIView,
         controlsHost: UIViewController?,
         sourceContainer: UIView,
         sourceFrameInWindow: CGRect,
         onEnterComplete: @escaping () -> Void,
         onDismissComplete: @escaping () -> Void) {
        self.ownerController = ownerController
        self.stageView = stageView
        self.controlsHost = controlsHost
        self.sourceContainer = sourceContainer
        self.sourceFrameInWindow = sourceFrameInWindow
        self.onEnterComplete = onEnterComplete
        self.onDismissComplete = onDismissComplete
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var canBecomeFirstResponder: Bool { true }
    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .allButUpsideDown }

    override var keyCommands: [UIKeyCommand]? {
        var list = IOSPlayerViewController.makePlayerKeyCommands(target: self)
        let esc = UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(kbToggleFullscreen))
        esc.discoverabilityTitle = "退出全屏"
        esc.wantsPriorityOverSystemBehavior = true
        list.append(esc)
        return list
    }

    @objc func kbTogglePlay() { ownerController?.kbTogglePlay() }
    @objc func kbSeekBack() { ownerController?.kbSeekBack() }
    @objc func kbSeekForward() { ownerController?.kbSeekForward() }
    @objc func kbToggleFullscreen() { ownerController?.kbToggleFullscreen() }
    @objc func kbToggleDanmaku() { ownerController?.kbToggleDanmaku() }
    @objc func kbSpeedDown() { ownerController?.kbSpeedDown() }
    @objc func kbSpeedUp() { ownerController?.kbSpeedUp() }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        becomeFirstResponder()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
    }

    func attachStageFullBounds() {
        stageView.removeFromSuperview()
        stageView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stageView)
        NSLayoutConstraint.activate([
            stageView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            stageView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stageView.topAnchor.constraint(equalTo: view.topAnchor),
            stageView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        view.layoutIfNeeded()
        if let host = controlsHost, host.parent !== self {
            host.willMove(toParent: nil)
            host.removeFromParent()
            addChild(host)
            host.didMove(toParent: self)
        }
    }

    func detachControlsHost() {
        if let host = controlsHost, host.parent === self {
            host.willMove(toParent: nil)
            host.removeFromParent()
        }
    }

    func animationController(forPresented presented: UIViewController,
                             presenting: UIViewController,
                             source: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        FullscreenZoomAnimator(presenting: true, owner: self)
    }

    func animationController(forDismissed dismissed: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        FullscreenZoomAnimator(presenting: false, owner: self)
    }
}

private final class FullscreenZoomAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    let presenting: Bool
    weak var owner: FullscreenPlayerViewController?

    init(presenting: Bool, owner: FullscreenPlayerViewController) {
        self.presenting = presenting
        self.owner = owner
    }

    func transitionDuration(using transitionContext: UIViewControllerContextTransitioning?) -> TimeInterval {
        UIAccessibility.isReduceMotionEnabled ? 0.16 : 0.36
    }

    func animateTransition(using transitionContext: UIViewControllerContextTransitioning) {
        guard let owner else {
            transitionContext.completeTransition(false)
            return
        }
        let container = transitionContext.containerView
        let duration = transitionDuration(using: transitionContext)

        if presenting {
            guard let toView = transitionContext.view(forKey: .to) else {
                transitionContext.completeTransition(false)
                return
            }
            toView.frame = container.bounds
            toView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            toView.alpha = 0
            container.addSubview(toView)

            // Safari 同款渐暗黑底：随着画面从页内放大平滑淡入纯黑背景
            let backdrop = UIView(frame: container.bounds)
            backdrop.backgroundColor = .black
            backdrop.alpha = 0
            container.addSubview(backdrop)

            let stage = owner.stageView
            let startFrame = container.convert(owner.sourceFrameInWindow, from: nil)
            let isIPadWide = UIDevice.current.userInterfaceIdiom == .pad && container.bounds.width >= 820
            stage.removeFromSuperview()
            stage.translatesAutoresizingMaskIntoConstraints = true
            stage.frame = startFrame
            stage.layer.cornerCurve = .continuous
            stage.layer.cornerRadius = isIPadWide ? 20 : 0
            stage.layoutIfNeeded()
            container.addSubview(stage)

            // 临界阻尼弹簧（dampingRatio = 1.0）：与 Safari / AVKit 全屏一致，圆角 20→0 平滑展开
            let animator = UIViewPropertyAnimator(duration: duration, dampingRatio: 1.0) {
                backdrop.alpha = 1
                stage.frame = container.bounds
                stage.layer.cornerRadius = 0
                stage.layoutIfNeeded()
            }
            animator.addCompletion { _ in
                toView.alpha = 1
                backdrop.removeFromSuperview()
                owner.attachStageFullBounds()
                owner.onEnterComplete()
                transitionContext.completeTransition(!transitionContext.transitionWasCancelled)
            }
            animator.startAnimation()
        } else {
            guard let fromView = transitionContext.view(forKey: .from) else {
                owner.onDismissComplete()
                transitionContext.completeTransition(false)
                return
            }
            let targetFrame: CGRect = {
                if let src = owner.sourceContainer, src.window != nil {
                    return container.convert(src.convert(src.bounds, to: nil), from: nil)
                }
                return container.convert(owner.sourceFrameInWindow, from: nil)
            }()

            // 先铺一层纯黑渐隐底，隐藏 fromView，画面从全屏平滑缩回底层详情页里的精确落点
            let backdrop = UIView(frame: container.bounds)
            backdrop.backgroundColor = .black
            backdrop.alpha = 1
            container.addSubview(backdrop)

            let stage = owner.stageView
            let currentFrame = stage.convert(stage.bounds, to: container)
            let isIPadWide = UIDevice.current.userInterfaceIdiom == .pad && container.bounds.width >= 820
            stage.removeFromSuperview()
            stage.translatesAutoresizingMaskIntoConstraints = true
            stage.frame = currentFrame
            stage.layer.cornerCurve = .continuous
            stage.layer.cornerRadius = 0
            stage.layoutIfNeeded()
            container.addSubview(stage)
            fromView.alpha = 0

            let animator = UIViewPropertyAnimator(duration: duration, dampingRatio: 1.0) {
                backdrop.alpha = 0
                stage.frame = targetFrame
                stage.layer.cornerRadius = isIPadWide ? 20 : 0
                stage.layoutIfNeeded()
            }
            animator.addCompletion { _ in
                stage.layer.cornerRadius = 0
                backdrop.removeFromSuperview()
                fromView.removeFromSuperview()
                owner.onDismissComplete()
                transitionContext.completeTransition(!transitionContext.transitionWasCancelled)
            }
            animator.startAnimation()
        }
    }
}
#endif
