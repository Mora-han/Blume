#if os(iOS)
import AVFoundation
import AVKit
import SwiftUI
import UIKit

/// 100% Apple 官方原生 `AVPlayerViewController` 播放器桥接（零私有 API、零自绘控制栏）。
///
/// 架构：
/// - 播放引擎、控制栏、进度条预览、全屏缩放/旋转动画、AirPlay、画中画、倍速菜单与双指缩放
///   **100% 交给系统原生 `AVPlayerViewController`**（与 Safari / Apple TV 完全一致）；
/// - 通过官方公开的 `avPlayerVC.contentOverlayView` 挂载：
///   1. 弹幕层 `DanmakuOverlayView`（自动跟随系统进出全屏）；
///   2. 长按 2× 倍速浮层提示 + SponsorBlock 空降撤销提示卡；
/// - 通过 `UILongPressGestureRecognizer` 保留 B 站招牌的「长按画面 2× 快进」体验（页内与全屏通用）；
/// - 通过公开的 `AVPlayerViewControllerDelegate` 同步全屏状态，确保进出全屏不中断播放与弹幕。
struct IOSPlayerSurface: UIViewControllerRepresentable {
    let player: AVPlayer
    let engine: DanmakuEngine?
    let danmakuEnabled: Bool
    let danmakuSettings: DanmakuSettings
    let config: IOSPlayerSurfaceConfig

    func makeUIViewController(context: Context) -> IOSPlayerViewController {
        let controller = IOSPlayerViewController()
        controller.apply(player: player,
                         engine: engine,
                         danmakuEnabled: danmakuEnabled,
                         danmakuSettings: danmakuSettings,
                         config: config)
        return controller
    }

    func updateUIViewController(_ controller: IOSPlayerViewController, context: Context) {
        controller.apply(player: player,
                         engine: engine,
                         danmakuEnabled: danmakuEnabled,
                         danmakuSettings: danmakuSettings,
                         config: config)
    }
}

// MARK: - 覆盖层轻 HUD 状态（2× 快进提示 + 空降提示卡）

@MainActor
private final class NativePlayerOverlayState: ObservableObject {
    @Published var isFastForwarding = false
    @Published var sponsorNotice: SponsorNotice?
    var onSponsorUndo: @MainActor () -> Void = {}
    var onSponsorDismiss: @MainActor () -> Void = {}
}

private struct NativePlayerOverlayHUD: View {
    @ObservedObject var state: NativePlayerOverlayState

    var body: some View {
        ZStack {
            VStack {
                if state.isFastForwarding {
                    HStack(spacing: 6) {
                        Image(systemName: "forward.fill")
                            .font(.system(size: 13, weight: .semibold))
                        Text("2 倍速播放中")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background {
                        Capsule()
                            .fill(.black.opacity(0.45))
                            .glassEffect(.regular, in: Capsule())
                    }
                    .padding(.top, 54)
                    .transition(.scale(scale: 0.85).combined(with: .opacity))
                    .allowsHitTesting(false)
                }
                Spacer()
            }
            .animation(.spring(response: 0.24, dampingFraction: 0.78), value: state.isFastForwarding)

            if let notice = state.sponsorNotice {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        SponsorNoticeCard(notice: notice,
                                          onUndo: state.onSponsorUndo,
                                          onDismiss: state.onSponsorDismiss)
                            .padding(.trailing, 16)
                            .padding(.bottom, 76)
                    }
                }
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .environment(\.colorScheme, .dark)
    }
}

/// 透传空白区域触摸的宿主容器：仅在存在空降撤销卡片时响应按钮点击，其余触摸完全交给底层原生 `AVPlayerViewController`。
private final class PassthroughHostView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}

// MARK: - 播放器控制器（封装原生 AVPlayerViewController）

@MainActor
final class IOSPlayerViewController: UIViewController {
    private static var nextDebugID = 0
    let debugInstanceID: Int = {
        nextDebugID += 1
        return nextDebugID
    }()

    /// 保留模型引用以兼容调试钩子
    let model = IOSPlayerBarModel()

    private let avPlayerVC = AVPlayerViewController()
    private let overlayState = NativePlayerOverlayState()
    private var hudHost: UIHostingController<NativePlayerOverlayHUD>?
    private var danmakuOverlay: DanmakuOverlayView?
    private weak var danmakuEngine: DanmakuEngine?
    private var danmakuEnabled = true
    private var danmakuSettings = DanmakuSettings.current

    private var player: AVPlayer?
    private var config = IOSPlayerSurfaceConfig()
    private(set) var isFullscreen = false
    private var audioSessionObservers: [NSObjectProtocol] = []
    private let mediumHaptic = UIImpactFeedbackGenerator(style: .medium)

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        // 配置 100% 原生 AVPlayerViewController
        avPlayerVC.showsPlaybackControls = true
        avPlayerVC.allowsPictureInPicturePlayback = true
        avPlayerVC.canStartPictureInPictureAutomaticallyFromInline = true
        avPlayerVC.allowsVideoFrameAnalysis = true
        avPlayerVC.videoGravity = .resizeAspect
        avPlayerVC.speeds = PlayerController.speedOptions.map {
            AVPlaybackSpeed(rate: $0, localizedName: PlayerController.speedText($0))
        }
        avPlayerVC.delegate = self

        addChild(avPlayerVC)
        avPlayerVC.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(avPlayerVC.view)
        pin(avPlayerVC.view, to: view)
        avPlayerVC.didMove(toParent: self)

        installOverlayHUD()
        installLongPressFastForward()
        installAudioSession()

