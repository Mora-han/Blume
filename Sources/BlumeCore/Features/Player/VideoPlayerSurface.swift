#if os(macOS)
import AppKit
#endif
import SwiftUI

/// 视频播放组件：画面 + 弹幕层 + 控制栏。
///
/// 这个视图不包含任何窗口逻辑——它既可以直接放在播放页里（默认形态），
/// 也可以在点击“分离窗口”时被放进按需创建的窗口中使用。
///
/// - macOS：系统 `AVPlayerView` 负责画面与原生全屏，控件是自绘的液态玻璃胶囊栏。
/// - iOS：自建播放器（`AVPlayerLayer` + 自绘控制层 + 自建全屏），见 `IOSPlayerSurface`。
///
/// 观看人数、弹幕开关、分离窗口都不浮在画面上：页内放在视频下方那一行
/// （与清晰度切换同排），分离窗口里则只有画面与这条控制栏。
struct VideoPlayerSurface: View {
    @ObservedObject var playerController: PlayerController
    let engine: DanmakuEngine
    /// 播放页里的弹幕设置（改动会立刻应用到在屏弹幕）
    let danmakuSettings: DanmakuSettings
    var subtitles: [VideoSubtitleTrack] = []
    var currentSubtitleId: String? = nil
    var subtitleCues: [VideoSubtitleCue] = []
    var chapters: [VideoChapter] = []
    var danmakuHeatmap: [CGFloat] = []
    var posterURL: URL? = nil
    var onSelectSubtitle: @MainActor (VideoSubtitleTrack?) -> Void = { _ in }
    @AppStorage("danmakuEnabled") private var danmakuEnabled = true

    var body: some View {
        ZStack {
            Color.black
            if let player = playerController.player {
                #if os(macOS)
                PlayerSurfaceView(player: player,
                                  engine: engine,
                                  danmakuEnabled: danmakuEnabled,
                                  danmakuSettings: danmakuSettings,
                                  controls: controls)
                #else
                IOSPlayerSurface(player: player,
                                 engine: engine,
                                 danmakuEnabled: danmakuEnabled,
                                 danmakuSettings: danmakuSettings,
                                 config: controls,
                                 posterURL: posterURL)
                #endif
            }
            // 空降提示卡片不在这里画：它必须活在播放器自己的视图树里，
            // 否则会被播放器盖住、也进不了全屏（见 SponsorNoticeHostView）。
        }
        .clipped()
    }

    #if os(macOS)
    /// 自绘控制栏的输入：动作直接挂到 PlayerController，弹幕开关写回 @AppStorage。
    private var controls: PlayerBarConfig {
        var config = PlayerBarConfig()
        config.isLive = false
        config.speed = playerController.speed
        config.danmakuEnabled = danmakuEnabled
        config.qualities = playerController.qualities
        config.currentQualityId = playerController.currentQualityId
        config.sponsorMarkers = playerController.sponsorMarkers
        config.sponsorNotice = playerController.sponsorNotice
        config.onlineText = playerController.onlineText
        config.subtitles = subtitles
        config.currentSubtitleId = currentSubtitleId
        config.subtitleCues = subtitleCues
        config.chapters = chapters
        config.danmakuHeatmap = danmakuHeatmap
        config.onSelectSubtitle = onSelectSubtitle
        config.onSponsorUndo = { playerController.undoSponsorAction() }
        config.onSponsorDismiss = { playerController.dismissSponsorNotice() }
        config.onTogglePlay = { playerController.togglePlay() }
        config.onSeek = { playerController.seek(to: $0) }
        config.onSkip = { playerController.skip(by: $0) }
        config.onToggleDanmaku = { danmakuEnabled.toggle() }
        config.onSelectQuality = { quality in
            Task { await playerController.selectQuality(quality) }
        }
        config.onSetSpeed = { playerController.setSpeed($0) }
        return config
    }
    #else
    /// iOS 控制层的输入：与 macOS 那份一一对应，动作同样只挂到 PlayerController。
    private var controls: IOSPlayerSurfaceConfig {
        var config = IOSPlayerSurfaceConfig()
        config.isLive = false
        config.speed = playerController.speed
        config.danmakuEnabled = danmakuEnabled
        config.qualities = playerController.qualities
        config.currentQualityId = playerController.currentQualityId
        config.speed = playerController.speed
        config.sponsorMarkers = playerController.sponsorMarkers
        config.sponsorNotice = playerController.sponsorNotice
        config.onlineText = playerController.onlineText
        config.subtitles = subtitles
        config.currentSubtitleId = currentSubtitleId
        config.subtitleCues = subtitleCues
        config.chapters = chapters
        config.danmakuHeatmap = danmakuHeatmap
        config.onSelectSubtitle = onSelectSubtitle
        config.onSponsorUndo = { playerController.undoSponsorAction() }
        config.onSponsorDismiss = { playerController.dismissSponsorNotice() }
        config.onTogglePlay = { playerController.togglePlay() }
        config.onSeek = { playerController.seek(to: $0) }
        config.onToggleDanmaku = { danmakuEnabled.toggle() }
        config.onSelectQuality = { quality in
            Task { await playerController.selectQuality(quality) }
        }
        config.onSetSpeed = { playerController.setSpeed($0) }
        // 长按画面 2 倍速：与 macOS 长按右方向键共用同一套入口
        config.onBeginHoldFastForward = { playerController.beginHoldFastForward() }
        config.onEndHoldFastForward = { playerController.endHoldFastForward() }
        return config
    }
    #endif
}

