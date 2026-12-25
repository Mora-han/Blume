#if os(iOS)
import AVFoundation
import AVKit
import SwiftUI
import UIKit

// MARK: - 配置

/// iOS 自建播放器的输入：展示所需状态 + 宿主动作闭包。
///
/// 与 macOS 的 `PlayerBarConfig` 同一套分工：宿主（`VideoPlayerSurface` /
/// `LivePlayerSurface`）在每次 SwiftUI 更新时整体推给 `IOSPlayerBarModel.apply(_:)`，
/// 播放器自己只认这一份值，不反向读页面。
struct IOSPlayerSurfaceConfig {
    /// 直播流：没有时间轴，进度排整体换成「直播」徽标
    var isLive = false
    /// 弹幕开关状态；nil = 这个播放器没有弹幕层（直播），不显示弹幕相关按钮
    var danmakuEnabled: Bool?
    var qualities: [PlayerController.Quality] = []
    var currentQualityId: Int?
    /// 权威倍速（`PlayerController.speed`）；换播放器/重建后由这里套回界面
    var speed: Float = 1
    /// 进度条上要画的空降片段
    var sponsorMarkers: [SponsorMarker] = []
    /// 刚刚发生的一次自动跳过/静音；nil = 不显示提示卡
    var sponsorNotice: SponsorNotice?
    /// 在线人数展示文本，画在画面左上角
    var onlineText: String?
    /// CC 外挂字幕轨道、当前选中轨道与解析后的字幕时间片
    var subtitles: [VideoSubtitleTrack] = []
    var currentSubtitleId: String?
    var subtitleCues: [VideoSubtitleCue] = []
    /// 视频章节节点
    var chapters: [VideoChapter] = []
    /// 弹幕高能密度曲线（0...1 归一化）
    var danmakuHeatmap: [CGFloat] = []
    /// 宿主自身已以全屏容器呈现（如离线缓存播放器 `.fullScreenCover`）：
    /// 首帧即以全屏控制栏形态渲染，点击「退出全屏」直接触发 `onExitEmbeddedFullscreen` 关掉容器，
    /// 避免再叠一层同样大小的全屏页。
    var isEmbeddedFullscreen = false
    var onExitEmbeddedFullscreen: (@MainActor () -> Void)? = nil

    var onTogglePlay: @MainActor () -> Void = {}
    var onSeek: @MainActor (Double) -> Void = { _ in }
    var onToggleDanmaku: @MainActor () -> Void = {}
    var onSelectQuality: @MainActor (PlayerController.Quality) -> Void = { _ in }
    var onSelectSubtitle: @MainActor (VideoSubtitleTrack?) -> Void = { _ in }
    var onSetSpeed: @MainActor (Float) -> Void = { _ in }
    var onSponsorUndo: @MainActor () -> Void = {}
    var onSponsorDismiss: @MainActor () -> Void = {}
    var onBeginHoldFastForward: @MainActor () -> Void = {}
    var onEndHoldFastForward: @MainActor () -> Void = {}
}

// MARK: - 状态中枢

/// iOS 控制栏的状态中枢。
///
/// 由播放器 VC 持有（不是 SwiftUI 页面侧）：全屏时整棵播放器视图会被搬进全屏容器，
/// 挂在页面里的浮层跟不上这一趟搬家。时间/播放状态按 0.25s 节拍从 `AVPlayer` 读取，
/// 只刷新这条小栏，不往播放页 body 发布（与 macOS `PlayerBarModel` 同一取舍）。
@MainActor
final class IOSPlayerBarModel: ObservableObject {
    // MARK: 宿主推入的状态
    @Published private(set) var isLive = false
    @Published private(set) var hasDanmakuToggle = false
    @Published private(set) var danmakuEnabled = true
    @Published private(set) var qualities: [PlayerController.Quality] = []
    @Published private(set) var currentQualityId: Int?
    @Published private(set) var sponsorMarkers: [SponsorMarker] = []
    @Published private(set) var sponsorNotice: SponsorNotice?
    @Published private(set) var onlineText: String?
    @Published private(set) var speed: Float = 1
    @Published private(set) var subtitles: [VideoSubtitleTrack] = []
    @Published private(set) var currentSubtitleId: String?
    @Published private(set) var chapters: [VideoChapter] = []
    @Published private(set) var danmakuHeatmap: [CGFloat] = []
    @Published private(set) var activeSubtitleText: String?
    private var subtitleCues: [VideoSubtitleCue] = []

    // MARK: 从 AVPlayer 读出的状态
    @Published private(set) var position: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var isBuffering = false

    // MARK: 交互状态
    @Published private(set) var isScrubbing = false
    private var pendingSeekTarget: (seconds: Double, setAt: CFTimeInterval)?
    @Published private(set) var scrubPreview: Double?
    @Published private(set) var isBarVisible = true
    @Published private(set) var isFullscreen = false
    /// 全屏进出缩放动画进行中：隐藏控制栏，等画面落定后再柔和淡入（与 Safari / AVKit 原生全屏一致）。
    @Published private(set) var isTransitioning = false
    /// 系统当前「可以」起画中画（KVO 自 `isPictureInPicturePossible`）
    @Published var isPictureInPicturePossible = false
    /// 当前这一条流有视频轨（refresh 节拍里从 `presentationSize` 得出）
    @Published private(set) var itemHasVideo = false
    /// 画中画入口该不该画。
    ///
    /// 不能只看 `isPictureInPicturePossible`：暂停时它会翻成 false，按钮就会在
    /// 「暂停」这一刻凭空消失，看起来像 bug。有视频轨就说明这能力属于这条流，
    /// 暂停中照样该给入口（点了系统自己会起播）。
    var supportsPictureInPicture: Bool {
        // `player != nil` 是最先成立、之后不再变的条件。
        //
        // 只看 `itemHasVideo` 时，视频加载完成前它是 false、完成后变 true，
        // 功能排于是从 7 个控件变成 8 个 —— 自适应宽度重算（44pt → 39.5pt），
        // 整排按钮重新分布，用户看到的就是「暂停等图标的左右位置跳一下」。
        // 控制栏本来就是在播放器就绪后才创建 overlay，所以加上这一条之后，
        // 从控制栏出现的第一帧起控件数就恒定。
        player != nil || isPictureInPicturePossible || itemHasVideo || isPictureInPictureActive
    }
    /// 画面正在浮窗里播（画中画）。
    ///
    /// 只由 `isPictureInPictureActive` 的 KVO 与每拍轮询写入，不靠 delegate 的
    /// 「开始/结束」回调：回调漏一次，命令式藏起来的控制栏就再也回不来。
    @Published private(set) var isPictureInPictureActive = false

    /// 宿主提供的「当前是否正在画中画」真值来源（每拍读一次）。
    /// KVO/delegate 只是加速器，漏了也能靠这一拍自愈。
    var pictureInPictureActiveProvider: (() -> Bool)?

    /// 栏上方展开的浮层卡片。三类共用同一套形态：液态玻璃、贴着唤出它的那颗按钮
    /// 向上弹出、水平居中对齐该按钮；开着期间栏绝不自动收起。
    enum BarPanel: Hashable {
        case speed
        case quality
        case subtitle
        case danmakuSettings
    }

    /// 当前开着的那张原生卡片（nil = 没开）。
    ///
    /// 卡片本身**不由我们画**：三张都走系统 popover，材质、定位、箭头、
    /// 点外面自动收起全是系统的。这里只留「哪一张开着」这一个事实，两个用途：
    /// 按钮高亮，以及 `hideIfIdle()` 据此拒绝在卡片开着时收起栏
    /// ——之前「点画质只剩一张卡、其它按钮全没了」就是缺了这条。
    @Published private(set) var presentedPanel: BarPanel?

    /// 开一张卡片（同一时刻只允许一张：开新的顺手关旧的）
    func openCard(_ panel: BarPanel) {
        presentedPanel = panel
        pokeActivity()
    }

    /// 收卡片。系统自己收（点外面）时也走这里：popover 的 isPresented
    /// 是双向绑定，值一翻就同步回来
    func closeCard() {
        guard presentedPanel != nil else { return }
        presentedPanel = nil
        pokeActivity()
    }

