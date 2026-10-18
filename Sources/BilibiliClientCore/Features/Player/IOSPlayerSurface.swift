#if os(iOS)
import AVFoundation
import AVKit
import Combine
import SwiftUI
import UIKit

// MARK: - 入口

/// iOS 播放画面：系统 `AVPlayerViewController` 做内核 + 自绘控制层。
///
/// 为什么内核要交回 AVPlayerViewController：**进出全屏的动画由 AVKit 自己跑**。
/// 自建全屏（把播放视图搬进另一个容器、再用 transform 缩放）无论怎么调时长与曲线，
/// 本质都是在模仿那条动画；只有把转场交回 AVKit，缩放 + 旋转 + 系统栏退场才是
/// 同一段原生动画，并且随系统版本自动保持一致。
///
/// 自绘控制层挂在 `contentOverlayView` 上——这是 AVKit 明确给自定义视图留的那一层
/// （排在画面之上、系统控件之下），进全屏时由 AVKit 随画面一起搬进它的全屏容器。
/// 于是「控制栏 100% 自绘」与「动画 100% 原生」不再冲突：
/// - 栏：进度/时间码/空降标记/播放暂停/弹幕开关/弹幕设置/倍速/画质/AirPlay/画中画
/// - 动画：AVKit 那条路径，我们不参与、不驱动
///
/// 内核仍是同一个 `AVPlayer`：解码、缓冲、投屏、锁屏上报都不变。
struct IOSPlayerSurface: UIViewControllerRepresentable {
    let player: AVPlayer
    /// 弹幕引擎；直播没有叠加弹幕时传 nil
    let engine: DanmakuEngine?
    let danmakuEnabled: Bool
    /// 弹幕外观/行为设置（不透明度、字号、显示区域、显示类型…）
    let danmakuSettings: DanmakuSettings
    /// 控制层的展示状态与动作
    var config: IOSPlayerSurfaceConfig = .init()

    func makeUIViewController(context: Context) -> IOSPlayerViewController {
        let controller = IOSPlayerViewController()
        controller.player = player
        controller.install(engine: engine,
                           enabled: danmakuEnabled,
                           settings: danmakuSettings)
        controller.model.apply(config)
        controller.model.bind(player: player)
        PlayerDebugHooks.arm(playerController: controller)
        return controller
    }

    func updateUIViewController(_ controller: IOSPlayerViewController, context: Context) {
        if controller.player !== player {
            controller.player = player
            controller.model.bind(player: player)
        }
        controller.setDanmaku(enabled: danmakuEnabled, settings: danmakuSettings)
        controller.model.apply(config)
    }
}

// MARK: - 播放器视图控制器

/// `AVPlayerViewController` 的自建壳：AVKit 负责画面与全屏转场，这里负责
/// 弹幕层、自绘控制层、触摸手势、画中画与音频会话。
///
/// 为什么不直接把 `AVPlayerViewController` 交给 SwiftUI：页面侧要 `.id(player)`
/// 换实例，AVKit 的内部状态（全屏中/画中画中）就会跟着整个重建。包一层之后
/// AVKit 控制器只在本 VC 的 `loadView` 里建一次，换播放器只是改 `player` 属性。
final class IOSPlayerViewController: UIViewController {
    /// 控制层的状态中枢（由本 VC 持有，页面侧不感知）
    let model = IOSPlayerBarModel()

    /// AVKit 的控制器：画面渲染与全屏转场都归它
    private var avController: AVPlayerViewController?

    /// 换播放器时重新绑画中画，顺带把音频会话激活一次（首次起播即生效）
    var player: AVPlayer? {
        didSet {
            guard player !== oldValue else { return }
            avController?.player = player
            player?.allowsExternalPlayback = true
            rebuildPictureInPicture()
            configureAudioSession()
        }
    }

    /// AVKit 内部那个 `AVPlayerLayer`：iOS 头文件里没有公开的 `playerLayer`
    /// （那是 tvOS/visionOS 的），而实测里 `AVPlayerViewController.view` 的根层
    /// **也不是** `AVPlayerLayer`（`as?` 直接失败，画中画因此建不起来）。
    /// 只能从根层往下找第一个 `AVPlayerLayer`——AVKit 渲染视频用的就是它。
    private var avPlayerLayer: AVPlayerLayer? {
        guard let root = avController?.view.layer else { return nil }
        if let direct = root as? AVPlayerLayer { return direct }
        return Self.findPlayerLayer(in: root)
    }

