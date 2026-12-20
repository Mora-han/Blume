// 本文件是 macOS 专属播放器实现（AVPlayerView + 自绘控制栏 + 分离窗口）。
// iOS 用自建播放器（AVPlayerLayer + 自绘控制栏），见 IOSPlayerSurface.swift。
#if os(macOS)
import AVFoundation
import AVKit
import SwiftUI

/// 播放画面：系统 `AVPlayerView` 只负责画面与全屏（含全屏动画），
/// 播放控件改为自绘的液态玻璃控制栏（`PlayerControlBar`）。
///
/// 三样东西都挂在 `contentOverlayView` 上，因此会跟着播放器一起被系统搬进
/// 全屏窗口：弹幕层（画面之上）、自绘控制栏（弹幕之上）。AVKit 自带控件条
/// 整体关闭（`controlsStyle = .none`），既是为了换成简洁样式，也顺带绕开
/// "未就绪播放项带时间轴会触发 AVKit 内部 precondition 崩溃"那个坑。
/// 全屏仍走 AVKit：控件栏上的全屏按钮与画面双击都调 `enterFullScreen:`，
/// 与系统全屏动画、弹幕跟随完全一致。
struct PlayerSurfaceView: NSViewRepresentable {
    let player: AVPlayer
    /// 弹幕引擎；直播没有叠加弹幕时传 nil
    let engine: DanmakuEngine?
    let danmakuEnabled: Bool
    /// 弹幕外观/行为设置（不透明度、字号、显示区域、显示类型…）
    let danmakuSettings: DanmakuSettings
    /// 自绘控制栏的输入（直播/点播由 `controls.isLive` 区分）
    let controls: PlayerBarConfig

    func makeNSView(context: Context) -> DanmakuPlayerView {
        let view = DanmakuPlayerView()
        view.setPlayer(player)
        view.videoGravity = .resizeAspect
        // 禁用 AVPlayerView 私有 PiP（controlsStyle = .none + SwiftUI 下退出动画会先缩到屏幕中间再瞬移），
        // 统一改用公开的 AVPictureInPictureController(playerLayer:)，与 iOS 同源、进出位置严格对齐真实画面。
        view.allowsPictureInPicturePlayback = false
        // AVKit 控件条整体关闭：播放/进度/音量/倍速/画质都由自绘控制栏负责
        view.controlsStyle = .none
        // “正在播放”统一由 SystemMediaCenter 上报，避免与 AVKit 互相覆盖
        view.updatesNowPlayingInfoCenter = false
        if let engine {
            view.installDanmaku(engine: engine, enabled: danmakuEnabled)
        }
        view.applyDanmakuSettings(danmakuSettings)
        view.installControls(controls)
        return view
    }

    func updateNSView(_ view: DanmakuPlayerView, context: Context) {
        view.setPlayer(player)
        view.setDanmakuEnabled(danmakuEnabled)
        view.applyDanmakuSettings(danmakuSettings)
        view.updateControls(controls)
        view.attachOverlaysIfNeeded()
    }

    static func dismantleNSView(_ view: DanmakuPlayerView, coordinator: ()) {
        PlaybackMenuState.shared.detachPlayerView(view)
    }
}

/// `AVPlayerView` 子类：在画面之上挂弹幕层与自绘控制栏，并保留页面原有的键盘操作。
///
/// 两个要点：
/// 1. 控件条由自绘控制栏取代（`controlsStyle = .none`），全屏仍走 AVKit 的
///    `enterFullScreen:` / `exitFullScreen:`（探测私有 selector 再调用），因此
///    全屏动画与弹幕跟随和原来完全一致。
/// 2. AVKit 的内部子视图会截走 hit-test 与第一响应者，直接重写 `keyDown` 在真实
///    点击画面后收不到按键，因此快捷键改用窗口级本地事件监听实现。
final class DanmakuPlayerView: AVPlayerView {
    /// 页面快捷键（空格 / ←→）回调：与控制栏共用同一套动作入口
    var onSpace: (@MainActor () -> Void)?
    var onSkip: (@MainActor (Double) -> Void)?

