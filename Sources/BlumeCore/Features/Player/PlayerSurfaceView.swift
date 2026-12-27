// 本文件是 macOS 专属播放器实现（纯公开 AVPlayerLayer + AVPictureInPictureController + 平滑全屏覆盖窗口）。
// iOS 用自建播放器（AVPlayerLayer + 自绘控制栏），见 IOSPlayerSurface.swift。
#if os(macOS)
import AVFoundation
import AVKit
import SwiftUI

/// 播放画面：彻底移除 `AVPlayerView` 与所有私有 selector，直接使用公开的
/// `AVPlayerLayer`（通过 `makeBackingLayer()` 作为叶子视图原生承载层）+
/// `AVPictureInPictureController(playerLayer:)` + 自建平滑全屏窗口。
///
/// 优势：
/// - 画中画进入与退出均严格由 `AVPlayerLayer` 的真实屏幕几何驱动，彻底消除
///   `AVPlayerView` 下「退出画中画先缩放到屏幕中间再瞬移回原位」的系统 bug；
/// - 弹幕层、自绘控制栏、空降提示与视频图层同处 `stageView`，全屏时整体无缝迁入
///   全屏窗口并平滑缩放过渡，零 Space 切换卡顿、零重复渲染。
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
        if let engine {
            view.installDanmaku(engine: engine, enabled: danmakuEnabled)
        }
        view.applyDanmakuSettings(danmakuSettings)
        view.installControls(controls)
        view.setPlayer(player)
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
        view.teardown()
        PlaybackMenuState.shared.detachPlayerView(view)
    }
}

/// 纯原生 `AVPlayerLayer` 播放器视图：内嵌可整体迁移到全屏窗口的 `stageView`。
final class DanmakuPlayerView: NSView {
    /// 页面快捷键（空格 / ←→）回调：与控制栏共用同一套动作入口
    var onSpace: (@MainActor () -> Void)?
    var onSkip: (@MainActor (Double) -> Void)?

    /// 承载视频、画中画占位、弹幕与控制栏的舞台视图（非全屏时贴合 `self`，全屏时迁入全屏窗口）
    private let stageView = NSView()
    /// 叶子视频视图：`layer` 直接就是 `AVPlayerLayer`（零子视图、零翻转几何），保证 PiP 进出坐标绝对精确
    private let videoLayerView = MacVideoLayerView()
    /// 画中画播放期间遮挡底层画面的简洁占位提示
    private let pipPlaceholderView = MacPiPPlaceholderView()
    /// 覆盖层容器（与 `videoLayerView` 兄弟并列，避免向 `AVPlayerLayer` 塞入子层干扰渲染）
    private let overlayContainer = NSView()

    private var pipController: AVPictureInPictureController?
    private var pipPossibleObservation: NSKeyValueObservation?
    private var pipActiveObservation: NSKeyValueObservation?

    private var danmakuView: DanmakuOverlayView?
    private var danmakuEngine: DanmakuEngine?
    private var danmakuEnabled = false
    private var danmakuSettings: DanmakuSettings?

    /// 自绘控制栏的状态中枢（含承载层）
    let controlsModel = PlayerBarModel()
    private var controlsHost: PlayerControlsHostView?
    /// 空降提示卡片的承载层
    private var sponsorNoticeHost: SponsorNoticeHostView?

    /// 当前绑定的播放器
    private(set) var player: AVPlayer?

    /// 平滑全屏窗口与过渡状态
    private var fullscreenWindow: MacFullscreenWindow?
    private var isFullscreen = false
    private var isTransitioningFullscreen = false
    private var savedPresentationOptions: NSApplication.PresentationOptions?

    /// 本地键盘事件监听
    private var keyMonitor: NSEventMonitor?
    private var holdTask: Task<Void, Never>?
    private var rightKeyHeld = false
    private var holdTriggered = false
    private var rateBeforeHold: Float = 1
    private var wasPlayingBeforeHold = false