    /// 深度有限地找 `AVPlayerLayer`：AVKit 的层树不深，找到即停；
    /// 限深也避免在最坏情况下遍历整棵树。
    private static func findPlayerLayer(in layer: CALayer, depth: Int = 0) -> AVPlayerLayer? {
        guard depth < 4 else { return nil }
        for sub in layer.sublayers ?? [] {
            if let player = sub as? AVPlayerLayer { return player }
            if let found = findPlayerLayer(in: sub, depth: depth + 1) { return found }
        }
        return nil
    }

    private var danmakuView: DanmakuOverlayView?
    /// 控制层的 SwiftUI 宿主（iOS 没有 `UIHostingView`，只能用 `UIHostingController`）
    private var controlsHost: UIHostingController<IOSPlayerControlOverlay>?

    private var pipController: AVPictureInPictureController?
    private var pipObserver: NSKeyValueObservation?
    private var pipActiveObserver: NSKeyValueObservation?
    private var pipVisibilityCancellable: AnyCancellable?

    /// 系统全屏呈现中：只由 AVKit 的 delegate 回调写（见 `PlayerKitBridge`），
    /// 不靠猜 `onDisappear` 的语义——系统全屏同样会让本页 disappear。
    private(set) var isFullscreen = false

    /// 调试钩子用：走产品同一条路径开关画中画，并 dump 覆盖层子视图层级
    func debugStartPictureInPicture() { togglePictureInPicture() }
    func debugStopPictureInPicture() { togglePictureInPicture() }

    /// 调试钩子用：AVKit 覆盖层的现状（栏与弹幕层在不在、多大）
    var debugOverlayDescription: String {
        guard let av = avController, let overlay = av.contentOverlayView else { return "overlay=nil" }
        let inWindow = overlay.window != nil
        let controls = controlsHost?.view.map {
            String(format: "frame=%.0fx%.0f subviews=%d", $0.frame.width, $0.frame.height, $0.subviews.count)
        } ?? "nil"
        let danmaku = danmakuView.map { String(format: "%.0fx%.0f", $0.frame.width, $0.frame.height) } ?? "nil"
        return String(format: "overlay=%.0fx%.0f inWindow=%d controls=[%@] danmaku=%@",
                      overlay.frame.width, overlay.frame.height, inWindow ? 1 : 0, controls, danmaku)
    }

    /// 调试钩子用：AVKit 内核视图（逐帧几何采样的目标）
    var debugKernelView: UIView? { avController?.view }

    func debugDumpLayerOrder() {
        let overlay = avController?.contentOverlayView
        let names = overlay?.subviews.map { String(describing: type(of: $0)) } ?? []
        PlayerDebugHooks.lifecycle("overlay subviews top→bottom=\(names.reversed()) "
            + "barVisible=\(model.isBarShown) "
            + "pipActive=\(model.isPictureInPictureActive) "
            + "fullscreen=\(isFullscreen) "
            + "layerIsAVPlayerLayer=\(avPlayerLayer != nil)")
    }

    private var tapGesture: UITapGestureRecognizer?
    private var doubleTapGesture: UITapGestureRecognizer?
    private var holdGesture: UILongPressGestureRecognizer?
    private var holdActive = false

    private var interruptionObserver: NSObjectProtocol?
    private var routeObserver: NSObjectProtocol?
    /// 音频打断（来电/Siri）期间是否需要我们自动恢复
    private var shouldResumeAfterInterruption = false

    /// 调试用：SwiftUI 什么时候建/拆了这个播放器控制器，一眼能看出来
    private static var nextInstance = 0
    let debugInstanceID: Int

    override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
        Self.nextInstance += 1
        debugInstanceID = Self.nextInstance
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: - 装配