    /// 按钮锚点注册表：面板 → 那颗按钮的真实 UIView 盒子。
    ///
    /// 放在模型（引用类型）而不是 View 的 `@State`：View 是结构体，
    /// 回调里捕获到的是副本，写进去的字典不会落到真实存储上。
    /// 注册表在这里，真实按钮与调试入口查的是同一份。
    var cardAnchors: [BarPanel: IOSCardAnchorBox] = [:]

    /// 弹一张卡（真实路径）。由覆盖层接上——它才知道每颗按钮的锚点与卡片内容。
    var presentCard: ((BarPanel) -> Void)?

    /// 收卡（真实路径）
    var dismissCard: (() -> Void)?

    /// 长按画面 2 倍速进行中：画面顶部中央要给出提示
    @Published private(set) var isFastForwarding = false

    /// 全屏锁屏防误触状态（仅全屏生效，退出全屏自动解锁）
    @Published private(set) var isLocked = false

    /// 画面手势实时 HUD（横向快进退 / 左侧亮度 / 右侧音量 / 瞬态提示）
    enum GestureHUD: Equatable {
        case scrub(target: Double, duration: Double, delta: Double)
        case brightness(Double)
        case volume(Double)
        case toast(text: String, symbol: String)
    }

    @Published private(set) var gestureHUD: GestureHUD?
    private var hudDismissTask: Task<Void, Never>?

    func setGestureHUD(_ hud: GestureHUD?) {
        hudDismissTask?.cancel()
        hudDismissTask = nil
        gestureHUD = hud
    }