    /// 公开原生 PiP 的承载视图（含 `AVPlayerLayer` 与 PiP 期间占位提示），
    /// 挂在 `contentOverlayView` 最底层，全屏与非全屏均严格对齐画面真实屏幕坐标。
    private var pipHostView: PipVideoHostView?
    private var pipController: AVPictureInPictureController?
    private var pipPossibleObservation: NSKeyValueObservation?
    private var pipActiveObservation: NSKeyValueObservation?
    private var danmakuView: DanmakuOverlayView?
    private var danmakuEngine: DanmakuEngine?
    private var danmakuEnabled = false
    private var danmakuSettings: DanmakuSettings?
    private var attachScheduled = false

    /// 自绘控制栏的状态中枢（含承载层），与弹幕层同挂在 contentOverlayView 上
    let controlsModel = PlayerBarModel()
    private var controlsHost: PlayerControlsHostView?
    /// 空降提示卡片的承载层（同样挂在 contentOverlayView 上，全屏才会跟着走）
    private var sponsorNoticeHost: SponsorNoticeHostView?

    /// SwiftUIX 的事件监听：start/stop 生命周自带，不用自己 add/remove 本地监视器
    private var keyMonitor: NSEventMonitor?
    /// AVKit 原生全屏期间，播放器在 AVKit 自己的全屏窗口里
    private var isNativeFullscreen = false
    /// 正在执行原生进出全屏过渡动画：拦截重复触发，保证动画全程零打断
    private var isTransitioningFullscreen = false
    private var holdTask: Task<Void, Never>?
    private var rightKeyHeld = false
    private var holdTriggered = false
    private var rateBeforeHold: Float = 1
    private var wasPlayingBeforeHold = false

    deinit {
        holdTask?.cancel()
        keyMonitor?.stop()
    }

    // MARK: - 播放器

    /// 设置/更新播放器，并把播放器交给控制栏状态中枢（时间/状态按节拍自取）。
    func setPlayer(_ player: AVPlayer?) {
        if self.player !== player {
            self.player = player
            danmakuView?.player = player
            pipHostView?.playerLayer.player = player
        }
        controlsModel.bind(player: player)
    }

    // MARK: - 弹幕与控制栏

    /// 把弹幕层挂到 AVKit 的内容覆盖层（画面之上、自绘控制栏之下）。
    func installDanmaku(engine: DanmakuEngine, enabled: Bool) {
        danmakuEngine = engine
        danmakuEnabled = enabled
        attachOverlaysIfNeeded()
        DispatchQueue.main.async { [weak self] in self?.attachOverlaysIfNeeded() }
    }

    func setDanmakuEnabled(_ enabled: Bool) {
        danmakuEnabled = enabled
        danmakuView?.enabled = enabled
    }

    /// 把播放页里的弹幕设置推给渲染层（不透明度/字号/显示区域/显示类型等）
    func applyDanmakuSettings(_ settings: DanmakuSettings) {
        danmakuSettings = settings
        danmakuView?.apply(settings: settings)
    }

    /// 装载自绘控制栏：全屏/画中画这类要直接操作播放器的动作在这里接线
    func installControls(_ config: PlayerBarConfig) {
        updateControls(config)
        controlsModel.onToggleFullscreen = { [weak self] in self?.performToggleFullscreen() }
        controlsModel.onTogglePictureInPicture = { [weak self] in self?.performTogglePictureInPicture() }
        controlsModel.supportsPictureInPicture = Self.supportsPictureInPicture()
        attachOverlaysIfNeeded()
        DispatchQueue.main.async { [weak self] in self?.attachOverlaysIfNeeded() }
    }

    /// SwiftUI 每轮更新推入的控制栏配置（状态与动作）；页面快捷键与控制栏共用同一入口
    func updateControls(_ config: PlayerBarConfig) {
        controlsModel.apply(config)
        controlsModel.onSponsorUndo = config.onSponsorUndo
        controlsModel.onSponsorDismiss = config.onSponsorDismiss
        onSpace = { [weak self] in self?.controlsModel.togglePlay() }
        onSkip = { [weak self] in self?.controlsModel.skip(by: $0) }
        sponsorNoticeHost?.sync()
    }