    override func loadView() {
        view = UIView(frame: .zero)
        view.backgroundColor = .black

        let av = AVPlayerViewController()
        av.player = player
        av.videoGravity = .resizeAspect
        // 系统控件条关掉：进度条要画空降标记、倍速/画质/弹幕都要入口，这些系统那条
        // 线都给不了。全屏入口改由自绘栏调 AVKit 的转场 selector（见 PlayerKitBridge）。
        av.showsPlaybackControls = false
        // 画中画由本 VC 自己持有控制器（Apple 给自定义播放器的公开路径）。
        // AVKit 内部那份必须关掉，否则同一个 playerLayer 上挂两个控制器。
        av.allowsPictureInPicturePlayback = false
        av.canStartPictureInPictureAutomaticallyFromInline = false
        // 「正在播放」统一由 SystemMediaCenter 上报，避免与 AVKit 互相覆盖
        av.updatesNowPlayingInfoCenter = false
        // 关掉「暂停帧分析」：AVKit 会据此在画面右下角画一颗「识别实况文字」
        // （Live Text）按钮。我们的控制栏是全自绘的，那颗按钮既不受我们控制、
        // 也与这套 UI 无关，直接关掉（默认是 YES）。
        if #available(iOS 16.0, *) {
            av.allowsVideoFrameAnalysis = false
        }
        av.delegate = PlayerKitBridge.shared
        addChild(av)
        av.view.frame = view.bounds
        av.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(av.view)
        av.didMove(toParent: self)
        avController = av
        PlayerKitBridge.shared.attach(self, to: av)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        installOverlays()

        model.onToggleFullscreen = { [weak self] in self?.toggleFullscreen() }
        model.onTogglePictureInPicture = { [weak self] in self?.togglePictureInPicture() }

        // 弹幕 reseed 原因接到调试日志（只有开了 -playerDebug 才写）：
        // 「暂停时播放头向已解码帧收敛」会被当成拖动而清屏重发，
        // 那条误判只能靠这条时间线看出来。
        DanmakuEngine.onReseed = { wasPlaying, nowPlaying, delta in
            PlayerDebugHooks.lifecycle(String(format: "danmaku reseed: wasPlaying=%d nowPlaying=%d delta=%.4f",
                                              wasPlaying ? 1 : 0, nowPlaying ? 1 : 0, delta))
        }