    func showTransientHUD(_ hud: GestureHUD, duration: Double = 0.9) {
        hudDismissTask?.cancel()
        gestureHUD = hud
        hudDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled else { return }
            self?.gestureHUD = nil
        }
    }

    func toggleLock() {
        isLocked.toggle()
        if isLocked {
            closeCard()
            IOSNativeCardPresenter.shared.dismissNow()
            showTransientHUD(.toast(text: "已锁定屏幕", symbol: "lock.fill"))
        } else {
            showTransientHUD(.toast(text: "已解锁屏幕", symbol: "lock.open.fill"))
        }
        pokeActivity()
    }

    /// 控制栏顶边在覆盖层坐标系里的 y，供「点按画面」与「长按 2 倍速」排除栏内触摸。
    ///
    /// 刻意不是 `@Published`：只有手势代理读它，每帧量一次却触发整条栏重绘毫无意义。
    /// 0 = 还没量过，此时不做区域排除。
    var barTop: CGFloat = 0

    /// 手指不动多久后收起控制栏（只有播放中才收）
    private static let hideDelay: Double = 2.5

    var onToggleFullscreen: @MainActor () -> Void = {}
    var onTogglePictureInPicture: @MainActor () -> Void = {}

    private var config = IOSPlayerSurfaceConfig()
    private weak var player: AVPlayer?
    private var tickTimer: Timer?
    private var hideTask: Task<Void, Never>?
    private var lastLiveScrubAt: CFTimeInterval = 0

    // MARK: - 派生状态

    /// 是否画进度排（时间轴）。
    ///
    /// 判据**只能是 `isLive`**，不能捎带 `duration > 0`。点播视频在加载时
    /// `duration` 还是 0（要等 item 就绪才有），捎带这个条件会让加载中的点播
    /// 视频掉进直播排版——画出红点 +「直播」，加载完成才跳回进度条。
    /// 进度条本身对 `duration == 0` 是安全的（滑块区间钳到 `max(duration, 1)`、
    /// 时间显示 00:00），所以加载期直接画进度排即可，不必退回直播样式。
    var showTimeline: Bool { !isLive }
    /// 直播看的是实时流，倍速没有意义（真去改 rate 只会把缓冲搅乱），所以不画
    var showsSpeedControl: Bool { !isLive }
    /// 进度条上显示的时间：拖动中优先显示拖到的位置
    var displayPosition: Double { scrubPreview ?? position }
    var currentQualityName: String? {
        guard let currentQualityId else { return nil }
        return qualities.first { $0.id == currentQualityId }?.name
    }
    #if DEBUG
    private static let debugKeepBar = ProcessInfo.processInfo.arguments.contains("-keepBar")
    #endif

    /// 控制栏该不该露出来：画面进浮窗后页内这块是空的，栏跟着让位；
    /// 全屏缩放动画期间也不画——栏是播放视图的子层，会被一起缩放成一小坨糊，
    /// 原生播放器同样是「先放大落定、再淡入控件」。
    var isBarShown: Bool {
        if isTransitioning { return false }
        #if DEBUG
        if Self.debugKeepBar && !isPictureInPictureActive {
            return true
        }
        #endif
        return isBarVisible && !isPictureInPictureActive
    }

    // MARK: - 生命周期

    /// 绑定播放器并启动节拍；仅在切换为新 player 时刷新并唤醒控制栏，
    /// 避免 SwiftUI 父视图任意刷新（评论加载、直播弹幕、在线人数等）反复把已隐藏的控制栏顶出来。
    func bind(player: AVPlayer?) {
        let changed = self.player !== player
        if changed {
            self.player = player
            player?.biliDefaultRate = speed
        }
        startTicking()
        if changed {
            refresh()
            pokeActivity()
        }
    }

    /// 宿主每次 SwiftUI 更新时推入的配置。
    func apply(_ config: IOSPlayerSurfaceConfig) {
        self.config = config
        if isLive != config.isLive { isLive = config.isLive }
        if onlineText != config.onlineText { onlineText = config.onlineText }
        if let enabled = config.danmakuEnabled {
            if !hasDanmakuToggle { hasDanmakuToggle = true }
            if danmakuEnabled != enabled { danmakuEnabled = enabled }
        } else if hasDanmakuToggle {
            hasDanmakuToggle = false
        }
        if qualities != config.qualities { qualities = config.qualities }
        if currentQualityId != config.currentQualityId { currentQualityId = config.currentQualityId }
        if abs(speed - config.speed) > 0.01 { speed = config.speed }
        if sponsorMarkers != config.sponsorMarkers { sponsorMarkers = config.sponsorMarkers }
        if sponsorNotice != config.sponsorNotice {
            sponsorNotice = config.sponsorNotice
            // 提示卡贴在栏上方，两者一起出现才看得见「回退」
            if sponsorNotice != nil { pokeActivity() }
        }
        if subtitles != config.subtitles { subtitles = config.subtitles }
        if currentSubtitleId != config.currentSubtitleId { currentSubtitleId = config.currentSubtitleId }
        if subtitleCues != config.subtitleCues {
            subtitleCues = config.subtitleCues
            updateActiveSubtitle(at: displayPosition)
        }
        if chapters != config.chapters { chapters = config.chapters }
        if danmakuHeatmap != config.danmakuHeatmap { danmakuHeatmap = config.danmakuHeatmap }
    }

    func setFullscreen(_ fullscreen: Bool) {
        isFullscreen = fullscreen
        if !fullscreen && isLocked {
            isLocked = false
        }
        pokeActivity()
    }

    func setTransitioning(_ transitioning: Bool) {
        isTransitioning = transitioning
        if !transitioning {
            pokeActivity()
        }
    }

    private func startTicking() {
        guard tickTimer == nil else { return }
        // 0.25s 足够让时间码与进度看起来连续，又不至于频繁重绘整条栏
        tickTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    private func stopTicking() {
        tickTimer?.invalidate()
        tickTimer = nil
    }

    deinit {
        hideTask?.cancel()
        // 定时器被 runloop 强持有，宿主没了它照样每 0.25s 醒一次，必须在这里断掉
        tickTimer?.invalidate()
        tickTimer = nil
    }

    /// 停掉节拍（播放器 VC 离开窗口时用，避免空转）
    func pauseTicking() { stopTicking() }
    func resumeTicking() { startTicking() }

    private func refresh(forceTimeline: Bool = false) {
        guard let player else { return }
        let rawSeconds = player.currentTime().seconds
        // CC 字幕即使在控制栏隐藏时也实时同步，仅在文案确实变化时发布 @Published
        if !subtitleCues.isEmpty, rawSeconds.isFinite {
            updateActiveSubtitle(at: scrubPreview ?? max(rawSeconds, 0))
        } else if activeSubtitleText != nil {
            activeSubtitleText = nil
        }
        // 控制栏隐藏时不推送 position/duration，避免不可见时仍以 4Hz 触发整棵控制浮层重绘
        if forceTimeline || isBarShown {
            if rawSeconds.isFinite, !isScrubbing {
                let nextPos = max(rawSeconds, 0)
                if let pending = pendingSeekTarget {
                    let elapsed = CACurrentMediaTime() - pending.setAt
                    if abs(nextPos - pending.seconds) < 1.0 || elapsed > 0.7 {
                        pendingSeekTarget = nil
                    } else {
                        return
                    }
                }
                if abs(nextPos - position) > 0.05 || forceTimeline {
                    position = nextPos
                }
            }
            if let item = player.currentItem {
                let total = item.duration.seconds
                let nextDur = (total.isFinite && total > 0) ? total : 0
                if abs(nextDur - duration) > 0.1 || forceTimeline {
                    duration = nextDur
                }
            }
        }
        // 每拍校准一次画中画状态：delegate/KVO 漏一次也不会把栏永久留在隐藏态
        if let provider = pictureInPictureActiveProvider {
            setPictureInPictureActive(provider())
        }
        // 有视频轨 = 这条流配得上画中画入口（纯音频流不该出现那颗按钮）
        let presentation = player.currentItem?.presentationSize ?? .zero
        let hasVideo = presentation.width > 1 && presentation.height > 1
        if hasVideo != itemHasVideo { itemHasVideo = hasVideo }
        let playingNow = player.timeControlStatus == .playing
        if playingNow != isPlaying { isPlaying = playingNow }
        // 缓冲中：等数据、且确实没在推进，才画转圈（暂停不算）
        let bufferingNow = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
            && player.currentItem?.isPlaybackBufferEmpty == true
        if bufferingNow != isBuffering { isBuffering = bufferingNow }
    }

    private func updateActiveSubtitle(at seconds: Double) {
        let next = VideoMetaService.activeCueText(in: subtitleCues, at: seconds)
        if next != activeSubtitleText {
            activeSubtitleText = next
        }
    }

    func selectSubtitle(_ track: VideoSubtitleTrack?) {
        currentSubtitleId = track?.id
        if track == nil {
            subtitleCues = []
            activeSubtitleText = nil
        }
        config.onSelectSubtitle(track)
        pokeActivity()
    }

    /// 键盘方向键快进/快退（带原生胶囊 HUD 反馈）。
    func seekBy(_ delta: Double) {
        guard showTimeline, duration > 0 else { return }
        let current = scrubPreview ?? player?.currentTime().seconds ?? position
        let target = min(max(current + delta, 0), duration)
        position = target
        config.onSeek(target)
        let label = delta >= 0 ? "快进 \(Int(delta)) 秒" : "快退 \(Int(abs(delta))) 秒"
        showTransientHUD(.toast(text: label, symbol: delta >= 0 ? "goforward.5" : "gobackward.5"))
    }

    /// 键盘 `[` / `]` 步进调整倍速。
    func stepSpeed(delta: Int) {
        guard showsSpeedControl else { return }
        let options = PlayerController.speedOptions
        let currentIdx = options.firstIndex { abs($0 - speed) < 0.01 } ?? (options.firstIndex(of: 1.0) ?? 0)
        let nextIdx = min(max(currentIdx + delta, 0), options.count - 1)
        let nextSpeed = options[nextIdx]
        guard abs(nextSpeed - speed) > 0.01 else { return }
        setSpeed(nextSpeed)
        showTransientHUD(.toast(text: "倍速 \(PlayerController.speedText(nextSpeed))", symbol: "gauge.with.needle"))
    }

    // MARK: - 控制栏显隐

    /// 画面/栏上有任何触摸：显示控制栏并重新计时收起
    func pokeActivity() {
        let wasHidden = !isBarVisible
        isBarVisible = true
        if wasHidden {
            refresh(forceTimeline: true)
        }
        hideTask?.cancel()
        hideTask = Task { @MainActor [weak self] in
            await Task.biliSleep(seconds: 2.5)
            guard !Task.isCancelled else { return }
            self?.hideIfIdle()
        }
    }

    private func hideIfIdle() {
        // 转场动画中、拖动、原生卡片开着、长按 2 倍速中、以及「刚跳过一段、
        // 提示卡还在等人回退」时都不收；暂停不再算「必须常驻」的理由
        guard !isScrubbing, presentedPanel == nil,
              !isFastForwarding, sponsorNotice == nil else { return }
        isBarVisible = false
    }

    /// 点按画面：栏在就收起，不在就唤出（与原生播放器一致）。
    ///
    /// 不再需要「先关卡片」那一步：卡片由系统呈现，点画面落在它外面时
    /// 系统自己就先收了，这一拍根本轮不到我们。
    func toggleBarVisibility() {
        if isBarVisible {
            hideTask?.cancel()
            hideTask = nil
            isBarVisible = false
        } else {
            pokeActivity()
        }
    }

    // MARK: - 播放控制

    /// 播放/暂停。
    ///
    /// - Parameter pokingActivity: 是否顺带把控制栏唤出来并重置收起计时。
    ///   栏上那颗按钮、空格键这类「用户正在操作控制栏」的路径要传 true；
    ///   双击画面这种纯播放控制手势传 false——用户没要求看控制栏，
    ///   唤出来只会盖住画面（`pokeActivity` 还会重置收起计时，等于强行续命）。
    func seek(to seconds: Double) {
        let clamped = max(seconds, 0)
        position = clamped
        pendingSeekTarget = (clamped, CACurrentMediaTime())
        config.onSeek(clamped)
        pokeActivity()
    }

    func togglePlay(pokingActivity: Bool = true) {
        config.onTogglePlay()
        if pokingActivity {
            pokeActivity()
        }
        Task { @MainActor [weak self] in self?.refresh() }
    }

    func beginScrub(initialPosition: Double? = nil, knownDuration: Double? = nil) {
        if let knownDuration, knownDuration.isFinite, knownDuration > 0 {
            duration = knownDuration
        }
        guard duration > 0 else { return }
        let start = initialPosition.flatMap { $0.isFinite ? min(max($0, 0), duration) : nil } ?? position
        position = start
        isScrubbing = true
        scrubPreview = start
        lastLiveScrubAt = 0
        if PlayerController.shared.player === player {
            PlayerController.shared.isUserScrubbing = true
        }
    }

    func updateScrub(_ value: Double, wakingBar: Bool = true) {
        guard duration > 0 else { return }
        let clamped = min(max(value, 0), duration)
        isScrubbing = true
        scrubPreview = clamped
        if wakingBar {
            pokeActivity()
        }
        // 随拉随放：拖动期间按 120ms 节流实时关键帧跳转，手指滑到哪画面跟到哪
        let now = CACurrentMediaTime()
        if now - lastLiveScrubAt >= 0.12 {
            lastLiveScrubAt = now
            config.onSeek(clamped)
        }
    }

    func endScrub(targetOverride: Double? = nil, wakingBar: Bool = true) {
        let target = targetOverride ?? scrubPreview
        isScrubbing = false
        scrubPreview = nil
        if PlayerController.shared.player === player {
            PlayerController.shared.isUserScrubbing = false
        }
        if let target {
            let clamped = duration > 0 ? min(max(target, 0), duration) : max(target, 0)
            position = clamped
            pendingSeekTarget = (clamped, CACurrentMediaTime())
            config.onSeek(clamped)
        }
        if wakingBar {
            pokeActivity()
        }
    }

    func cancelScrub() {
        isScrubbing = false
        scrubPreview = nil
        if PlayerController.shared.player === player {
            PlayerController.shared.isUserScrubbing = false
        }
    }

    func setSpeed(_ newSpeed: Float) {
        speed = newSpeed
        // 权威值在 PlayerController：不同步过去会出现「栏里 1.5×、页面里 1×」
        config.onSetSpeed(newSpeed)
        if let player {
            player.biliDefaultRate = newSpeed
            if player.timeControlStatus == .playing {
                player.rate = newSpeed
            }
        }
        pokeActivity()
    }

    func toggleDanmaku() {
        config.onToggleDanmaku()
        danmakuEnabled.toggle()
        pokeActivity()
    }

    func selectQuality(_ quality: PlayerController.Quality) {
        config.onSelectQuality(quality)
        pokeActivity()
    }

    func toggleFullscreen() {
        onToggleFullscreen()
        pokeActivity()
    }

    func togglePictureInPicture() {
        onTogglePictureInPicture()
        pokeActivity()
    }

    /// 全屏里的方向锁：动作交给宿主（真正钉方向的是全屏容器），这里只刷按钮状态
    /// 宿主把画中画的真实状态同步进来（KVO 与重建控制器时各调一次）
    func setPictureInPictureActive(_ active: Bool) {
        if isPictureInPictureActive != active { isPictureInPictureActive = active }
    }

    // MARK: 动作转发（覆盖层只调这些，不直接持有 config）

    func undoSponsorAction() { config.onSponsorUndo() }
    func dismissSponsorNotice() { config.onSponsorDismiss() }
    func beginHoldFastForward() {
        isFastForwarding = true
        config.onBeginHoldFastForward()
        // 刻意**不**调 `pokeActivity()`：长按加速是纯手势操作，用户没要求看控制栏，
        // 唤出来会盖住画面、和顶部的「2 倍速播放中」提示打架。`hideIfIdle` 已经
        // 把 `isFastForwarding` 列为不收栏的理由，所以栏原本的状态（收着/开着）
        // 在按住期间会原样保持，松开后照常计时。
    }

    func endHoldFastForward() {
        isFastForwarding = false
        config.onEndHoldFastForward()
        // 同上：不因为松手而唤栏。松开只是结束手势，不代表用户想操作控制栏。
    }
}