    /// 把弹幕层与自绘控制栏挂到 `contentOverlayView`（幂等；未就绪时由 layout 再试）。
    /// 控制栏后挂，落在弹幕层之上，但两者都在画面之上、互不拦截鼠标。
    func attachOverlaysIfNeeded() {
        guard let overlay = contentOverlayView else { return }
        // 最底层先挂公开 AVPlayerLayer，作为 AVPictureInPictureController 的真实几何来源
        if pipHostView == nil {
            let host = PipVideoHostView()
            host.playerLayer.player = player
            host.playerLayer.videoGravity = videoGravity
            host.translatesAutoresizingMaskIntoConstraints = false
            overlay.addSubview(host)
            NSLayoutConstraint.activate([
                host.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
                host.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
                host.topAnchor.constraint(equalTo: overlay.topAnchor),
                host.bottomAnchor.constraint(equalTo: overlay.bottomAnchor),
            ])
            pipHostView = host
            setupPictureInPictureIfNeeded(for: host.playerLayer)
        }
        if danmakuView == nil, let engine = danmakuEngine {
            let view = DanmakuOverlayView(engine: engine, player: player)
            view.enabled = danmakuEnabled
            if let danmakuSettings { view.apply(settings: danmakuSettings) }
            // 拖进度条期间把预览时间喂给弹幕层：拖动中 player.currentTime 不动，
            // 弹幕必须按预览时间逐拍回填才会「跟手」（拉快动快、回拉倒退）
            view.scrubTime = { [weak self] in
                guard let self, self.controlsModel.isScrubbing else { return nil }
                return self.controlsModel.scrubPreview
            }
            view.translatesAutoresizingMaskIntoConstraints = false
            overlay.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
                view.topAnchor.constraint(equalTo: overlay.topAnchor),
                view.bottomAnchor.constraint(equalTo: overlay.bottomAnchor),
            ])
            danmakuView = view
        }
        if controlsHost == nil {
            let host = PlayerControlsHostView(model: controlsModel)
            host.translatesAutoresizingMaskIntoConstraints = false
            overlay.addSubview(host)
            NSLayoutConstraint.activate([
                host.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
                host.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
                host.topAnchor.constraint(equalTo: overlay.topAnchor),
                host.bottomAnchor.constraint(equalTo: overlay.bottomAnchor),
            ])
            controlsHost = host
        }
        // 空降卡片后挂，落在控制栏之上；除卡片本身外不拦截点击
        if sponsorNoticeHost == nil {
            let host = SponsorNoticeHostView(model: controlsModel)
            host.translatesAutoresizingMaskIntoConstraints = false
            overlay.addSubview(host)
            NSLayoutConstraint.activate([
                host.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
                host.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
                host.topAnchor.constraint(equalTo: overlay.topAnchor),
                host.bottomAnchor.constraint(equalTo: overlay.bottomAnchor),
            ])
            sponsorNoticeHost = host
            host.sync()
        }
    }

    override func layout() {
        super.layout()
        ensureKeyMonitor()
        // 布局过程中不能改视图树（会触发 layoutSubtreeIfNeeded 递归告警），延后一拍再挂
        guard (pipHostView == nil) || (danmakuView == nil && danmakuEngine != nil) || controlsHost == nil || sponsorNoticeHost == nil,
              !attachScheduled else { return }
        attachScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.attachScheduled = false
            self.attachOverlaysIfNeeded()
        }
    }

    // MARK: - 键盘

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if delegate == nil { delegate = self }
        if window != nil {
            PlaybackMenuState.shared.attachPlayerView(self)
            PlaybackMenuState.shared.setSupportsPiP(controlsModel.supportsPictureInPicture)
            PlaybackMenuState.shared.setMuted(controlsModel.isMuted)
            ensureKeyMonitor()
        } else {
            PlaybackMenuState.shared.detachPlayerView(self)
            keyMonitor?.stop()
            keyMonitor = nil
            cancelHold()
        }
    }

    /// 幂等确保本地键盘监视器在窗口内始终存活（覆盖进出全屏/视图重挂等边界场景）。
    func ensureKeyMonitor() {
        guard window != nil, keyMonitor == nil else { return }
        keyMonitor = NSEventMonitor(context: .local, matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self, self.handleKey(event) else { return event }
            return nil
        }
        keyMonitor?.start()
    }

    /// 仅当焦点确实落在「可编辑输入控件」里时才让出快捷键；
    /// SwiftUI `.textSelection(.enabled)` 生成的只读 `NSTextView` 不应吞掉播放快捷键。
    private static func isEditingText(in window: NSWindow) -> Bool {
        guard let responder = window.firstResponder as? NSView else { return false }
        if let textView = responder as? NSTextView {
            return textView.isEditable
        }
        if let field = responder as? NSTextField {
            return field.isEditable && (field is NSSearchField || field.currentEditor() != nil)
        }
        return false
    }

    /// 返回 true 表示事件已被播放器消费。
    private func handleKey(_ event: NSEvent) -> Bool {
        guard let window, let eventWindow = event.window else { return false }
        guard !isHiddenOrHasHiddenAncestor else { return false }
        // 允许在主窗口 key 状态或 AVKit 原生全屏窗口下响应
        guard eventWindow === window || liveIsFullscreen else { return false }
        guard eventWindow.isKeyWindow || liveIsFullscreen else { return false }
        // 正在输入框里打字（搜索框 / 评论框等）：不抢按键
        if Self.isEditingText(in: eventWindow) {
            return false
        }
        // 带命令/控制/option 的组合键留给系统与菜单
        let flags = event.modifierFlags
        if flags.contains(.command) || flags.contains(.control) || flags.contains(.option) {
            return false
        }
        switch event.type {
        case .keyDown:
            switch event.keyCode {
            case 49, 40:  // 空格 / K：播放或暂停
                guard !event.isARepeat else { return true }
                controlsModel.togglePlay(showFeedback: true)
                return true
            case 46:  // M：静音
                guard !event.isARepeat else { return true }
                controlsModel.toggleMute()
                return true
            case 126:  // ↑：音量 +5%
                controlsModel.adjustVolume(by: 0.05)
                return true
            case 125:  // ↓：音量 -5%
                controlsModel.adjustVolume(by: -0.05)
                return true
            case 38:  // J：快退 15s
                guard !event.isARepeat, !controlsModel.isLive else { return true }
                controlsModel.skip(by: -15)
                return true
            case 37:  // L：快进 15s
                guard !event.isARepeat, !controlsModel.isLive else { return true }
                controlsModel.skip(by: 15)
                return true
            case 6:  // Z：重置 1.0× 倍速
                guard !event.isARepeat, !controlsModel.isLive else { return true }
                controlsModel.setSpeed(1.0, showFeedback: true)
                return true
            case 7:  // X：减速一档
                guard !event.isARepeat, !controlsModel.isLive else { return true }
                controlsModel.stepSpeed(delta: -1)
                return true
            case 8:  // C：加速一档
                guard !event.isARepeat, !controlsModel.isLive else { return true }
                controlsModel.stepSpeed(delta: 1)
                return true
            case 53:  // Esc：全屏时退出全屏
                guard liveIsFullscreen else { return false }
                performToggleFullscreen()
                return true
            case 123:  // ←
                guard !event.isARepeat, !controlsModel.isLive else { return true }
                controlsModel.skip(by: -15)
                return true
            case 124:  // →
                // 按住期间的自动重复不重置长按计时
                guard !event.isARepeat, !controlsModel.isLive else { return true }
                rightKeyHeld = true
                holdTriggered = false
                holdTask?.cancel()
                holdTask = Task { @MainActor [weak self] in
                    await Task.biliSleep(seconds: 0.4)
                    guard let self, self.rightKeyHeld, !self.holdTriggered else { return }
                    self.holdTriggered = true
                    self.beginFastForward()
                }
                return true
            default:
                return false
            }
        case .keyUp:
            guard event.keyCode == 124, rightKeyHeld else { return false }
            holdTask?.cancel()
            holdTask = nil
            if holdTriggered {
                endFastForward()
            } else {
                controlsModel.skip(by: 15)
            }
            rightKeyHeld = false
            holdTriggered = false
            return true
        default:
            return false
        }
    }

    /// 长按右方向键：进入 2 倍速（优先走 PlayerController 以开启 DASH 预取与缓冲扩容）
    private func beginFastForward() {
        if !controlsModel.isLive, PlayerController.shared.player === player {
            PlayerController.shared.beginHoldFastForward()
            return
        }
        guard let player else { return }
        rateBeforeHold = player.rate
        wasPlayingBeforeHold = player.timeControlStatus == .playing
        if wasPlayingBeforeHold {
            player.rate = 2
        } else {
            player.playImmediately(atRate: 2)
        }
    }

    private func endFastForward() {
        if !controlsModel.isLive, PlayerController.shared.player === player {
            PlayerController.shared.endHoldFastForward()
            return
        }
        guard let player else { return }
        if wasPlayingBeforeHold {
            player.rate = rateBeforeHold > 0 ? rateBeforeHold : 1
        } else {
            player.pause()
        }
    }

    /// 实时查询 AVPlayerView 与宿主窗口的真实全屏状态，避免 delegate 漏回调导致退出无反应。
    private var liveIsFullscreen: Bool {
        let sel = NSSelectorFromString("isFullScreen")
        if responds(to: sel), let method = class_getMethodImplementation(type(of: self), sel) {
            typealias Getter = @convention(c) (AnyObject, Selector) -> Bool
            let getter = unsafeBitCast(method, to: Getter.self)
            if getter(self, sel) { return true }
        }
        return isNativeFullscreen || (window?.styleMask.contains(.fullScreen) == true)
    }

    /// 交给 AVKit 自己的原生全屏入口：单次触发、绝不在过渡中补发冲突的 toggleFullScreen:，
    /// 保证进出全屏动画与系统完全一致、丝滑零卡顿。
    func toggleNativeFullscreen() -> Bool {
        guard !isTransitioningFullscreen else { return true }
        let currentlyFull = liveIsFullscreen
        let name = currentlyFull ? "exitFullScreen:" : "enterFullScreen:"
        let selector = NSSelectorFromString(name)
        guard responds(to: selector) else { return false }
        isTransitioningFullscreen = true
        _ = perform(selector, with: self)
        // 安全兜底：极端情况下若 delegate 未回调，1.2s 后自动复位过渡锁
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.isTransitioningFullscreen = false
        }
        return true
    }

    /// 控制栏的全屏按钮：优先 AVKit 原生全屏，不可用时才回退窗口全屏。
    /// 不在此处提前改 controlsModel.isFullscreen，交给 delegate 与系统动画同步更新。
    func performToggleFullscreen() {
        guard toggleNativeFullscreen() else {
            window?.toggleFullScreen(nil)
            return
        }
    }

    private func setupPictureInPictureIfNeeded(for playerLayer: AVPlayerLayer) {
        guard pipController == nil,
              AVPictureInPictureController.isPictureInPictureSupported(),
              let controller = AVPictureInPictureController(playerLayer: playerLayer) else {
            return
        }
        controller.delegate = self
        pipController = controller
        pipPossibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] ctrl, _ in
            let possible = ctrl.isPictureInPicturePossible
            Task { @MainActor [weak self] in
                guard let self else { return }
                let supported = Self.supportsPictureInPicture() || possible
                self.controlsModel.supportsPictureInPicture = supported
                if self.window != nil {
                    PlaybackMenuState.shared.setSupportsPiP(supported)
                }
            }
        }
        pipActiveObservation = controller.observe(\.isPictureInPictureActive, options: [.initial, .new]) { [weak self] ctrl, _ in
            let active = ctrl.isPictureInPictureActive
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !active {
                    self.pipHostView?.setPlaceholderVisible(false, animated: true)
                    self.danmakuView?.isHidden = false
                }
            }
        }
    }

    /// 控制栏与工具栏的画中画入口：直接驱动公开的 `AVPictureInPictureController(playerLayer:)`，
    /// 进入与退出动画均严格对齐 `pipHostView.playerLayer` 的实时屏幕位置。
    func performTogglePictureInPicture() {
        attachOverlaysIfNeeded()
        pipHostView?.syncLayerFrame()
        guard let pipController else { return }
        if pipController.isPictureInPictureActive {
            pipController.stopPictureInPicture()
        } else if pipController.isPictureInPicturePossible {
            pipController.startPictureInPicture()
        }
    }

    static func supportsPictureInPicture() -> Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    private func cancelHold() {
        guard rightKeyHeld else { return }
        holdTask?.cancel()
        holdTask = nil
        if holdTriggered {
            endFastForward()
        }
        rightKeyHeld = false
        holdTriggered = false
    }
}