    private var focusObservers: [NSObjectProtocol] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        setupHierarchy()
        setupPictureInPictureIfNeeded()
        let center = NotificationCenter.default
        focusObservers.append(
            center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.cancelHold() }
            }
        )
        focusObservers.append(
            center.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] note in
                Task { @MainActor [weak self] in
                    guard let self, let win = note.object as? NSWindow,
                          win === self.window || win === self.fullscreenWindow else { return }
                    self.cancelHold()
                }
            }
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        holdTask?.cancel()
        keyMonitor?.stop()
        for obs in focusObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        if let savedPresentationOptions {
            Task { @MainActor in
                NSApp.presentationOptions = savedPresentationOptions
            }
        }
    }

    private func setupHierarchy() {
        stageView.wantsLayer = true
        stageView.layer?.backgroundColor = NSColor.black.cgColor
        stageView.translatesAutoresizingMaskIntoConstraints = false

        videoLayerView.translatesAutoresizingMaskIntoConstraints = false
        pipPlaceholderView.translatesAutoresizingMaskIntoConstraints = false
        overlayContainer.translatesAutoresizingMaskIntoConstraints = false
        overlayContainer.wantsLayer = true
        overlayContainer.layer?.backgroundColor = NSColor.clear.cgColor

        stageView.addSubview(videoLayerView)
        stageView.addSubview(pipPlaceholderView)
        stageView.addSubview(overlayContainer)

        Self.pinToEdges(videoLayerView, in: stageView)
        Self.pinToEdges(pipPlaceholderView, in: stageView)
        Self.pinToEdges(overlayContainer, in: stageView)

        addSubview(stageView)
        Self.pinToEdges(stageView, in: self)
    }

    private static func pinToEdges(_ view: NSView, in container: NSView) {
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }

    // MARK: - 播放器与画中画

    func setPlayer(_ player: AVPlayer?) {
        if self.player !== player {
            self.player = player
            videoLayerView.playerLayer.player = player
            danmakuView?.player = player
        }
        controlsModel.bind(player: player)
    }

    private func setupPictureInPictureIfNeeded() {
        guard pipController == nil,
              AVPictureInPictureController.isPictureInPictureSupported(),
              let controller = AVPictureInPictureController(playerLayer: videoLayerView.playerLayer) else {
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
                    self.pipPlaceholderView.setVisible(false, animated: true)
                    self.danmakuView?.isHidden = false
                }
            }
        }
    }

    func performTogglePictureInPicture() {
        setupPictureInPictureIfNeeded()
        stageView.layoutSubtreeIfNeeded()
        videoLayerView.layoutSubtreeIfNeeded()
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

    // MARK: - 弹幕与控制栏

    func installDanmaku(engine: DanmakuEngine, enabled: Bool) {
        danmakuEngine = engine
        danmakuEnabled = enabled
        attachOverlaysIfNeeded()
    }

    func setDanmakuEnabled(_ enabled: Bool) {
        danmakuEnabled = enabled
        danmakuView?.enabled = enabled
    }

    func applyDanmakuSettings(_ settings: DanmakuSettings) {
        danmakuSettings = settings
        danmakuView?.apply(settings: settings)
    }

    func installControls(_ config: PlayerBarConfig) {
        updateControls(config)
        controlsModel.onToggleFullscreen = { [weak self] in self?.performToggleFullscreen() }
        controlsModel.onTogglePictureInPicture = { [weak self] in self?.performTogglePictureInPicture() }
        controlsModel.supportsPictureInPicture = Self.supportsPictureInPicture()
        attachOverlaysIfNeeded()
    }

    func updateControls(_ config: PlayerBarConfig) {
        controlsModel.apply(config)
        controlsModel.onSponsorUndo = config.onSponsorUndo
        controlsModel.onSponsorDismiss = config.onSponsorDismiss
        onSpace = { [weak self] in self?.controlsModel.togglePlay() }
        onSkip = { [weak self] in self?.controlsModel.skip(by: $0) }
        sponsorNoticeHost?.sync()
    }

    func attachOverlaysIfNeeded() {
        if danmakuView == nil, let engine = danmakuEngine {
            let view = DanmakuOverlayView(engine: engine, player: player)
            view.enabled = danmakuEnabled
            if let danmakuSettings { view.apply(settings: danmakuSettings) }
            view.scrubTime = { [weak self] in
                guard let self, self.controlsModel.isScrubbing else { return nil }
                return self.controlsModel.scrubPreview
            }
            view.translatesAutoresizingMaskIntoConstraints = false
            overlayContainer.addSubview(view)
            Self.pinToEdges(view, in: overlayContainer)
            danmakuView = view
        }
        if controlsHost == nil {
            let host = PlayerControlsHostView(model: controlsModel)
            host.translatesAutoresizingMaskIntoConstraints = false
            overlayContainer.addSubview(host)
            Self.pinToEdges(host, in: overlayContainer)
            controlsHost = host
        }
        if sponsorNoticeHost == nil {
            let host = SponsorNoticeHostView(model: controlsModel)
            host.translatesAutoresizingMaskIntoConstraints = false
            overlayContainer.addSubview(host)
            Self.pinToEdges(host, in: overlayContainer)
            sponsorNoticeHost = host
            host.sync()
        }
    }

    override func layout() {
        super.layout()
        ensureKeyMonitor()
    }

    // MARK: - 生命周期与键盘

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            PlaybackMenuState.shared.attachPlayerView(self)
            PlaybackMenuState.shared.setSupportsPiP(controlsModel.supportsPictureInPicture)
            PlaybackMenuState.shared.setMuted(controlsModel.isMuted)
            ensureKeyMonitor()
        } else if !isFullscreen {
            PlaybackMenuState.shared.detachPlayerView(self)
            keyMonitor?.stop()
            keyMonitor = nil
            cancelHold()
        }
    }

    func teardown() {
        cancelHold()
        keyMonitor?.stop()
        keyMonitor = nil
        if let pipController, pipController.isPictureInPictureActive {
            pipController.stopPictureInPicture()
        }
        if isFullscreen, let fsWin = fullscreenWindow {
            restoreStageInline()
            restorePresentationOptions()
            fsWin.orderOut(nil)
            fsWin.close()
            fullscreenWindow = nil
            isFullscreen = false
            isTransitioningFullscreen = false
            PlaybackMenuState.shared.setFullscreen(false)
            controlsModel.setFullscreen(false)
        }
    }

    /// 幂等确保本地键盘监视器在窗口内始终存活（覆盖进出全屏/视图重挂等边界场景）。
    func ensureKeyMonitor() {
        guard (window != nil || fullscreenWindow != nil), keyMonitor == nil else { return }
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

    private func handleKey(_ event: NSEvent) -> Bool {
        guard let eventWindow = event.window else { return false }
        guard !isHiddenOrHasHiddenAncestor else { return false }
        let activeWindow = isFullscreen ? fullscreenWindow : window
        guard let activeWindow, eventWindow === activeWindow else { return false }
        guard eventWindow.isKeyWindow || isFullscreen else { return false }
        if Self.isEditingText(in: eventWindow) {
            return false
        }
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
                guard isFullscreen else { return false }
                performToggleFullscreen()
                return true
            case 123:  // ←
                guard !event.isARepeat, !controlsModel.isLive else { return true }
                controlsModel.skip(by: -15)
                return true
            case 124:  // →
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

    // MARK: - 平滑无边框全屏（零私有 API）

    @discardableResult
    func toggleNativeFullscreen() -> Bool {
        performToggleFullscreen()
        return true
    }

    func performToggleFullscreen() {
        guard !isTransitioningFullscreen else { return }
        if isFullscreen {
            exitFullscreen()
        } else {
            enterFullscreen()
        }
    }

    private func enterFullscreen() {
        guard let sourceWindow = window,
              let screen = sourceWindow.screen ?? NSScreen.main else { return }

        isTransitioningFullscreen = true
        isFullscreen = true
        controlsModel.setPanelOpen(false)

        let startRect = sourceWindow.convertToScreen(convert(bounds, to: nil))
        let targetRect = screen.frame

        let fsWin = MacFullscreenWindow(contentRect: startRect)
        fsWin.backgroundColor = .black
        fsWin.isOpaque = true
        fsWin.hasShadow = false
        fsWin.level = .floating
        fsWin.collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle, .stationary]
        fsWin.isReleasedWhenClosed = false

        let content = NSView(frame: NSRect(origin: .zero, size: startRect.size))
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.black.cgColor
        fsWin.contentView = content

        // 把 stageView 整体迁入全屏窗口，保留所有图层、弹幕、控制栏与 PiP 控制器
        stageView.removeFromSuperview()
        stageView.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stageView)
        Self.pinToEdges(stageView, in: content)
        content.layoutSubtreeIfNeeded()

        fullscreenWindow = fsWin
        let previousOptions = NSApp.presentationOptions
        savedPresentationOptions = previousOptions
        NSApp.presentationOptions = previousOptions.union([.autoHideMenuBar, .autoHideDock])

        PlaybackMenuState.shared.setFullscreen(true)
        controlsModel.setFullscreen(true)
        danmakuView?.beginSizeTransition(target: targetRect.size)

        fsWin.makeKeyAndOrderFront(nil)
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        ensureKeyMonitor()

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.34
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            fsWin.animator().setFrame(targetRect, display: true)
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isTransitioningFullscreen = false
                self.danmakuView?.endSizeTransition()
                self.stageView.layoutSubtreeIfNeeded()
                self.videoLayerView.layoutSubtreeIfNeeded()
                self.controlsModel.pokeActivity()
            }
        }
    }

    private func exitFullscreen() {
        guard let fsWin = fullscreenWindow else {
            isFullscreen = false
            PlaybackMenuState.shared.setFullscreen(false)
            controlsModel.setFullscreen(false)
            return
        }

        isTransitioningFullscreen = true
        controlsModel.setPanelOpen(false)
        restorePresentationOptions()

        let targetRect: NSRect
        if let sourceWindow = window {
            targetRect = sourceWindow.convertToScreen(convert(bounds, to: nil))
        } else {
            targetRect = fsWin.frame.insetBy(dx: 120, dy: 80)
        }

        danmakuView?.beginSizeTransition(target: targetRect.size)

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.28
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            fsWin.animator().setFrame(targetRect, display: true)
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.restoreStageInline()
                fsWin.orderOut(nil)
                fsWin.close()
                self.fullscreenWindow = nil
                self.isFullscreen = false
                self.isTransitioningFullscreen = false
                self.window?.makeKeyAndOrderFront(nil)
                PlaybackMenuState.shared.setFullscreen(false)
                controlsModel.setFullscreen(false)
                self.danmakuView?.endSizeTransition()
                self.stageView.layoutSubtreeIfNeeded()
                self.videoLayerView.layoutSubtreeIfNeeded()
                self.ensureKeyMonitor()
            }
        }
    }

    private func restoreStageInline() {
        stageView.removeFromSuperview()
        stageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stageView)
        Self.pinToEdges(stageView, in: self)
        layoutSubtreeIfNeeded()
    }

    private func restorePresentationOptions() {
        guard let savedPresentationOptions else { return }
        NSApp.presentationOptions = savedPresentationOptions
        self.savedPresentationOptions = nil
    }
}