        configureAudioSession()
        rebuildPictureInPicture()
        bindDanmakuToPictureInPicture()
        PlayerDebugHooks.lifecycle("player VC #\(debugInstanceID) loaded, player=\(player != nil)")
    }

    /// 把自绘控制层与弹幕层挂进 AVKit 的覆盖层。
    ///
    /// **只挂视图、不 addChild**：AVKit 进全屏时把覆盖层连同其子视图一起搬进内部的
    /// 全屏容器；若宿主 `UIHostingController` 的 parent 还挂在别处，UIKit 会抛
    /// `UIViewControllerHierarchyInconsistency` 直接把进程 abort 掉（这条踩过）。
    /// 本 VC 强持有宿主，SwiftUI 的更新只依赖「视图在树里 + 有人持有」两件事。
    /// 诊断：把三层几何写进 Documents（-geomDiag 启动时周期采样）
    private func startGeometryDiagnostics(overlay: UIView) {
        guard ProcessInfo.processInfo.arguments.contains("-geomDiag") else { return }
        Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            let lines = [
                "playerView=\(self.view.bounds.size)",
                "avControllerView=\(self.avController?.view.bounds.size ?? .zero)",
                "overlay=\(overlay.bounds.size)",
                "controlsHost=\(self.controlsHost?.view.bounds.size ?? .zero)",
                "controlsHostFrame=\(self.controlsHost?.view.frame ?? .zero)",
            ].joined(separator: "\n")
            guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
            try? lines.write(to: dir.appendingPathComponent("geom.txt"), atomically: true, encoding: .utf8)
        }
    }

    private func installOverlays() {
        guard let overlay = avController?.contentOverlayView else { return }
        startGeometryDiagnostics(overlay: overlay)

        let host = UIHostingController(rootView: IOSPlayerControlOverlay(model: model))
        host.view.backgroundColor = .clear
        host.view.frame = overlay.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlay.addSubview(host.view)
        controlsHost = host

        if let engine = danmakuEngine {
            let danmaku = DanmakuOverlayView(engine: engine, player: player)
            danmaku.frame = overlay.bounds
            danmaku.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            danmaku.enabled = danmakuEnabledSnapshot
            danmaku.apply(settings: danmakuSettingsSnapshot)
            // 拖进度条时把预览时间喂给弹幕：拖动中 currentTime 不动，
            // 不喂预览时间弹幕就僵在原地（与 macOS 同一条跟手链路）
            danmaku.scrubTime = { [weak self] in
                guard let self, self.model.isScrubbing else { return nil }
                return self.model.scrubPreview
            }
            // 排在控制层之下：弹幕不该盖住按钮
            overlay.insertSubview(danmaku, belowSubview: host.view)
            danmakuView = danmaku
        }

        installGestures()
    }

    deinit {
        // 页面被 SwiftUI 拆掉时可能正处全屏。这里必须自己收干净，否则会留下
        // `PlayerPresentationState.isFullscreen` 永远为 true，之后每次
        // `onDisappear` 都被当成「只是被全屏盖住」跳过 → 播放器再也停不下来。
        if isFullscreen { PlayerPresentationState.shared.setFullscreen(false) }
        // deinit 不在 MainActor 隔离域里；UIKit 的 dealloc 本来就在主线程，
        // assumeIsolated 只是把这件事告诉编译器。
        MainActor.assumeIsolated {
            PlayerKitBridge.shared.detach(from: self.avController)
        }
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        pipObserver?.invalidate()
        pipActiveObserver?.invalidate()
    }

    // MARK: - 弹幕

    /// 装载参数（一次性）：真正的建层在 `viewDidLoad`，那时覆盖层才存在
    private var danmakuEngine: DanmakuEngine?
    private var danmakuEnabledSnapshot = true
    private var danmakuSettingsSnapshot = DanmakuSettings.default

    func install(engine: DanmakuEngine?, enabled: Bool, settings: DanmakuSettings) {
        danmakuEngine = engine
        danmakuEnabledSnapshot = enabled
        danmakuSettingsSnapshot = settings
        setDanmaku(enabled: enabled, settings: settings)
    }

    func setDanmaku(enabled: Bool, settings: DanmakuSettings) {
        danmakuEnabledSnapshot = enabled
        danmakuSettingsSnapshot = settings
        danmakuView?.enabled = enabled
        danmakuView?.apply(settings: settings)
    }

    // MARK: - 生命周期

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        model.resumeTicking()
        model.pokeActivity()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // 被别的页面盖住时停掉 0.25s 节拍：栏看不见，没必要继续刷。
        // 系统全屏会让本页 disappear，那种情况不能停。
        if !isFullscreen { model.pauseTicking() }
    }

    /// AVKit 的全屏开始/结束只告诉 delegate，这里把状态同步给控制层与页面。
    /// 由 `PlayerKitBridge`（唯一的 AVPlayerViewControllerDelegate）转进来。
    func noteFullscreenBegan() {
        isFullscreen = true
        PlayerPresentationState.shared.setFullscreen(true)
        model.setFullscreen(true)
    }

    func noteFullscreenEnded() {
        isFullscreen = false
        PlayerPresentationState.shared.setFullscreen(false)
        model.setFullscreen(false)
    }

    /// 画中画起止同样由 bridge 转进来（状态只认 AVKit 给的事实）
    func notePictureInPicture(active: Bool) {
        model.setPictureInPictureActive(active)
    }

    // MARK: - 触摸手势

    /// 点按画面切换控制栏；双击画面暂停/恢复；长按画面 2 倍速（松开恢复）。
    ///
    /// 三颗手势都挂在覆盖层上，`cancelsTouchesInView = false`：控件自己的触摸照常
    /// 送达，只有落在画面区域（栏以上）的触摸才参与这里的判定。
    ///
    /// 单击**必须**等双击失败才生效（`require(toFail:)`）：否则双击的第一下会先
    /// 把控制栏唤出来，第二次点又收起，看起来就是「双击把栏闪了一下」，
    /// 而用户想要的只是暂停。
    private func installGestures() {
        guard let overlay = avController?.contentOverlayView else { return }

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.cancelsTouchesInView = false
        doubleTap.delegate = self
        overlay.addGestureRecognizer(doubleTap)
        doubleTapGesture = doubleTap

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        tap.require(toFail: doubleTap)
        overlay.addGestureRecognizer(tap)
        tapGesture = tap

        let hold = UILongPressGestureRecognizer(target: self, action: #selector(handleHold(_:)))
        hold.minimumPressDuration = 0.3
        hold.cancelsTouchesInView = false
        hold.delegate = self
        overlay.addGestureRecognizer(hold)
        holdGesture = hold
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended else { return }
        model.toggleBarVisibility()
    }

    /// 双击画面：暂停 / 恢复。
    ///
    /// 与点按切栏一样**不唤控制栏**：这是纯播放控制手势，唤栏会盖住画面。
    /// 走 `togglePlay()`（与栏上那颗按钮、空格键同一条路径），所以暂停态的
    /// 时间收敛、弹幕钉住等既有行为都自动一致。
    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended else { return }
        // `pokingActivity: false`：这是纯播放控制手势，不能顺带把控制栏唤出来
        model.togglePlay(pokingActivity: false)
    }

    /// 长按画面：按住 2 倍速，松开/取消时恢复按住前的播放状态。
    /// 与 macOS 长按右方向键同一套语义（暂停中按住 → 以 2 倍速起播）。
    @objc private func handleHold(_ gesture: UILongPressGestureRecognizer) {
        switch gesture.state {
        case .began:
            guard !holdActive else { return }
            holdActive = true
            model.beginHoldFastForward()
        case .ended, .cancelled, .failed:
            guard holdActive else { return }
            holdActive = false
            model.endHoldFastForward()
        default:
            break
        }
    }

    /// 落在控制栏区域内的触摸不参与「点按切栏」和「长按 2 倍速」。
    /// 栏的顶边由覆盖层自己量出来写进 `model.barTop`，所以栏多高都不用在这里写死。
    ///
    /// 栏收起时（`isBarVisible == false`）不再排除：那几颗按钮已经不接收触摸了，
    /// 点在原栏位上应当按「点画面」处理，否则就会「栏一收，下半屏点不动」。
    private func isTouchInControlBar(_ gesture: UIGestureRecognizer) -> Bool {
        guard model.isBarVisible, model.barTop > 0, let host = controlsHost else { return false }
        return gesture.location(in: host.view).y >= model.barTop
    }

    // MARK: - 画中画

    /// 用 AVKit 的 `AVPlayerLayer` 建画中画控制器。
    /// 每次换播放器都要重建：`AVPictureInPictureController(playerLayer:)` 与层绑死。
    private func rebuildPictureInPicture() {
        pipObserver?.invalidate()
        pipObserver = nil
        pipActiveObserver?.invalidate()
        pipActiveObserver = nil
        pipController = nil

        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            model.isPictureInPicturePossible = false
            model.pictureInPictureActiveProvider = nil
            return
        }
        // AVKit 的 AVPlayerLayer 要等它自己开始渲染才存在：`viewDidLoad` 这一刻常常
        // 还取不到，此时必须稍后重试，否则画中画永远建不起来（按钮在、点了没反应）。
        guard let playerLayer = avPlayerLayer else {
            schedulePictureInPictureRetry()
            return
        }
        guard let controller = AVPictureInPictureController(playerLayer: playerLayer) else {
            model.isPictureInPicturePossible = false
            return
        }
        controller.delegate = PlayerKitBridge.shared
        PlayerKitBridge.shared.attach(self, playerLayer: playerLayer)
        pipController = controller
        pipRetryAttempts = 0
        model.isPictureInPicturePossible = controller.isPictureInPicturePossible
        model.pictureInPictureActiveProvider = { [weak controller] in
            controller?.isPictureInPictureActive ?? false
        }
        pipObserver = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) {
            [weak self] controller, _ in
            Task { @MainActor in self?.model.isPictureInPicturePossible = controller.isPictureInPicturePossible }
        }
        // 起止都以控制器自己的状态为准：delegate 回调只是加速器，
        // 漏了也能靠这一份 KVO 把栏恢复回来
        pipActiveObserver = controller.observe(\.isPictureInPictureActive, options: [.new]) {
            [weak self] controller, _ in
            Task { @MainActor in self?.model.setPictureInPictureActive(controller.isPictureInPictureActive) }
        }
    }

    /// 建不出画中画控制器时的有界重试：AVKit 的层什么时候出现不可预期，
    /// 但一定会在起播前后出现；重试到拿到为止，拿不到就放弃（不无限轮询）。
    private var pipRetryAttempts = 0
    private static let pipRetryLimit = 20

    private func schedulePictureInPictureRetry() {
        guard pipRetryAttempts < Self.pipRetryLimit, pipController == nil else { return }
        pipRetryAttempts += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.pipController == nil else { return }
            self.rebuildPictureInPicture()
        }
    }

    private func togglePictureInPicture() {
        guard let controller = pipController else { return }
        if controller.isPictureInPictureActive {
            controller.stopPictureInPicture()
        } else {
            controller.startPictureInPicture()
        }
    }

    /// 弹幕层跟着画中画走：浮窗期间页内这块本来就被系统盖住，多画一层弹幕没有意义。
    ///
    /// 与栏的可见性同一个来源（`model.isPictureInPictureActive`），所以只要那个标志
    /// 是对的，这里就不可能单独卡在「藏起来」的状态。
    private func bindDanmakuToPictureInPicture() {
        pipVisibilityCancellable = model.$isPictureInPictureActive
            .receive(on: RunLoop.main)
            .sink { [weak self] active in
                self?.danmakuView?.isHidden = active
            }
    }

    // MARK: - 全屏

    /// 进/出全屏：整个交给 AVKit 自己的转场入口，动画由系统跑。
    func toggleFullscreen() {
        guard let av = avController else { return }
        PlayerKitBridge.shared.toggleFullscreen(av)
    }

    // MARK: - 音频会话

    /// `.playback` 类别：后台继续播、锁屏可控、来电打断时按系统建议暂停/恢复。
    /// 这里不 `setActive(false)`：播放器是全局单例，页面切换不该把会话拆掉。
    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .moviePlayback)
            try session.setActive(true)
        } catch {
            AppLog.player.warning("音频会话设置失败：\(error.localizedDescription)")
        }
        guard interruptionObserver == nil else { return }

        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: session, queue: .main
        ) { [weak self] note in
            guard let self,
                  let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            switch type {
            case .began:
                self.shouldResumeAfterInterruption = self.player?.timeControlStatus == .playing
                self.player?.pause()
            case .ended:
                let raw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                let options = AVAudioSession.InterruptionOptions(rawValue: raw)
                if self.shouldResumeAfterInterruption, options.contains(.shouldResume) {
                    self.player?.play()
                }
                self.shouldResumeAfterInterruption = false
            @unknown default:
                self.shouldResumeAfterInterruption = false
            }
        }

        // 拔耳机/断开蓝牙：按系统惯例暂停
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: session, queue: .main
        ) { [weak self] note in
            guard let self,
                  let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
            self.player?.pause()
        }
    }
}