extension DanmakuPlayerView: AVPlayerViewDelegate {
    /// 全屏动画开始：弹幕层冻结推进、整层缩放跟随，并开始预热目标尺寸的文字位图。
    /// 这条路径由 AVKit 精确开合，比轮询尺寸判断可靠得多。
    func playerViewWillEnterFullScreen(_ playerView: AVPlayerView) {
        isTransitioningFullscreen = true
        isNativeFullscreen = true
        PlaybackMenuState.shared.setFullscreen(true)
        controlsModel.setFullscreen(true)
        danmakuView?.beginSizeTransition(target: window?.screen?.frame.size
            ?? NSScreen.main?.frame.size)
    }

    func playerViewDidEnterFullScreen(_ playerView: AVPlayerView) {
        isTransitioningFullscreen = false
        danmakuView?.endSizeTransition()
    }

    func playerViewWillExitFullScreen(_ playerView: AVPlayerView) {
        isTransitioningFullscreen = true
        danmakuView?.beginSizeTransition(target: nil)
    }

    func playerViewDidExitFullScreen(_ playerView: AVPlayerView) {
        isTransitioningFullscreen = false
        isNativeFullscreen = false
        PlaybackMenuState.shared.setFullscreen(false)
        controlsModel.setFullscreen(false)
        danmakuView?.endSizeTransition()
    }
}