// MARK: - AVPictureInPictureControllerDelegate

extension DanmakuPlayerView: AVPictureInPictureControllerDelegate {
    /// 退出画中画返回应用时，先确保宿主窗口（主窗口或全屏窗口）可见前置并完成布局，
    /// 再同步回调 `completionHandler(true)`，让系统动画平滑飞回 `videoLayerView.playerLayer`。
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        let restore = { [weak self] in
            guard let self, let targetWindow = self.stageView.window ?? self.window else {
                completionHandler(false)
                return
            }
            if targetWindow.isMiniaturized {
                targetWindow.deminiaturize(nil)
            }
            targetWindow.makeKeyAndOrderFront(nil)
            if #available(macOS 14.0, *) {
                NSApp.activate()
            } else {
                NSApp.activate(ignoringOtherApps: true)
            }
            targetWindow.contentView?.layoutSubtreeIfNeeded()
            self.stageView.layoutSubtreeIfNeeded()
            self.videoLayerView.layoutSubtreeIfNeeded()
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
        stageView.layoutSubtreeIfNeeded()
        videoLayerView.layoutSubtreeIfNeeded()
        danmakuView?.isHidden = true
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        pipPlaceholderView.setVisible(true, animated: true)
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        pipPlaceholderView.setVisible(false, animated: false)
        danmakuView?.isHidden = false
    }

    func pictureInPictureControllerWillStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        stageView.layoutSubtreeIfNeeded()
        videoLayerView.layoutSubtreeIfNeeded()
        pipPlaceholderView.setVisible(false, animated: true)
        danmakuView?.beginSizeTransition(target: stageView.bounds.size)
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        pipPlaceholderView.setVisible(false, animated: false)
        danmakuView?.isHidden = false
        danmakuView?.endSizeTransition()
        controlsModel.pokeActivity()
    }
}

