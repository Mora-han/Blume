#if os(macOS)
import AppKit
#endif
import SwiftUI

extension Notification.Name {
    /// macOS 菜单栏 / 快捷键触发当前页刷新（`⌘R`）。
    public static let biliRefreshCurrentPage = Notification.Name("BiliClient.refreshCurrentPage")
    /// macOS 快捷键切换侧边栏主项（`⌘1`–`⌘9`），`object` 为 `Int` 索引。
    public static let biliSelectSidebarIndex = Notification.Name("BiliClient.selectSidebarIndex")
    /// macOS 快捷键聚焦侧栏搜索框（`⌘L`）。
    public static let biliFocusSearch = Notification.Name("BiliClient.focusSearch")
    /// macOS 快捷键返回上一页（`⌘[`）。
    public static let biliNavigateBack = Notification.Name("BiliClient.navigateBack")
    /// macOS 快捷键调整信息流卡片列数（`⌘+` / `⌘-`），`object` 为 `Int` 增量（-1 更宽更大 / +1 更多更密）。
    public static let biliAdjustCardColumns = Notification.Name("BiliClient.adjustCardColumns")
}

/// 顶部菜单栏“播放”菜单的状态中枢。
@MainActor
public final class PlaybackMenuState: ObservableObject {
    public static let shared = PlaybackMenuState()

    @Published public private(set) var isActive = false
    @Published public private(set) var danmakuEnabled = true
    @Published public private(set) var isDetached = false
    @Published public private(set) var isAlwaysOnTop = false
    @Published public private(set) var isFullscreen = false
    @Published public private(set) var hasPlayer = false
    @Published public private(set) var isMuted = false
    @Published public private(set) var supportsPiP = false

    private var toggleDanmakuAction: (() -> Void)?
    private var toggleDetachAction: (() -> Void)?
    private var toggleAlwaysOnTopAction: (() -> Void)?
    #if os(macOS)
    private weak var playerView: DanmakuPlayerView?
    #endif

    private init() {}

    // MARK: - 播放页绑定

    func bind(danmakuEnabled: Bool,
              isDetached: Bool,
              isAlwaysOnTop: Bool = false,
              toggleDanmaku: @escaping () -> Void,
              toggleDetach: @escaping () -> Void,
              toggleAlwaysOnTop: (() -> Void)? = nil) {
        self.danmakuEnabled = danmakuEnabled
        self.isDetached = isDetached
        self.isAlwaysOnTop = isAlwaysOnTop
        toggleDanmakuAction = toggleDanmaku
        toggleDetachAction = toggleDetach
        toggleAlwaysOnTopAction = toggleAlwaysOnTop
        isActive = true
    }

    func unbind() {
        toggleDanmakuAction = nil
        toggleDetachAction = nil
        toggleAlwaysOnTopAction = nil
        isActive = false
        isDetached = false
        isAlwaysOnTop = false
        isFullscreen = false
    }

    func setDanmakuEnabled(_ enabled: Bool) { danmakuEnabled = enabled }
    func setDetached(_ detached: Bool) { isDetached = detached }
    func setAlwaysOnTop(_ pinned: Bool) { isAlwaysOnTop = pinned }
    func setFullscreen(_ fullscreen: Bool) { isFullscreen = fullscreen }
    func setMuted(_ muted: Bool) { isMuted = muted }
    func setSupportsPiP(_ supported: Bool) { supportsPiP = supported }

    #if os(macOS)
    func attachPlayerView(_ view: DanmakuPlayerView) {
        playerView = view
        hasPlayer = true
    }

    func detachPlayerView(_ view: DanmakuPlayerView) {
        guard playerView === view else { return }
        playerView = nil
        hasPlayer = false
        isFullscreen = false
    }
    #endif

    // MARK: - 菜单动作

    public func performToggleDanmaku() { toggleDanmakuAction?() }
    public func performToggleDetach() { toggleDetachAction?() }
    public func performToggleAlwaysOnTop() { toggleAlwaysOnTopAction?() }

    public func performTogglePlay() {
        #if os(macOS)
        playerView?.controlsModel.togglePlay(showFeedback: true)
        #endif
    }

    public func performToggleMute() {
        #if os(macOS)
        playerView?.controlsModel.toggleMute()
        #endif
    }

    public func performAdjustVolume(by delta: Float) {
        #if os(macOS)
        playerView?.controlsModel.adjustVolume(by: delta)
        #endif
    }

    public func performSkip(by seconds: Double) {
        #if os(macOS)
        guard let view = playerView, !view.controlsModel.isLive else { return }
        view.controlsModel.skip(by: seconds)
        #endif
    }

    public func performStepSpeed(delta: Int) {
        #if os(macOS)
        guard let view = playerView, !view.controlsModel.isLive else { return }
        view.controlsModel.stepSpeed(delta: delta)
        #endif
    }

    public func performResetSpeed() {
        #if os(macOS)
        guard let view = playerView, !view.controlsModel.isLive else { return }
        view.controlsModel.setSpeed(1.0, showFeedback: true)
        #endif
    }

    public func performToggleFullscreen() {
        #if os(macOS)
        guard let view = playerView else { return }
        guard view.toggleNativeFullscreen() else {
            view.window?.toggleFullScreen(nil)
            return
        }
        #endif
    }

    public func performTogglePictureInPicture() {
        #if os(macOS)
        playerView?.performTogglePictureInPicture()
        #endif
    }
}