extension DanmakuPlayerView: AVPictureInPictureControllerDelegate {
    /// 退出画中画返回应用时，同步把宿主窗口前置激活并强制完成 `pipLayer` 布局，
    /// 再回调 `completionHandler(true)`，确保系统画中画直接平滑飞回真实视频位置。
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        let restore = { [weak self] in
            guard let self, let window = self.window else {
                completionHandler(false)
                return
            }
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            window.contentView?.layoutSubtreeIfNeeded()
            self.pipHostView?.layoutSubtreeIfNeeded()
            self.pipHostView?.syncLayerFrame()
            completionHandler(true)
        }
        if Thread.isMainThread {
            restore()
        } else {
            DispatchQueue.main.async(execute: restore)
        }
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        controlsModel.setPanelOpen(false)
        pipHostView?.syncLayerFrame()
        danmakuView?.isHidden = true
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        pipHostView?.setPlaceholderVisible(true, animated: true)
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        pipHostView?.setPlaceholderVisible(false, animated: false)
        danmakuView?.isHidden = false
    }

    func pictureInPictureControllerWillStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        pipHostView?.syncLayerFrame()
        pipHostView?.setPlaceholderVisible(false, animated: true)
        danmakuView?.beginSizeTransition(target: bounds.size)
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        pipHostView?.setPlaceholderVisible(false, animated: false)
        danmakuView?.isHidden = false
        danmakuView?.endSizeTransition()
        controlsModel.pokeActivity()
    }
}