// MARK: - 辅助视图与窗口

/// 叶子视图：通过 `makeBackingLayer()` 直接以 `AVPlayerLayer` 作为原生承载层，
/// 不含任何子视图，确保 macOS `AVPictureInPictureController` 读取到零偏差的实时窗口坐标。
private final class MacVideoLayerView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func makeBackingLayer() -> CALayer {
        let layer = AVPlayerLayer()
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
        return layer
    }

    var playerLayer: AVPlayerLayer {
        layer as! AVPlayerLayer
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

/// 画中画期间的简洁黑底占位提示，进出时平滑淡入淡出。
private final class MacPiPPlaceholderView: NSView {
    private var targetVisible = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        alphaValue = 0
        isHidden = true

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
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    func setVisible(_ visible: Bool, animated: Bool) {
        targetVisible = visible
        if visible { isHidden = false }
        guard animated else {
            alphaValue = visible ? 1 : 0
            isHidden = !visible
            return
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = visible ? 0.18 : 0.12
            animator().alphaValue = visible ? 1 : 0
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.targetVisible else { return }
                self.isHidden = true
            }
        }
    }
}

private final class MacFullscreenWindow: NSWindow {
    convenience init(contentRect: NSRect) {
        self.init(
            contentRect: contentRect,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}
#endif