// MARK: - 手势判定

extension IOSPlayerViewController: UIGestureRecognizerDelegate {
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        // 控制栏区域内的触摸交给控件自己，这里不抢
        guard gestureRecognizer === tapGesture
                || gestureRecognizer === doubleTapGesture
                || gestureRecognizer === holdGesture else { return true }
        return !isTouchInControlBar(gestureRecognizer)
    }
}

// MARK: - AVKit 回调中枢

/// AVKit 的 delegate 中枢（进程内单例）。
///
/// 为什么单例：两个 delegate 都是**弱引用**。若让播放 VC 自己当 delegate，
/// 全屏期间 AVKit 会把内容搬进它内部的 `AVFullScreenViewController`，那一段时间里
/// 「谁还是 delegate、delegate 还活着吗」根本说不清。单例只做两件事：
/// 把事件转给「当前还活着的那个播放 VC」，以及按 AVKit 的要求在转场回调里交差。
@MainActor
final class PlayerKitBridge: NSObject,
                            @preconcurrency AVPlayerViewControllerDelegate,
                            @preconcurrency AVPictureInPictureControllerDelegate {
    static let shared = PlayerKitBridge()

    private var owners: [ObjectIdentifier: IOSPlayerViewController] = [:]
    private var pipOwners: [ObjectIdentifier: IOSPlayerViewController] = [:]

    /// 退出全屏的纠偏：AVKit 默认「用户退出全屏就自动暂停」，那一下不是用户要的
    /// （他只是退出全屏），要按退出前的状态纠回来。
    private var resumeTimer: Timer?
    private var pausedSince: Date?
    private var playbackObservation: NSKeyValueObservation?
    /// 「刚刚还在播」的判定窗口：系统的自动暂停可能发生在 willEnd 回调之前的几帧里
    private static let recentlyPlayingInterval: TimeInterval = 0.35
    /// 纠偏窗口与轮询间隔
    private static let exitResumeWindow: TimeInterval = 1.0
    private static let exitResumeStep: TimeInterval = 0.1

    private override init() { super.init() }

    func attach(_ owner: IOSPlayerViewController, to av: AVPlayerViewController) {
        owners[ObjectIdentifier(av)] = owner
    }

    func attach(_ owner: IOSPlayerViewController, playerLayer: AVPlayerLayer) {
        pipOwners[ObjectIdentifier(playerLayer)] = owner
    }

    func detach(from av: AVPlayerViewController?) {
        guard let av else { return }
        owners[ObjectIdentifier(av)] = nil
        stopTrackingPlayback()
    }

    private func owner(for av: AVPlayerViewController) -> IOSPlayerViewController? {
        owners[ObjectIdentifier(av)]
    }

    // MARK: 全屏转场

    /// 进/出全屏：调 AVKit 自己的转场入口，动画完全由系统跑。
    ///
    /// iOS 头文件里没有公开的 `enterFullScreen`（只有 delegate 回调），所以走 AVKit
    /// 自己的 selector：探测候选、命中即调。实测本系统 `enterFullScreen:` 与
    /// `enterFullScreenAnimated:completionHandler:` 都 responds=true。
    /// 与 macOS 侧 `enterFullScreen:` 的探测是同一套做法。
    func toggleFullscreen(_ av: AVPlayerViewController) {
        let exiting = PlayerPresentationState.shared.isFullscreen
        let names = exiting
            ? ["exitFullscreen:", "exitFullScreenAnimated:completionHandler:",
               "exitFullScreenWithCompletion:"]
            : ["enterFullScreen:", "enterFullScreenAnimated:completionHandler:",
               "enterFullScreenWithCompletion:"]
        if PlayerDebugHooks.mode != nil {
            PlayerDebugHooks.lifecycle("avkit toggle: exiting=\(exiting) trying=\(names.joined(separator: ","))")
        }
        for name in names where perform(av, selector: name) {
            if PlayerDebugHooks.mode != nil { PlayerDebugHooks.lifecycle("avkit toggle: hit \(name)") }
            return
        }
        PlayerDebugHooks.lifecycle("avkit toggle: NO CANDIDATE RESPONDS")
    }

    /// 按名字调用 AVKit 的 selector（单参 sender 或带 Bool + completion 两种形态）
    @discardableResult
    private func perform(_ av: AVPlayerViewController, selector name: String) -> Bool {
        let selector = NSSelectorFromString(name)
        guard av.responds(to: selector) else { return false }
        if name.contains("completionHandler") || name.contains("WithCompletion") {
            typealias Transition = @convention(c) (AnyObject, Selector, Bool,
                                                   @convention(block) () -> Void) -> Void
            let call = unsafeBitCast(av.method(for: selector), to: Transition.self)
            call(av, selector, true, {})
        } else {
            _ = av.perform(selector, with: nil)
        }
        return true
    }

    /// 关掉 AVKit 的「用户退出全屏就自动暂停播放」。
    ///
    /// `canPausePlaybackWhenExitingFullScreen` 默认开着，且只对「经系统控件/手势退出」
    /// 生效——表现就是「点了退出全屏，播放自己停了」。这个开关在公开头文件里没有，
    /// 只能探测私有设置器；找不到也不影响正确性（下面的纠偏会把暂停纠回来）。
    private func disablePauseOnFullscreenExit(_ av: AVPlayerViewController) {
        let selector = NSSelectorFromString("setCanPausePlaybackWhenExitingFullScreen:")
        guard av.responds(to: selector) else { return }
        typealias SetFlag = @convention(c) (AnyObject, Selector, Bool) -> Void
        let call = unsafeBitCast(av.method(for: selector), to: SetFlag.self)
        call(av, selector, false)
    }

    func playerViewController(
        _ playerViewController: AVPlayerViewController,
        willBeginFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator
    ) {
        PlayerDebugHooks.lifecycle("avkit delegate: willBeginFullScreenPresentation")
        owner(for: playerViewController)?.noteFullscreenBegan()
        disablePauseOnFullscreenExit(playerViewController)
        startTrackingPlayback(playerViewController)
    }

    func playerViewController(
        _ playerViewController: AVPlayerViewController,
        willEndFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator
    ) {
        PlayerDebugHooks.lifecycle("avkit delegate: willEndFullScreenPresentation")
        startResumeLoopIfNeeded(playerViewController)
        // 等退出动画真正跑完再解除标记：过渡途中页面收到的 onAppear/onDisappear
        // 都不会被误当成「用户离开了播放页」
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            PlayerDebugHooks.lifecycle("avkit delegate: willEnd completion")
            self?.owner(for: playerViewController)?.noteFullscreenEnded()
            self?.stopTrackingPlayback()
        }
    }

    /// 退出全屏前告诉 AVKit「内嵌那套 UI 还在原位」，它才会走**一路连续缩回原位**的
    /// 原生动画；报 false 就只剩下滑渐隐。播放器全程没被拆，所以恒为 true。
    func playerViewController(
        _ playerViewController: AVPlayerViewController,
        restoreUserInterfaceForFullScreenExitWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        // AVKit 以这一刻量到的内嵌视图几何作为退出动画的目标帧。全屏期间整棵内嵌
        // 视图树脱离窗口，同步交差时它常常还没挂回来，目标量错就变成
        // 「先缩到屏幕中间、再跳回原位」的两段式动画。推迟一拍让恢复挂接与布局先行。
        DispatchQueue.main.async {
            completionHandler(true)
        }
    }

    // MARK: 退出全屏的播放纠偏

    private func startTrackingPlayback(_ av: AVPlayerViewController) {
        guard let player = av.player else { return }
        playbackObservation?.invalidate()
        pausedSince = player.timeControlStatus == .paused ? Date() : nil
        playbackObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            Task { @MainActor in
                guard let self else { return }
                self.pausedSince = player.timeControlStatus == .paused ? (self.pausedSince ?? Date()) : nil
            }
        }
    }

    private func stopTrackingPlayback() {
        playbackObservation?.invalidate()
        playbackObservation = nil
        pausedSince = nil
    }

    /// 退出全屏前在播吗：现在还想播（播放中/缓冲中），或者刚刚才被按了暂停
    /// ——后者兜住「系统在 willEnd 之前就已经把播放器暂停了」的顺序。
    /// 用户在全屏里主动按的暂停距他点退出通常远超这个窗口，不会被误恢复。
    private func wasPlayingBeforeExit(_ player: AVPlayer) -> Bool {
        if player.timeControlStatus != .paused { return true }
        guard let pausedSince else { return false }
        return Date().timeIntervalSince(pausedSince) < Self.recentlyPlayingInterval
    }

    private func startResumeLoopIfNeeded(_ av: AVPlayerViewController) {
        resumeTimer?.invalidate()
        resumeTimer = nil
        guard let player = av.player, wasPlayingBeforeExit(player) else { return }
        let deadline = Date().addingTimeInterval(Self.exitResumeWindow)
        let timer = Timer(timeInterval: Self.exitResumeStep, repeats: true) { [weak self] timer in
            guard Date() < deadline else {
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

    // MARK: 画中画

    func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        ownerForPip(pictureInPictureController)?.notePictureInPicture(active: true)
    }

    func pictureInPictureControllerWillStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        ownerForPip(pictureInPictureController)?.notePictureInPicture(active: false)
    }

    func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        ownerForPip(pictureInPictureController)?.notePictureInPicture(active: false)
    }

    /// 还原内嵌 UI：AVKit 问「要不要把画面恢复回内嵌位置」。恒答 true——
    /// 内嵌视图一直在窗口里，不需要额外恢复。
    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        completionHandler(true)
    }

    /// 画中画的属主查找：delegate 回调只给 PiP 控制器本身，用它绑定的层找回
    private func ownerForPip(_ controller: AVPictureInPictureController) -> IOSPlayerViewController? {
        // playerLayer 在头文件里是非 Optional 的只读属性，直接按身份查属主
        if let owner = pipOwners[ObjectIdentifier(controller.playerLayer)] {
            return owner
        }
        return pipOwners.values.first
    }
}
#endif