        if let player {
            avPlayerVC.player = player
        }
        rebuildDanmakuOverlayIfNeeded()
        PlayerDebugHooks.arm(playerController: self)
    }

    deinit {
        for observer in audioSessionObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        if isFullscreen {
            Task { @MainActor in
                PlayerPresentationState.shared.setFullscreen(false)
            }
        }
    }

    // MARK: - SwiftUI 同步入口

    func apply(player: AVPlayer,
               engine: DanmakuEngine?,
               danmakuEnabled: Bool,
               danmakuSettings: DanmakuSettings,
               config: IOSPlayerSurfaceConfig) {
        let playerChanged = self.player !== player
        self.player = player
        self.config = config
        self.danmakuEnabled = danmakuEnabled
        self.danmakuSettings = danmakuSettings

        overlayState.sponsorNotice = config.sponsorNotice
        overlayState.onSponsorUndo = config.onSponsorUndo
        overlayState.onSponsorDismiss = config.onSponsorDismiss

        if isViewLoaded {
            if playerChanged {
                avPlayerVC.player = player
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
    }

    private func syncDanmakuOverlay(_ overlay: DanmakuOverlayView) {
        overlay.player = player
        overlay.enabled = danmakuEnabled
        overlay.apply(settings: danmakuSettings)
    }

    // MARK: - 官方 contentOverlayView 挂载（弹幕 + 2× 提示 + 空降卡）

    private func installOverlayHUD() {
        guard let overlayContainer = avPlayerVC.contentOverlayView else { return }
        let host = UIHostingController(rootView: NativePlayerOverlayHUD(state: overlayState))
        host.view.backgroundColor = .clear
        host.view.isUserInteractionEnabled = false
        host.view.translatesAutoresizingMaskIntoConstraints = false
        avPlayerVC.addChild(host)
        overlayContainer.addSubview(host.view)
        pin(host.view, to: overlayContainer)
        host.didMove(toParent: avPlayerVC)
        hudHost = host
    }

    private func rebuildDanmakuOverlayIfNeeded() {
        danmakuOverlay?.removeFromSuperview()
        danmakuOverlay = nil
        guard let engine = danmakuEngine,
              let overlayContainer = avPlayerVC.contentOverlayView else { return }
        let overlay = DanmakuOverlayView(engine: engine, player: player)
        overlay.isUserInteractionEnabled = false
        overlay.translatesAutoresizingMaskIntoConstraints = false
        if let hudView = hudHost?.view {
            overlayContainer.insertSubview(overlay, belowSubview: hudView)
        } else {
            overlayContainer.addSubview(overlay)
        }
        pin(overlay, to: overlayContainer)
        syncDanmakuOverlay(overlay)
        danmakuOverlay = overlay
    }

    // MARK: - 长按画面 2 倍速快进（与原生手势共存）

    private func installLongPressFastForward() {
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.35
        longPress.cancelsTouchesInView = false
        longPress.delegate = self
        avPlayerVC.view.addGestureRecognizer(longPress)
    }

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard !config.isLive else { return }
        switch gesture.state {
        case .began:
            mediumHaptic.impactOccurred()
            overlayState.isFastForwarding = true
            config.onBeginHoldFastForward()
        case .ended, .cancelled, .failed:
            guard overlayState.isFastForwarding else { return }
            overlayState.isFastForwarding = false
            config.onEndHoldFastForward()
        default:
            break
        }
    }

    // MARK: - 音频会话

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
                    if type == .ended,
                       let rawOpt = info[AVAudioSessionInterruptionOptionKey] as? UInt,
                       AVAudioSession.InterruptionOptions(rawValue: rawOpt).contains(.shouldResume) {
                        self.player?.play()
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

    private func pin(_ child: UIView, to container: UIView) {
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            child.topAnchor.constraint(equalTo: container.topAnchor),
            child.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }

    // MARK: - 兼容接口（供调试钩子使用）

    func toggleFullscreen() {}
    func togglePictureInPicture() {}

    var debugOverlayDescription: String {
        "nativeAVKit fullscreen=\(isFullscreen)"
    }

    func debugDumpLayerOrder() -> String {
        avPlayerVC.contentOverlayView?.subviews.map { "\(type(of: $0))(\($0.frame))" }.joined(separator: " -> ") ?? ""
    }

    func debugStartPictureInPicture() {}
    func debugStopPictureInPicture() {}
}

// MARK: - UIGestureRecognizerDelegate

extension IOSPlayerViewController: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }
}

// MARK: - AVPlayerViewControllerDelegate（100% 公开 API 全屏生命周期同步）

extension IOSPlayerViewController: AVPlayerViewControllerDelegate {
    nonisolated func playerViewController(
        _ playerViewController: AVPlayerViewController,
        willBeginFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator
    ) {
        Task { @MainActor [weak self] in
            self?.isFullscreen = true
            PlayerPresentationState.shared.setFullscreen(true)
        }
    }

    nonisolated func playerViewController(
        _ playerViewController: AVPlayerViewController,
        willEndFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator
    ) {
        let wasPlaying = MainActor.assumeIsolated { self.player?.timeControlStatus == .playing }
        coordinator.animate(alongsideTransition: nil) { [weak self] context in
            guard !context.isCancelled else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isFullscreen = false
                PlayerPresentationState.shared.setFullscreen(false)
                // 系统退出全屏后保持原先播放状态，避免意外暂停
                if wasPlaying, self.player?.timeControlStatus != .playing {
                    self.player?.play()
                }
            }
        }
    }
}
#endif