// MARK: - 控制层 UI

/// iOS 播放控制层。
///
/// 结构：底部两排（抬高的进度排：两端时间码与空降标记一整行；功能排：播放/暂停 ·
/// 弹幕开关 · 弹幕设置 · 倍速 · 画质 · AirPlay · 画中画 · 全屏）。画面中间不放任何
/// 按钮，缓冲时只有一个转圈，长按画面时顶部中央给出「2 倍速播放中」提示。
///
/// 浮层卡片（倍速 / 画质 / 弹幕设置）全部走系统 `Menu` 呈现：材质、定位、
/// 弹性动画都由系统负责（iOS 26 上就是真液态玻璃），我们只提供内容。
/// 这样才不会出现「自己画的卡片永远差一点意思」的问题。
///
/// 外观强制深色：这条栏始终叠在视频画面上，浅色模式下系统给的黑色图标
/// 在全屏黑底里会整条隐形（此前 iOS 自绘栏就是这么“消失”的）。
struct IOSPlayerControlOverlay: View {
    @ObservedObject var model: IOSPlayerBarModel

    /// 本视图自己的坐标系名：栏顶边按它上报
    static let coordinateSpace = "iosPlayerOverlay"

    /// 长按倍速提示距画面顶边的距离。贴顶会挤进状态栏/刘海，且在全屏黑底上
    /// 看着像黏在屏幕边框上；这个值让它在页内与全屏都落在舒服的位置。
    static let fastForwardHintTopInset: CGFloat = 44