/// 播放区域左上角“在线人数”徽标。
/// 「N 人在看」胶囊。
///
/// 用**系统材质**（`Material`）+ 系统 `Label`（SF Symbol + 系统字体）构成，
/// 不再自绘颜色与形状：
///
/// - `.ultraThinMaterial` 是系统毛玻璃，iOS 15 与新系统都是原生实现，自动跟随
///   深浅色、「降低透明度」无障碍设置，且不需要为旧系统降级；
/// - 外层控制层已经强制 `colorScheme == .dark`，所以这里拿到的是深色材质，
///   压在视频画面上时不会像浅色材质那样糊成一片；
/// - 尺寸完全由 `Label` 的内容决定，不存在自绘胶囊里「宽度算错」的问题。
///
/// 早先试过用 `UIVisualEffectView` + `UILabel` 包成 `UIViewRepresentable`：
/// 它没有固有尺寸（`intrinsicContentSize` 为 -1），SwiftUI 会当成可任意拉伸，
/// 实测胶囊被拉到 200pt 宽。系统 Material 没有这个问题。
struct PlayerOnlineBadge: View {
    let text: String

    var body: some View {
        Label("\(text) 人在看", systemImage: "person.2.fill")
            .labelStyle(.titleAndIcon)
            .font(.caption.weight(.medium))
            .monospacedDigit()
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
            // 徽标只是读数，不要吃掉画面上的点按
            .allowsHitTesting(false)
            .accessibilityLabel("\(text) 人在看")
    }
}

/// 播放区域最近一次的屏幕 frame（由 `PlayerAreaReporter` 持续写入）。
/// 用引用类型保存，避免布局期间写 @State 触发 SwiftUI 警告。
final class PlayerAreaFrameBox {
    var frame: CGRect = .zero
}

/// 锚点：实时上报播放区域在屏幕坐标中的 frame（含滚动/窗口移动/缩放）。
/// 播放区域平时就是页面里的普通视图，只有需要创建播放窗口（分离/全屏）时
/// 才用它把窗口精确覆盖到画面所在位置。
#if os(macOS)
struct PlayerAreaReporter: NSViewRepresentable {
    let onFrame: (CGRect) -> Void

    func makeNSView(context: Context) -> FrameView {
        let view = FrameView()
        view.onFrame = onFrame
        return view
    }

    func updateNSView(_ nsView: FrameView, context: Context) {
        nsView.onFrame = onFrame
        nsView.report()
    }

    final class FrameView: NSView {
        var onFrame: (CGRect) -> Void = { _ in }
        private var lastReported: CGRect?
        private var windowObservers: [NSObjectProtocol] = []
        private var scrollObserver: NSObjectProtocol?

        override func layout() {
            super.layout()
            report()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            for observer in windowObservers {
                NotificationCenter.default.removeObserver(observer)
            }
            windowObservers = []
            if let scrollObserver {
                NotificationCenter.default.removeObserver(scrollObserver)
            }
            scrollObserver = nil
            guard let window else { return }
            windowObservers.append(NotificationCenter.default.addObserver(
                forName: NSWindow.didMoveNotification, object: window, queue: .main
            ) { [weak self] _ in self?.report() })
            windowObservers.append(NotificationCenter.default.addObserver(
                forName: NSWindow.didResizeNotification, object: window, queue: .main
            ) { [weak self] _ in self?.report() })
            if let scroll = enclosingScrollView {
                scroll.contentView.postsBoundsChangedNotifications = true
                scrollObserver = NotificationCenter.default.addObserver(
                    forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main
                ) { [weak self] _ in self?.report() }
            }
            report()
        }

        deinit {
            for observer in windowObservers {
                NotificationCenter.default.removeObserver(observer)
            }
            if let scrollObserver {
                NotificationCenter.default.removeObserver(scrollObserver)
            }
        }

        func report() {
            guard let window else { return }
            let frame = window.convertToScreen(convert(bounds, to: nil))
            guard frame.width >= 4, frame.height >= 4 else {
                lastReported = nil
                return
            }
            if let lastReported, Self.framesEqual(lastReported, frame) { return }
            lastReported = frame
            onFrame(frame)
        }

        private static func framesEqual(_ a: CGRect, _ b: CGRect) -> Bool {
            abs(a.origin.x - b.origin.x) < 0.5
                && abs(a.origin.y - b.origin.y) < 0.5
                && abs(a.width - b.width) < 0.5
                && abs(a.height - b.height) < 0.5
        }
    }
}
#endif