/// 挂在 `AVPlayerView.contentOverlayView` 最底层的公开 `AVPlayerLayer` 宿主视图：
/// - 为 `AVPictureInPictureController(playerLayer:)` 提供实时精确的屏幕坐标，彻底解决进入/退出画中画动画跑偏到屏幕中间再瞬移的问题；
/// - `hitTest` 恒返 `nil`，所有点击/拖拽/双击全屏均原样透传；
/// - 画中画播放期间渐显占位层遮挡底层画面，退出前渐隐让位给飞回的视频。
private final class PipVideoHostView: NSView {
    let playerLayer = AVPlayerLayer()
    private let placeholderView = NSView()
    private var placeholderTargetVisible = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        playerLayer.backgroundColor = NSColor.clear.cgColor
        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(playerLayer)

        placeholderView.wantsLayer = true
        placeholderView.layer?.backgroundColor = NSColor.black.cgColor
        placeholderView.alphaValue = 0
        placeholderView.isHidden = true
        placeholderView.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "pip.fill", accessibilityDescription: nil)
        icon.contentTintColor = .secondaryLabelColor
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 28, weight: .regular)

        let label = NSTextField(labelWithString: "正在画中画中播放")
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .secondaryLabelColor

        stack.addArrangedSubview(icon)
        stack.addArrangedSubview(label)
        placeholderView.addSubview(stack)
        addSubview(placeholderView)

        NSLayoutConstraint.activate([
            placeholderView.leadingAnchor.constraint(equalTo: leadingAnchor),
            placeholderView.trailingAnchor.constraint(equalTo: trailingAnchor),
            placeholderView.topAnchor.constraint(equalTo: topAnchor),
            placeholderView.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.centerXAnchor.constraint(equalTo: placeholderView.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: placeholderView.centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        syncLayerFrame()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    func syncLayerFrame() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }

    func setPlaceholderVisible(_ visible: Bool, animated: Bool) {
        placeholderTargetVisible = visible
        if visible {
            placeholderView.isHidden = false
        }
        guard animated else {
            placeholderView.alphaValue = visible ? 1 : 0
            placeholderView.isHidden = !visible
            return
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = visible ? 0.18 : 0.12
            placeholderView.animator().alphaValue = visible ? 1 : 0
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.placeholderTargetVisible else { return }
                self.placeholderView.isHidden = true
            }
        }
    }
}
#endif