    var body: some View {
        GeometryReader { proxy in
        let safeTop = model.isFullscreen ? max(proxy.safeAreaInsets.top, 12) : 0
        let safeBottom = model.isFullscreen ? max(proxy.safeAreaInsets.bottom, 12) : 0
        let safeLeading = model.isFullscreen ? max(proxy.safeAreaInsets.leading, 12) : 0
        let safeTrailing = model.isFullscreen ? max(proxy.safeAreaInsets.trailing, 12) : 0
        ZStack {
            // 画面底部 CC 外挂字幕层：控制栏出现时自动轻柔上抬避让
            SubtitleCaptionOverlay(text: model.activeSubtitleText,
                                   isFullscreen: model.isFullscreen,
                                   isBarShown: model.isBarShown && !model.isLocked)

            // 左上角在线人数：常驻读数，不随栏收起（锁屏时隐藏）
            if !model.isLocked {
                topBadge(safeTop: safeTop, safeLeading: safeLeading)
            }

            // 控制栏：点画面收起时整条淡出；画面进浮窗或全屏锁屏期间一并让位。
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                bottomCluster(safeBottom: safeBottom, safeLeading: safeLeading, safeTrailing: safeTrailing)
            }
            .opacity(model.isBarShown && !model.isLocked ? 1 : 0)
            .animation(.easeOut(duration: 0.18), value: model.isBarShown)
            .animation(.easeOut(duration: 0.18), value: model.isLocked)
            .allowsHitTesting(model.isBarShown && !model.isLocked)

            // 空降助手提示卡独立于控制栏透明度门控：用户手动收起控制栏时仍可看到并点击「回退」
            if let notice = model.sponsorNotice, !model.isLocked, !model.isPictureInPictureActive {
                VStack {
                    Spacer(minLength: 0)
                    HStack {
                        Spacer(minLength: 0)
                        SponsorNoticeCard(notice: notice,
                                          onUndo: { model.undoSponsorAction() },
                                          onDismiss: { model.dismissSponsorNotice() })
                    }
                    .frame(maxWidth: model.isFullscreen ? 760 : .infinity)
                    .padding(.leading, model.isFullscreen ? max(safeLeading, 16) : 12)
                    .padding(.trailing, model.isFullscreen ? max(safeTrailing, 16) : 12)
                    .padding(.bottom, (model.isBarShown ? 88 : 14) + (model.isFullscreen ? max(safeBottom, 12) : 4))
                }
                .animation(.snappy(duration: 0.2), value: model.isBarShown)
            }

            // 全屏锁屏按钮：左侧居中，锁屏后点按画面只显这一颗解锁按钮
            if model.isFullscreen {
                HStack {
                    Button {
                        model.toggleLock()
                    } label: {
                        Image(systemName: model.isLocked ? "lock.fill" : "lock.open")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .glassCard(cornerRadius: 22)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(model.isLocked ? "解锁屏幕" : "锁定屏幕")
                    .sensoryFeedback(.impact(weight: .medium), trigger: model.isLocked)
                    .padding(.leading, max(safeLeading, 16))
                    Spacer()
                }
                .opacity(model.isBarShown ? 1 : 0)
                .animation(.easeOut(duration: 0.18), value: model.isBarShown)
                .allowsHitTesting(model.isBarShown)
            }

            // 长按 2 倍速：画面中上方的提示
            VStack {
                fastForwardHint
                    .padding(.top, max(Self.fastForwardHintTopInset, safeTop + 12))
                    .opacity(model.isFastForwarding ? 1 : 0)
                    .scaleEffect(model.isFastForwarding ? 1 : 0.85)
                    .animation(.spring(response: 0.24, dampingFraction: 0.75),
                               value: model.isFastForwarding)
                Spacer()
            }

            // 手势实时 HUD（横向快进/亮度/音量/提示）
            if let hud = model.gestureHUD {
                gestureHUDView(hud)
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
                    .allowsHitTesting(false)
            }

            // 缓冲指示：不是播放按钮，也不带快进快退
            if model.isBuffering && !model.isScrubbing && model.gestureHUD == nil {
                ProgressView()
                    .tint(.white)
                    .controlSize(.large)
                    .allowsHitTesting(false)
            }
        }
        .animation(.easeOut(duration: 0.15), value: model.gestureHUD)
        .environment(\.colorScheme, .dark)
        // 坐标系挂在 GeometryReader 上，栏顶边按它上报
        .coordinateSpace(name: Self.coordinateSpace)
        .onAppear { installCardHooks() }
        }
        // GeometryReader 必须显式铺满，否则它会按子视图理想尺寸收缩
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 把「弹卡/收卡」的真实实现接到模型上。
    /// 使用 `[weak model]` 静态转发，避免捕获含 `@ObservedObject var model` 的 `self` 造成循环引用。
    private func installCardHooks() {
        model.presentCard = { [weak model] panel in
            guard let model else { return }
            Self.presentCard(panel, for: model)
        }
        model.dismissCard = { [weak model] in
            IOSNativeCardPresenter.shared.dismissNow()
            model?.closeCard()
        }
    }

    /// 弹一张卡：查锚点 → 交给系统 popover
    private func presentCard(_ panel: IOSPlayerBarModel.BarPanel) {
        Self.presentCard(panel, for: model)
    }

    private static func presentCard(_ panel: IOSPlayerBarModel.BarPanel, for model: IOSPlayerBarModel) {
        let box: IOSCardAnchorBox
        if let existing = model.cardAnchors[panel] {
            box = existing
        } else {
            let created = IOSCardAnchorBox()
            model.cardAnchors[panel] = created
            box = created
        }
        guard let anchor = box.view else { return }
        model.openCard(panel)
        switch panel {
        case .danmakuSettings:
            IOSNativeCardPresenter.shared.present(
                IOSDanmakuSettingsPanel(isFullscreen: model.isFullscreen),
                sourceView: anchor,
                maxSize: Self.settingsCardMaxSize,
                onDismissed: { [weak model] in model?.closeCard() })
        case .speed:
            IOSNativeCardPresenter.shared.present(
                Self.choiceList(options: PlayerController.speedOptions.map { value in
                    (label: PlayerController.speedText(value),
                     selected: abs(model.speed - value) < 0.01,
                     action: { [weak model] in model?.setSpeed(value) })
                }, onSelectComplete: { [weak model] in
                    IOSNativeCardPresenter.shared.dismissNow()
                    model?.closeCard()
                }),
                sourceView: anchor,
                maxSize: Self.choiceCardMaxSize,
                onDismissed: { [weak model] in model?.closeCard() })
        case .quality:
            IOSNativeCardPresenter.shared.present(
                Self.choiceList(options: model.qualities.map { quality in
                    (label: quality.name,
                     selected: quality.id == model.currentQualityId,
                     action: { [weak model] in model?.selectQuality(quality) })
                }, onSelectComplete: { [weak model] in
                    IOSNativeCardPresenter.shared.dismissNow()
                    model?.closeCard()
                }),
                sourceView: anchor,
                maxSize: Self.choiceCardMaxSize,
                onDismissed: { [weak model] in model?.closeCard() })
        case .subtitle:
            var options: [(label: String, selected: Bool, action: () -> Void)] = [
                (label: "关闭字幕",
                 selected: model.currentSubtitleId == nil,
                 action: { [weak model] in model?.selectSubtitle(nil) })
            ]
            for track in model.subtitles {
                options.append((
                    label: track.lanDoc,
                    selected: model.currentSubtitleId == track.id,
                    action: { [weak model] in model?.selectSubtitle(track) }
                ))
            }
            IOSNativeCardPresenter.shared.present(
                Self.choiceList(options: options, onSelectComplete: { [weak model] in
                    IOSNativeCardPresenter.shared.dismissNow()
                    model?.closeCard()
                }),
                sourceView: anchor,
                maxSize: Self.choiceCardMaxSize,
                onDismissed: { [weak model] in model?.closeCard() })
        }
    }

    // MARK: 长按 2 倍速提示

    /// 顶部中央的「2 倍速播放中」胶囊：系统玻璃材质，与卡片同一套观感。
    private var fastForwardHint: some View {
        HStack(spacing: 6) {
            Image(systemName: "forward.fill")
                .font(.system(size: 13, weight: .semibold))
            Text("2 倍速播放中")
                .font(.subheadline.weight(.semibold))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .glassCard(cornerRadius: 16)
        .allowsHitTesting(false)
        .accessibilityHidden(!model.isFastForwarding)
    }

    // MARK: 手势 HUD

    @ViewBuilder
    private func gestureHUDView(_ hud: IOSPlayerBarModel.GestureHUD) -> some View {
        switch hud {
        case .scrub(let target, let duration, let delta):
            VStack(spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: delta >= 0 ? "goforward" : "gobackward")
                        .font(.system(size: 14, weight: .semibold))
                    Text("\(Formatters.duration(Int(target))) / \(Formatters.duration(Int(duration)))")
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                }
                let sign = delta >= 0 ? "+" : "-"
                Text("\(sign)\(Int(abs(delta)))s")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.78))
                    .monospacedDigit()
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .glassCard(cornerRadius: 16)

        case .brightness(let level):
            meterHUD(symbol: level > 0.5 ? "sun.max.fill" : "sun.min.fill", value: level)

        case .volume(let level):
            let symbol = level <= 0.01 ? "speaker.slash.fill" : (level < 0.5 ? "speaker.wave.1.fill" : "speaker.wave.3.fill")
            meterHUD(symbol: symbol, value: level)

        case .toast(let text, let symbol):
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .semibold))
                Text(text)
                    .font(.subheadline.weight(.semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassCard(cornerRadius: 16)
        }
    }

    private func meterHUD(symbol: String, value: Double) -> some View {
        let clamped = min(max(value, 0), 1)
        return HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 20)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(.white.opacity(0.25))
                    Capsule()
                        .fill(.white)
                        .frame(width: geo.size.width * clamped)
                }
            }
            .frame(width: 96, height: 5)
            Text("\(Int((clamped * 100).rounded()))%")
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .frame(width: 34, alignment: .trailing)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .glassCard(cornerRadius: 16)
    }

    // MARK: 左上角在线人数

    @ViewBuilder
    private func topBadge(safeTop: CGFloat, safeLeading: CGFloat) -> some View {
        if let text = model.onlineText {
            VStack {
                HStack {
                    PlayerOnlineBadge(text: text)
                        .padding(.leading, max(safeLeading, 12))
                        .padding(.top, max(safeTop, 10))
                    Spacer()
                }
                Spacer()
            }
            .opacity(model.isBarShown ? 1 : 0)
            .animation(.easeOut(duration: 0.18), value: model.isBarShown)
            // 徽标只是读数，不吃点击
            .allowsHitTesting(false)
        }
    }

    // MARK: 底部：统一液态玻璃悬浮控制栏（非全屏与全屏 100% 一致）

    private func bottomCluster(safeBottom: CGFloat, safeLeading: CGFloat, safeTrailing: CGFloat) -> some View {
        let cornerRadius: CGFloat = model.isFullscreen ? 20 : 16
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return VStack(spacing: 4) {
            if model.showTimeline {
                progressRow
            } else {
                liveRow
            }
            functionRow
        }
        .padding(.horizontal, model.isFullscreen ? 14 : 12)
        .padding(.top, 8)
        .padding(.bottom, 6)
        .frame(maxWidth: model.isFullscreen ? 760 : .infinity)
        .background {
            shape
                .fill(.black.opacity(0.40))
                .biliGlass(shape)
                .overlay {
                    shape
                        .strokeBorder(.white.opacity(0.16), lineWidth: 0.75)
                }
                .allowsHitTesting(false)
        }
        .padding(.leading, model.isFullscreen ? max(safeLeading, 16) : 8)
        .padding(.trailing, model.isFullscreen ? max(safeTrailing, 16) : 8)
        .padding(.bottom, model.isFullscreen ? max(safeBottom, 12) : 8)
        .frame(maxWidth: .infinity)
        // 把栏的顶边量给播放器：画面上的「点按切栏」「长按 2 倍速」要据此排除栏内触摸。
        .background(
            GeometryReader { proxy in
                Color.clear
                    .preference(key: BarTopKey.self,
                                value: proxy.frame(in: .named(Self.coordinateSpace)).minY)
            }
        )
        .onPreferenceChange(BarTopKey.self) {
            model.barTop = $0 == .greatestFiniteMagnitude ? 0 : $0
        }
    }

    // MARK: 进度排

    /// 时间码最小宽度：常规 `12:34` 不抖动，超长 `1:23:45` 自动撑开且不折行。
    private static let timeFieldWidth: CGFloat = 44

    private var progressRow: some View {
        HStack(alignment: .center, spacing: 8) {
            Text(Formatters.duration(Int(model.displayPosition)))
                .font(.caption.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(.white)
                .lineLimit(1)
                .fixedSize()
                .frame(minWidth: Self.timeFieldWidth, alignment: .leading)

            IOSCompactScrubber(
                value: model.displayPosition,
                duration: max(model.duration, 1),
                markers: model.sponsorMarkers,
                chapters: model.chapters,
                heatmap: model.danmakuHeatmap,
                onBegin: { model.beginScrub() },
                onChange: { model.updateScrub($0) },
                onEnd: { model.endScrub() }
            )

            Text(Formatters.duration(Int(model.duration)))
                .font(.caption.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.72))
                .lineLimit(1)
                .fixedSize()
                .frame(minWidth: Self.timeFieldWidth, alignment: .trailing)
        }
        .frame(height: 22)
        // 拖动进度条时不要把触摸漏给画面（否则会同时触发点按收起控制栏）
        .contentShape(Rectangle())
    }

    private var liveRow: some View {
        HStack(spacing: 5) {
            Circle().fill(.red).frame(width: 6, height: 6)
            Text("直播")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
            Spacer()
        }
        .padding(.horizontal, 4)
    }

    // MARK: 功能排

    /// 诊断：把功能排的实际计算值写进 Documents（仅 DEBUG + `-barDiag`）。
    private func writeBarDiagnostics(available: CGFloat, width: CGFloat, spacing: CGFloat) {
        #if DEBUG
        guard ProcessInfo.processInfo.arguments.contains("-barDiag") else { return }
        let total = CGFloat(functionControlCount) * width
            + CGFloat(max(functionControlCount - 1, 0)) * spacing
            + BarMetrics.groupGap
        let report = """
        measuredAvailable=\(available)    <- 本排真实可用宽度
        controlCount=\(functionControlCount)
        hitWidth=\(width)
        spacing=\(spacing)
        totalWithGap=\(total)
        fits=\(total <= available + 0.5)
        danmaku=\(model.hasDanmakuToggle) speed=\(model.showsSpeedControl) qualities=\(model.qualities.count) pip=\(model.supportsPictureInPicture)
        """
        guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        try? report.write(to: dir.appendingPathComponent("bar_diag.txt"), atomically: true, encoding: .utf8)
        #endif
    }

    /// 功能排的控件个数（决定每个按钮能分到多宽）。
    ///
    /// 必须与实际渲染的分支**完全一致**：多算会导致按钮被压得过窄，少算会溢出。
    /// 所以这里逐项复刻下面 `functionRow` 的 if 条件。
    private var functionControlCount: Int {
        var count = 1                                  // 播放/暂停
        if model.hasDanmakuToggle { count += 2 }       // 弹幕开关 + 弹幕设置
        if !model.subtitles.isEmpty { count += 1 }     // CC 外挂字幕
        if model.showsSpeedControl { count += 1 }      // 倍速
        // 画质槽位**常驻**（即使清晰度列表还没回来）。
        //
        // 它是功能排里唯一一个「加载完成后才可能多出来」的控件：播放地址返回前
        // `qualities` 为空，若此时不画这个按钮，控件数就是 7 —— 加载完成后变 8，
        // 自适应宽度从 45.7pt 缩到 39.5pt，整排按钮重新分布，
        // 用户看到的就是「暂停等图标的左右位置跳一下」。常驻后数量恒为 8。
        count += 1                                     // 画质
        count += 1                                     // AirPlay
        if model.supportsPictureInPicture { count += 1 }
        count += 1                                     // 全屏
        return count
    }

    /// 功能排：播放 / 弹幕 / 设置 / 倍速 / 画质 / AirPlay / 画中画 / 全屏。
    ///
    /// **宽度用 `GeometryReader` 实测，不靠屏幕宽度估算**。
    ///
    /// 早先按「屏幕宽 - 内边距」推算可用宽度，还漏算了中间 `Spacer` 的固定占位，
    /// 算出来的总宽比容器大十几 pt —— 两端按钮于是被父容器/屏幕裁掉，
    /// 用户看到的就是「控制栏左右两侧被挡住、按钮只剩一半」。
    /// 实测可用宽度是唯一可靠的做法：`GeometryReader` 拿到的就是本排真正能用的宽度。
    private var functionRow: some View {
        GeometryReader { proxy in
            // 本排实际可用宽度（已扣掉外层内边距）
            let available = proxy.size.width
            let width = BarMetrics.hitWidth(count: functionControlCount, available: available)
            let spacing = BarMetrics.effectiveSpacing(count: functionControlCount, available: available)
            let _ = writeBarDiagnostics(available: available, width: width, spacing: spacing)
        HStack(spacing: spacing) {
            Button {
                model.togglePlay()
            } label: {
                barIcon(model.isPlaying ? "pause.fill" : "play.fill", width: width, prominent: true)
            }
            .accessibilityLabel(model.isPlaying ? "暂停" : "播放")

            if model.hasDanmakuToggle {
                Button {
                    model.toggleDanmaku()
                } label: {
                    barIcon(model.danmakuEnabled ? "text.bubble.fill" : "text.bubble",
                            dimmed: !model.danmakuEnabled,
                            width: width)
                }
                .accessibilityLabel(model.danmakuEnabled ? "关闭弹幕" : "开启弹幕")

                // 弹幕设置：原生 popover 卡片。尺寸由内容决定，这里只给上限
                cardButton(.danmakuSettings,
                           maxSize: Self.settingsCardMaxSize,
                           label: { barIcon("slider.horizontal.3",
                                            selected: model.presentedPanel == .danmakuSettings,
                                            width: width) },
                           accessibility: "弹幕设置") {
                    IOSDanmakuSettingsPanel(isFullscreen: model.isFullscreen)
                }
            }

            Spacer(minLength: 6)

            if !model.subtitles.isEmpty {
                let subtitleActive = model.currentSubtitleId != nil
                cardButton(.subtitle,
                           maxSize: Self.choiceCardMaxSize,
                           label: { barIcon(subtitleActive ? "captions.bubble.fill" : "captions.bubble",
                                            selected: model.presentedPanel == .subtitle,
                                            dimmed: !subtitleActive,
                                            width: width) },
                           accessibility: "字幕") {
                    var options: [(label: String, selected: Bool, action: () -> Void)] = [
                        (label: "关闭字幕",
                         selected: model.currentSubtitleId == nil,
                         action: { model.selectSubtitle(nil) })
                    ]
                    for track in model.subtitles {
                        options.append((
                            label: track.lanDoc,
                            selected: model.currentSubtitleId == track.id,
                            action: { model.selectSubtitle(track) }
                        ))
                    }
                    return Self.choiceList(options: options, onSelectComplete: {
                        IOSNativeCardPresenter.shared.dismissNow()
                        model.closeCard()
                    })
                }
            }

            if model.showsSpeedControl {
                // 倍速：原生 popover 卡片（非 1x 时高亮强调色，一眼可知当前在倍速播放）
                let isCustomSpeed = abs(model.speed - 1.0) > 0.01
                cardButton(.speed,
                           maxSize: Self.choiceCardMaxSize,
                           label: { barText(PlayerController.speedText(model.speed),
                                            selected: model.presentedPanel == .speed,
                                            accented: isCustomSpeed,
                                            width: width) },
                           accessibility: "播放速度") {
                    Self.choiceList(options: PlayerController.speedOptions.map { value in
                        (label: PlayerController.speedText(value),
                         selected: abs(model.speed - value) < 0.01,
                         action: { model.setSpeed(value) })
                    }, onSelectComplete: {
                        IOSNativeCardPresenter.shared.dismissNow()
                        model.closeCard()
                    })
                }
            }

            // 画质：**始终占位**（见 `functionControlCount` 的说明）。
            // 清晰度还没拿到时显示「画质」并禁止点击，但**位置与宽度不变**，
            // 于是加载完成后按钮不会移位。
            cardButton(.quality,
                       maxSize: Self.choiceCardMaxSize,
                       label: { barText(model.qualities.isEmpty
                                        ? "画质"
                                        : shortQualityName(model.currentQualityName ?? "画质"),
                                        selected: model.presentedPanel == .quality,
                                        width: width) },
                       accessibility: "画质") {
                Self.choiceList(options: model.qualities.map { quality in
                    (label: quality.name,
                     selected: quality.id == model.currentQualityId,
                     action: { model.selectQuality(quality) })
                }, onSelectComplete: {
                    IOSNativeCardPresenter.shared.dismissNow()
                    model.closeCard()
                })
            }
            .disabled(model.qualities.isEmpty)

            // AirPlay：系统路由选择器，原生入口 + 原生面板，投屏中自己高亮
            RoutePickerButton()
                .frame(width: width, height: BarMetrics.hitHeight)

            if model.supportsPictureInPicture {
                Button {
                    model.togglePictureInPicture()
                } label: {
                    barIcon(model.isPictureInPictureActive ? "pip.exit" : "pip.enter", width: width)
                }
                .accessibilityLabel(model.isPictureInPictureActive ? "退出画中画" : "画中画")
            }

            // 全屏按钮留在栏里，但它只做一件事：让 AVKit 自己去转场
            // （`model.toggleFullscreen()` → PlayerKitBridge → AVKit 的转场入口）。
            // 不能省：`showsPlaybackControls = false` 之后 AVKit 在页内与全屏里
            // 都不画自己那颗按钮，少了它就再没有进/出全屏的入口。
            // 方向锁不放：旋转与方向锁定都归 AVKit 的全屏容器管，我们插手就是
            // 回到「自己驱动动画」那条老路。
            Button {
                model.toggleFullscreen()
            } label: {
                barIcon(model.isFullscreen
                        ? "arrow.down.right.and.arrow.up.left"
                        : "arrow.up.left.and.arrow.down.right", width: width)
            }
            .accessibilityLabel(model.isFullscreen ? "退出全屏" : "全屏")

        }
        .buttonStyle(.plain)
        .frame(width: available, alignment: .center)
        }
        // GeometryReader 没有内在高度：必须显式给高度，否则会塌成 0
        .frame(height: BarMetrics.hitHeight)
    }

    /// 「1080P 高码率」「高清 720P」这类长文案在栏里只留分辨率档位，完整名字在卡片里看。
    ///
    /// 分辨率不一定在开头（B 站的描述会把「高清」放在前面），所以扫整串找第一个
    /// `\d{3,4}P`；找不到就退回原串，交给 `barText` 的单行约束收着。
    private func shortQualityName(_ name: String) -> String {
        let scanned = name.filter { !$0.isWhitespace }
        guard let range = scanned.range(of: #"\d{3,4}P"#, options: .regularExpression) else {
            return name
        }
        return String(scanned[range])
    }

    // MARK: 按钮样式

    /// 栏内控件的尺寸。
    ///
    /// **宽度必须按可用空间自适应**：功能排最多有 9 个控件（播放/弹幕/设置/倍速/
    /// 画质/AirPlay/画中画/全屏），若每个都固定 44pt（系统最小可点尺寸），
    /// 总宽 = 9×44 + 8×6 = 444pt，而 iPhone 最宽的机型可用宽也只有 416pt——
    /// 每一台都会溢出，表现为控制栏左右被屏幕裁掉（XR 上溢出 54pt，
    /// 图上就是「全屏按钮被切掉一半」）。
    ///
    /// 这里按可用宽度算出单按钮宽度：能放下就保持 44pt（手感最好），
    /// 放不下就等比收窄，但**不低于 30pt**（再小就难以点中了）。
    private enum BarMetrics {
        /// 紧凑理想宽度：保持舒适触控又不过度拉宽控制栏
        static let idealHitWidth: CGFloat = 40
        /// 可压缩下限：低于这个值手指很难点准，宁可再缩字号
        static let minHitWidth: CGFloat = 28
        static let hitHeight: CGFloat = 36
        static let iconSize: CGFloat = 16
        static let prominentIconSize: CGFloat = 18
        static let textSize: CGFloat = 12.5
        /// 按钮之间的间距
        static let spacing: CGFloat = 4
        /// 左右两组按钮之间那道 `Spacer` 的最小宽度。
        static let groupGap: CGFloat = 6

        static func hitWidth(count: Int, available: CGFloat) -> CGFloat {
            guard count > 0 else { return idealHitWidth }
            let usable = available - groupGap
            let idealGaps = CGFloat(count - 1) * spacing
            let ideal = (usable - idealGaps) / CGFloat(count)
            if ideal >= minHitWidth {
                return min(idealHitWidth, ideal)
            }
            let tightGaps = CGFloat(count - 1) * 2
            let tight = (usable - tightGaps) / CGFloat(count)
            return min(idealHitWidth, max(26, tight))
        }

        static func effectiveSpacing(count: Int, available: CGFloat) -> CGFloat {
            guard count > 0 else { return spacing }
            let usable = available - groupGap
            let ideal = (usable - CGFloat(count - 1) * spacing) / CGFloat(count)
            return ideal >= minHitWidth ? spacing : 2
        }
    }

    private func barIcon(_ systemName: String,
                         selected: Bool = false,
                         dimmed: Bool = false,
                         width: CGFloat,
                         prominent: Bool = false) -> some View {
        Image(systemName: systemName)
            .font(.system(size: prominent ? BarMetrics.prominentIconSize : BarMetrics.iconSize,
                          weight: prominent ? .semibold : .medium))
            .foregroundStyle(dimmed ? .white.opacity(0.48) : .white)
            .contentTransition(.symbolEffect(.replace))
            .frame(width: width, height: BarMetrics.hitHeight)
            .background(panelSelection(selected))
            .contentShape(Rectangle())
    }

    private func barText(_ text: String,
                         selected: Bool = false,
                         accented: Bool = false,
                         width: CGFloat) -> some View {
        Text(text)
            .font(.system(size: BarMetrics.textSize, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(accented ? Color.accentColor : .white)
            .lineLimit(1)
            .minimumScaleFactor(0.60)
            .padding(.horizontal, 4)
            .frame(width: width, height: 26)
            .background {
                Capsule(style: .continuous)
                    .fill(selected ? .white.opacity(0.24) : (accented ? Color.accentColor.opacity(0.22) : .white.opacity(0.11)))
            }
            .frame(width: width, height: BarMetrics.hitHeight)
            .contentShape(Rectangle())
    }

    /// 面板开着时给对应图标按钮一点柔和高亮胶囊底色
    @ViewBuilder
    private func panelSelection(_ selected: Bool) -> some View {
        if selected {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(.white.opacity(0.20))
        }
    }

    // MARK: 原生卡片（系统 popover）

    /// 每颗按钮一个锚点盒子（存在模型上，见 `IOSPlayerBarModel.cardAnchors`）：
    /// SwiftUI 的按钮没有自己的 UIView，靠 `IOSCardAnchor` 在按钮里垫一个真实
    /// 视图，popover 才知道箭头指哪。
    private func anchorBox(for panel: IOSPlayerBarModel.BarPanel) -> IOSCardAnchorBox {
        if let existing = model.cardAnchors[panel] { return existing }
        let box = IOSCardAnchorBox()
        model.cardAnchors[panel] = box
        return box
    }

    /// 一颗「按下弹出系统卡片」的栏内按钮。
    ///
    /// 呈现、定位、材质、箭头、点外面自动收起全部交给系统的 popover；
    /// 我们只给内容，并记住「哪一张开着」（按钮高亮 + 卡片开着时不许自动收栏）。
    /// 为什么不是 `Menu`：`Menu` 在 iOS 上把内容转成 `UIMenu`，只保证可选项能点，
    /// 弹幕设置卡里的滑杆/开关放进去根本不响应；而且这个 SDK 的 `Menu`
    /// 连 `isExpanded` 绑定都没有，卡片开没开都问不到。
    private func cardButton<Label: View, Content: View>(
        _ panel: IOSPlayerBarModel.BarPanel,
        maxSize: CGSize,
        label: () -> Label,
        accessibility: String,
        @ViewBuilder content: @escaping () -> Content) -> some View {
        let box = anchorBox(for: panel)
        return Button {
            toggleCard(panel, box: box, maxSize: maxSize, content: content())
        } label: {
            label()
                .background(IOSCardAnchor(box: box).frame(maxWidth: .infinity, maxHeight: .infinity))
        }
        .accessibilityLabel(accessibility)
    }

    /// 开/收一张卡。已开着的那张再点一次是「收起」，点别的按钮直接换卡。
    private func toggleCard<Content: View>(_ panel: IOSPlayerBarModel.BarPanel,
                                           box: IOSCardAnchorBox,
                                           maxSize: CGSize,
                                           content: Content) {
        if model.presentedPanel == panel {
            model.closeCard()
            IOSNativeCardPresenter.shared.dismissNow()
            return
        }
        guard let anchor = box.view else {
            // 锚点还没建出来（首帧）：至少别把状态卡在「开着」
            model.openCard(panel)
            model.closeCard()
            return
        }
        model.openCard(panel)
        IOSNativeCardPresenter.shared.present(
            // 卡片内容被系统收走时（点外面/选完），把模型状态同步回来
            content,
            sourceView: anchor,
            maxSize: maxSize,
            onDismissed: { model.closeCard() }
        )
    }

    /// 卡片尺寸上限。
    ///
    /// 只是「不许超过」的框：真实尺寸由内容自己算（见 `IOSNativeCardPresenter`）。
    /// 选项卡给得宽松些（宽度按最长档位名，最高按屏高一半），
    /// 弹幕设置卡要容纳滑杆+两组分段+胶囊，给得高一点，超了卡内滚。
    private static let choiceCardMaxSize = CGSize(width: 260, height: 380)
    private static let settingsCardMaxSize = CGSize(width: 340, height: 460)

    /// 竖排选项列表：当前项打勾，点谁选谁并立刻收卡。
    ///
    /// **不写死宽高**：宽度按最长那行文字撑开（`.fixedSize` 让每行按自身内容排版，
    /// 外层再取最宽的一行），高度按行数自然堆叠。写死尺寸正是「三张卡一样大、
    /// 内容少的满屏空白」的来源——卡片尺寸现在由内容决定（见 `IOSNativeCardPresenter`）。
    private static func choiceList(
        options: [(label: String, selected: Bool, action: () -> Void)],
        onSelectComplete: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                Button {
                    option.action()
                    onSelectComplete()
                } label: {
                    HStack(spacing: 10) {
                        Text(option.label)
                            .font(.subheadline.weight(option.selected ? .semibold : .regular))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        // 打勾列固定宽度：没有勾的行也占位，否则整卡宽度会随
                        // 「当前项在第几行」抖动（这一行有勾、那一行没勾）
                        Image(systemName: "checkmark")
                            .font(.system(size: 12, weight: .semibold))
                            .opacity(option.selected ? 1 : 0)
                    }
                    // 行内边距也是点击区：给足，文字才不会贴着卡片边缘
                    .padding(.horizontal, 16)
                    .frame(height: 44)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        // 上下留白**不对称**是有意的：popover 的箭头在下方，卡片下沿比上沿更贴近
        // 视觉重心，底部留白要给得比顶部多，否则最后一行看着像贴在卡片边上
        // （实测顶部 8 / 底部 8 时，末行「流畅 360P」几乎压到下沿）。
        .padding(.top, 8)
        .padding(.bottom, 14)
        // 宽度跟着最长的一行文字走，最少留出能看的样子
        .fixedSize(horizontal: true, vertical: false)
    }
}

// MARK: - 液态玻璃卡

extension View {
    /// 播放控制层统一的浮层卡片外观：深色底 + 系统液态玻璃。
    ///
    /// 与 macOS 控制栏同一套材质（`PlayerControlBar` 里也是 fill + `glassEffect`），
    /// 两个平台看起来是同一种东西。先铺一层深色实底再叠玻璃：玻璃单独用会把
    /// 底下明亮的视频洗成一片发白的糊，文字读不清。
    func glassCard(cornerRadius: CGFloat = 14) -> some View {
        background {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(.black.opacity(0.45))
                // 新系统叠液态玻璃；旧系统这块深色实底 + 描边已经是「压在画面上
                // 仍能读清文字」的等价观感（见 `biliGlass` 的分档说明）。
                .biliGlass(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(.white.opacity(0.12), lineWidth: 1)
                }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

// MARK: - 栏顶边测量

/// 只用来把「栏顶边 y」从布局里带出来。
///
/// 默认值必须是 +inf 而不是 0：reduce 取 min，从 0 起步会把真实值一路压成 0
/// ——之前正是这个 bug 让 `barTop` 恒为 0，卡片底边钳不住、栏内触摸也没被排除。
/// 0 同时是「还没量过」的哨兵值（消费方都以 `barTop > 0` 判断）。
private struct BarTopKey: PreferenceKey {
    static let defaultValue: CGFloat = .greatestFiniteMagnitude
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = min(value, nextValue())
    }
}

// MARK: - AirPlay 入口

/// `AVRoutePickerView` 的 SwiftUI 承载：系统自带的投屏按钮与路由面板。
///
/// 只用系统按钮、不自己拼 `AVExternalDevice` 列表，是为了白拿「投屏中变蓝、
/// 设备列表自动刷新、正在播放的播放器自动交接」这三件事。
/// `prioritizesVideoDevices` 让它显示电视图标并把视频设备排在最前。
private struct RoutePickerButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.activeTintColor = .systemBlue
        picker.tintColor = .white
        picker.prioritizesVideoDevices = true
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

// MARK: - 紧凑液态玻璃进度条（Apple TV / Safari iOS 26 范式）

/// 纤细高质感视频进度条：平时 4pt 胶囊轨道最大化让出画面，按下/拖动时丝滑膨胀至 7pt 并浮现白点滑块、
/// 高能弹幕密度波形与当前章节标题，支持点按任意位置直达与拖动随拉随放，内嵌 SponsorBlock 空降色块与章节刻度。
private struct IOSCompactScrubber: View {
    let value: Double
    let duration: Double
    let markers: [SponsorMarker]
    let chapters: [VideoChapter]
    let heatmap: [CGFloat]
    let onBegin: () -> Void
    let onChange: (Double) -> Void
    let onEnd: () -> Void

    @State private var isDragging = false

    private var progress: CGFloat {
        guard duration > 0 else { return 0 }
        return CGFloat(min(max(value / duration, 0), 1))
    }

    private var activeChapterTitle: String? {
        VideoMetaService.activeChapter(in: chapters, at: value)?.title
    }

    var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            let trackHeight: CGFloat = isDragging ? 7 : 4
            let thumbDiameter: CGFloat = isDragging ? 13 : 0
            let filledWidth = width * progress

            ZStack(alignment: .leading) {
                // 轨道底色 + 已播进度 + 内嵌空降色块 + 章节刻度（统一裁剪成圆角胶囊）
                ZStack(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(.white.opacity(0.24))

                    Capsule(style: .continuous)
                        .fill(.white)
                        .frame(width: max(filledWidth, 0))

                    if !markers.isEmpty && duration > 0 {
                        ForEach(markers) { marker in
                            let startFrac = min(max(marker.start / duration, 0), 1)
                            let lenFrac = min(max((marker.end - marker.start) / duration, 0), 1)
                            Rectangle()
                                .fill(Color(hex: marker.category.markerColorHex) ?? .accentColor)
                                .frame(width: max(2, width * CGFloat(lenFrac)), height: trackHeight)
                                .offset(x: width * CGFloat(startFrac))
                        }
                    }

                    // 视频章节分隔刻度点
                    if chapters.count > 1 && duration > 0 {
                        ForEach(chapters.dropFirst()) { chapter in
                            let frac = min(max(chapter.from / duration, 0), 1)
                            Rectangle()
                                .fill(.black.opacity(0.65))
                                .frame(width: 2, height: trackHeight)
                                .offset(x: width * CGFloat(frac))
                        }
                    }
                }
                .frame(height: trackHeight)
                .clipShape(Capsule(style: .continuous))

                // 拖动时浮现的圆形白点滑块
                if thumbDiameter > 0 {
                    Circle()
                        .fill(.white)
                        .frame(width: thumbDiameter, height: thumbDiameter)
                        .offset(x: min(max(filledWidth - thumbDiameter / 2, 0), max(width - thumbDiameter, 0)))
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // 拖动时在进度条上方优雅浮现：高能弹幕密度波形 + 当前章节标题
            .overlay(alignment: .top) {
                if isDragging && (!heatmap.isEmpty || activeChapterTitle != nil) {
                    VStack(spacing: 4) {
                        if let title = activeChapterTitle {
                            Text(title)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(.black.opacity(0.72), in: Capsule(style: .continuous))
                        }
                        if !heatmap.isEmpty {
                            DanmakuHeatmapWave(values: heatmap, progress: progress)
                                .frame(width: width, height: 22)
                        }
                    }
                    .offset(y: activeChapterTitle != nil ? -44 : -24)
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottom)))
                    .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        if !isDragging {
                            withAnimation(.snappy(duration: 0.16)) {
                                isDragging = true
                            }
                            onBegin()
                        }
                        let fraction = min(max(gesture.location.x / width, 0), 1)
                        onChange(Double(fraction) * duration)
                    }
                    .onEnded { gesture in
                        let fraction = min(max(gesture.location.x / width, 0), 1)
                        onChange(Double(fraction) * duration)
                        onEnd()
                        withAnimation(.snappy(duration: 0.20)) {
                            isDragging = false
                        }
                    }
            )
            .animation(.snappy(duration: 0.16), value: isDragging)
        }
        .frame(height: 22)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("播放进度")
        .accessibilityValue("\(Formatters.duration(Int(value))) / \(Formatters.duration(Int(duration)))")
        .accessibilityAdjustableAction { direction in
            let step = min(10, max(duration * 0.05, 5))
            onBegin()
            switch direction {
            case .increment:
                onChange(min(duration, value + step))
            case .decrement:
                onChange(max(0, value - step))
            @unknown default:
                break
            }
            onEnd()
        }
    }
}

#endif
