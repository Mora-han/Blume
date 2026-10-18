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

    var onTogglePlay: @MainActor () -> Void = {}
    var onSeek: @MainActor (Double) -> Void = { _ in }
    var onToggleDanmaku: @MainActor () -> Void = {}
    var onSelectQuality: @MainActor (PlayerController.Quality) -> Void = { _ in }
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

    // MARK: 从 AVPlayer 读出的状态
    @Published private(set) var position: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var isBuffering = false

    // MARK: 交互状态
    @Published private(set) var isScrubbing = false
    @Published private(set) var scrubPreview: Double?
    @Published private(set) var isBarVisible = true
    @Published private(set) var isFullscreen = false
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
        isPictureInPicturePossible || itemHasVideo || isPictureInPictureActive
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
    /// 控制栏该不该露出来：画面进浮窗后页内这块是空的，栏跟着让位；
    /// 全屏缩放动画期间也不画——栏是播放视图的子层，会被一起缩放成一小坨糊，
    /// 原生播放器同样是「先放大落定、再淡入控件」。
    var isBarShown: Bool {
        if ProcessInfo.processInfo.arguments.contains("-keepBar") && !isPictureInPictureActive {
            return true
        }
        return isBarVisible && !isPictureInPictureActive
    }

    // MARK: - 生命周期

    /// 绑定播放器并启动节拍；换 player 时重新绑（倍速偏好套用到新播放器）。
    func bind(player: AVPlayer?) {
        if self.player !== player {
            self.player = player
            player?.biliDefaultRate = speed
        }
        startTicking()
        refresh()
        pokeActivity()
    }

    /// 宿主每次 SwiftUI 更新时推入的配置。
    ///
    /// 只比对该看的：`position`/`duration` 这类每拍都变的量不在这里读，
    /// 免得整条栏每帧重算。
    func apply(_ config: IOSPlayerSurfaceConfig) {
        self.config = config
        isLive = config.isLive
        onlineText = config.onlineText
        if let enabled = config.danmakuEnabled {
            hasDanmakuToggle = true
            danmakuEnabled = enabled
        } else {
            hasDanmakuToggle = false
        }
        qualities = config.qualities
        currentQualityId = config.currentQualityId
        if abs(speed - config.speed) > 0.01 { speed = config.speed }
        if sponsorMarkers != config.sponsorMarkers { sponsorMarkers = config.sponsorMarkers }
        if sponsorNotice != config.sponsorNotice {
            sponsorNotice = config.sponsorNotice
            // 提示卡贴在栏上方，两者一起出现才看得见「回退」
            if sponsorNotice != nil { pokeActivity() }
        }
    }

    func setFullscreen(_ fullscreen: Bool) {
        isFullscreen = fullscreen
        pokeActivity()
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

    private func refresh() {
        guard let player else { return }
        let seconds = player.currentTime().seconds
        if seconds.isFinite, !isScrubbing {
            position = max(seconds, 0)
        }
        if let item = player.currentItem {
            let total = item.duration.seconds
            duration = (total.isFinite && total > 0) ? total : 0
        }
        // 每拍校准一次画中画状态：delegate/KVO 漏一次也不会把栏永久留在隐藏态
        if let provider = pictureInPictureActiveProvider {
            setPictureInPictureActive(provider())
        }
        // 有视频轨 = 这条流配得上画中画入口（纯音频流不该出现那颗按钮）
        let presentation = player.currentItem?.presentationSize ?? .zero
        let hasVideo = presentation.width > 1 && presentation.height > 1
        if hasVideo != itemHasVideo { itemHasVideo = hasVideo }
        isPlaying = player.timeControlStatus == .playing
        // 缓冲中：等数据、且确实没在推进，才画转圈（暂停不算）
        isBuffering = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
            && player.currentItem?.isPlaybackBufferEmpty == true
        // 这里刻意**不**再「暂停就把栏钉住」：那样用户点画面收起栏之后，
        // 下一拍又被这行拉回来（收起一下又出来）。暂停时栏照常 2.5s 自动收起，
        // 点画面随时唤回——与原生播放器一致。
    }

    // MARK: - 控制栏显隐

    /// 画面/栏上有任何触摸：显示控制栏并重新计时收起
    func pokeActivity() {
        isBarVisible = true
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
    func togglePlay(pokingActivity: Bool = true) {
        config.onTogglePlay()
        if pokingActivity {
            pokeActivity()
        }
        Task { @MainActor [weak self] in self?.refresh() }
    }

    func beginScrub() {
        isScrubbing = true
        scrubPreview = position
    }

    func updateScrub(_ value: Double) {
        isScrubbing = true
        scrubPreview = max(value, 0)
        pokeActivity()
    }

    func endScrub() {
        let target = scrubPreview
        isScrubbing = false
        scrubPreview = nil
        if let target {
            position = target
            config.onSeek(target)
        }
        pokeActivity()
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
        ZStack {
            // 左上角在线人数：常驻读数，不随栏收起
            topBadge

            // 底板：整条控制栏的**统一底衬**，铺满栏的整个高度。
            //
            // 这一层必须挂在「栏的外层」而不是 `bottomCluster` 内部：内层只覆盖
            // 自己的子视图范围，顶部 20pt 的内边距和进度行的行间会漏出来，
            // 白色弹幕就从那些缝隙穿过图标区（实测按钮被弹幕"吃掉"就是这个原因）。
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                LinearGradient(colors: [.clear, .black.opacity(0.55), .black.opacity(0.92)],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 30)
                Color.black.opacity(0.92)
                    .frame(height: barSolidHeight)
            }
            .allowsHitTesting(false)
            .opacity(model.isBarShown ? 1 : 0)
            .animation(.easeOut(duration: 0.18), value: model.isBarShown)

            // 控制栏：点画面收起时整条淡出；画面进浮窗期间一并让位。
            // 可见性**只**由 model 算出来（不是谁去 `isHidden = true`），
            // 所以不存在「某次回调漏了，栏被永久藏起来、点画面也唤不醒」。
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                bottomCluster
            }
            // **必须显式铺满宽度**：`ZStack` 只按子视图的「理想尺寸」定宽，
            // 而控制栏内部有一个 `Spacer`（功能行）——Spacer 在不受约束时
            // 收缩成最小长度，于是整条栏被压成一小段、左右两侧全空，
            // 按钮挤在一起互相重叠（实测宽度只剩约 200pt / 应有 390pt）。
            .frame(maxWidth: .infinity)
            .opacity(model.isBarShown ? 1 : 0)
            .animation(.easeOut(duration: 0.18), value: model.isBarShown)
            .allowsHitTesting(model.isBarShown)

            // 长按 2 倍速：画面中上方的提示。跟着栏一起出现，但**不**受栏的
            // 2.5s 收起影响（按住期间 `hideIfIdle` 已被 isFastForwarding 挡住），
            // 松手立刻消失——提示只在按住期间存在才有意义。
            //
            // 下移一段：贴顶时会挤进状态栏/刘海那一条，而且在全屏黑底上显得
            // 像贴在屏幕边框上。这里让到安全区之下再留一点余量，页内与全屏
            // 观感一致（页内覆盖层顶边就是画面顶边，同样需要这段余量）。
            VStack {
                fastForwardHint
                    .padding(.top, Self.fastForwardHintTopInset)
                    .opacity(model.isFastForwarding ? 1 : 0)
                    .scaleEffect(model.isFastForwarding ? 1 : 0.85)
                    .animation(.spring(response: 0.24, dampingFraction: 0.75),
                               value: model.isFastForwarding)
                Spacer()
            }

            // 缓冲指示：不是播放按钮，也不带快进快退
            if model.isBuffering && !model.isScrubbing {
                ProgressView()
                    .tint(.white)
                    .controlSize(.large)
                    .allowsHitTesting(false)
            }
        }
        .environment(\.colorScheme, .dark)
        .coordinateSpace(name: Self.coordinateSpace)
        .onAppear { installCardHooks() }
        .biliOnChange(of: model.presentedPanel) { _, _ in }
    }

    /// 把「弹卡/收卡」的真实实现接到模型上。
    ///
    /// 调试钩子与任何非按钮触发的路径都走这两个闭包，保证弹出来的卡片与用户
    /// 手点的**完全同一份代码**——否则调试只能验状态、验不到卡片真的出现。
    private func installCardHooks() {
        model.presentCard = { [self] panel in presentCard(panel) }
        model.dismissCard = { [self] in
            IOSNativeCardPresenter.shared.dismissNow()
            model.closeCard()
        }
    }

    /// 弹一张卡：查锚点 → 交给系统 popover
    private func presentCard(_ panel: IOSPlayerBarModel.BarPanel) {
        let box = anchorBox(for: panel)
        guard let anchor = box.view else { return }
        model.openCard(panel)
        switch panel {
        case .danmakuSettings:
            IOSNativeCardPresenter.shared.present(
                IOSDanmakuSettingsPanel(isFullscreen: model.isFullscreen),
                sourceView: anchor,
                maxSize: Self.settingsCardMaxSize,
                onDismissed: { model.closeCard() })
        case .speed:
            IOSNativeCardPresenter.shared.present(
                choiceList(options: PlayerController.speedOptions.map { value in
                    (label: PlayerController.speedText(value),
                     selected: abs(model.speed - value) < 0.01,
                     action: { model.setSpeed(value) })
                }),
                sourceView: anchor,
                maxSize: Self.choiceCardMaxSize,
                onDismissed: { model.closeCard() })
        case .quality:
            IOSNativeCardPresenter.shared.present(
                choiceList(options: model.qualities.map { quality in
                    (label: quality.name,
                     selected: quality.id == model.currentQualityId,
                     action: { model.selectQuality(quality) })
                }),
                sourceView: anchor,
                maxSize: Self.choiceCardMaxSize,
                onDismissed: { model.closeCard() })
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

    // MARK: 左上角在线人数

    /// 在线人数：**位置**在画面左上角，**显隐**跟着控制栏走。
    ///
    /// 两者分开是有意的：位置固定在左上角（不挤占进度排、不随栏高变化而跳动），
    /// 但显示/隐藏与控制栏同一个节奏——点画面收栏时它一起淡出，画面回归干净。
    /// 复用栏的 `isBarShown` 作为唯一依据，所以「画中画时让位」「转场时不画」
    /// 这些栏已有的行为它自动继承，不会出现两套显隐逻辑对不上的情况。
    @ViewBuilder
    private var topBadge: some View {
        if let text = model.onlineText {
            VStack {
                HStack {
                    PlayerOnlineBadge(text: text)
                        .padding(.horizontal, 12)
                        .padding(.top, 10)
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

    // MARK: 底部：进度排 + 功能排

    /// 底板实心段的高度 = 进度行 + 功能行 + 上下内边距（与 `bottomCluster` 对齐）。
    ///
    /// 用常量而不是实测：这两行的行高由 `BarMetrics` 固定（功能行 40、
    /// 进度行约 22），内边距 20/8，加起来 92。留 4pt 余量避免露出边缘。
    private var barSolidHeight: CGFloat {
        var height: CGFloat = 96
        if model.sponsorNotice != nil { height += 44 }
        if !model.showTimeline { height -= 8 }
        return height
    }

    private var bottomCluster: some View {
        VStack(spacing: 6) {
            sponsorNoticeRow
            if model.showTimeline {
                progressRow
            } else {
                // 直播没有时间轴，用同一条细线把两排隔开，栏高保持稳定
                liveRow
            }
            functionRow
        }
        .padding(.horizontal, 12)
        .padding(.top, 20)
        .padding(.bottom, 8)
        // 铺满整个宽度：`ZStack` 只按子视图的理想宽度定宽，而栏内有一个
        // `Spacer`（功能行用它把左右两组按钮分开）——不受约束时 Spacer 收缩成
        // 最小长度，整条栏就被压成一小段、左右两侧全空。这一行是必须的。
        .frame(maxWidth: .infinity)
        .background {
            // 底部遮罩：让白色图标在密集弹幕上也读得清。
            //
            // **不能加 `ignoresSafeArea()`**：播放器是固定尺寸容器，把背景延伸到
            // 安全区外会让渐变画到容器外、在容器内反而被裁掉，图标就直接压在弹幕
            // 文字上（实测按钮与弹幕混成一片）。
            //
            // 三段结构：上缘渐入 → 中间半透明底 → 底部较实。中间那段是必须的：
            // 只用 `clear → 黑` 的线性渐变时，图标所在的中间区域仍然太透明，
            // 密集弹幕（B 站弹幕默认铺满整个画面）会把按钮吃掉。
            VStack(spacing: 0) {
                // 上缘：从透明渐入，避免出现一条生硬的横线
                LinearGradient(colors: [.clear, .black.opacity(0.72)],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 16)
                // 图标区：接近不透明的底。B 站弹幕默认铺满整个画面且是高对比白字，
                // 背景只要留 30% 透明度，白色弹幕就会从图标间穿出来、把按钮"吃掉"
                // （实测半透明 0.55 时按钮几乎看不清）。0.86 既压住弹幕，又还能
                // 隐约看到画面，不会显得像一整块黑板。
                Color.black.opacity(0.86)
            }
            .allowsHitTesting(false)
        }
        // 把栏的顶边量给播放器：画面上的「点按切栏」「长按 2 倍速」要据此排除栏内触摸。
        // 写的是普通存储属性（不是 @Published），所以这次测量不会引发重绘。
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

    /// 空降提示卡：贴在进度排上方，右侧对齐（与 macOS 同一位置语义）
    @ViewBuilder
    private var sponsorNoticeRow: some View {
        if let notice = model.sponsorNotice {
            HStack {
                Spacer()
                SponsorNoticeCard(notice: notice,
                                  onUndo: { model.undoSponsorAction() },
                                  onDismiss: { model.dismissSponsorNotice() })
                    .padding(.bottom, 4)
            }
        }
    }

    // MARK: 进度排

    /// 时间码的**最小**宽度：够放「12:34」这种常规时长，长过这个再自己撑开。
    ///
    /// 之前是 46pt **定宽**又允许换行：超过一小时的视频（B 站番剧/直播回放很常见）
    /// 在 46pt 里放不下 `1:23:45`，SwiftUI 就把它折成两行，整排被顶高、进度条跟着抖。
    /// 现在 `lineLimit(1)` 锁死单行、`fixedSize()` 保证不截断，宽度只给下限——
    /// 真放不下时宁可让进度条短几个点，也不让时间换行。
    private static let timeFieldWidth: CGFloat = 54

    private var progressRow: some View {
        HStack(alignment: .center, spacing: 8) {
            Text(Formatters.duration(Int(model.displayPosition)))
                .font(.footnote.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(.white)
                .lineLimit(1)
                .fixedSize()
                .frame(minWidth: Self.timeFieldWidth, alignment: .leading)

            VStack(spacing: 2) {
                Slider(
                    value: Binding(
                        get: { model.displayPosition },
                        set: { model.updateScrub($0) }
                    ),
                    in: 0...max(model.duration, 1)
                ) { editing in
                    if editing {
                        model.beginScrub()
                    } else {
                        model.endScrub()
                    }
                }
                .tint(.white)

                if !model.sponsorMarkers.isEmpty {
                    IOSPlayerMarkerStrip(markers: model.sponsorMarkers,
                                         duration: model.duration)
                }
            }

            Text(Formatters.duration(Int(model.duration)))
                .font(.footnote.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.72))
                .lineLimit(1)
                .fixedSize()
                .frame(minWidth: Self.timeFieldWidth, alignment: .trailing)
        }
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

    private var functionRow: some View {
        HStack(spacing: 6) {
            Button {
                model.togglePlay()
            } label: {
                barIcon(model.isPlaying ? "pause.fill" : "play.fill")
            }
            .accessibilityLabel(model.isPlaying ? "暂停" : "播放")

            if model.hasDanmakuToggle {
                Button {
                    model.toggleDanmaku()
                } label: {
                    barIcon(model.danmakuEnabled ? "text.bubble.fill" : "text.bubble")
                }
                .accessibilityLabel(model.danmakuEnabled ? "关闭弹幕" : "开启弹幕")

                // 弹幕设置：原生 popover 卡片。尺寸由内容决定，这里只给上限
                cardButton(.danmakuSettings,
                           maxSize: Self.settingsCardMaxSize,
                           label: { barIcon("slider.horizontal.3",
                                            selected: model.presentedPanel == .danmakuSettings) },
                           accessibility: "弹幕设置") {
                    IOSDanmakuSettingsPanel(isFullscreen: model.isFullscreen)
                }
            }

            Spacer(minLength: 8)

            if model.showsSpeedControl {
                // 倍速：原生 popover 卡片
                cardButton(.speed,
                           maxSize: Self.choiceCardMaxSize,
                           label: { barText(PlayerController.speedText(model.speed),
                                            selected: model.presentedPanel == .speed) },
                           accessibility: "播放速度") {
                    choiceList(options: PlayerController.speedOptions.map { value in
                        (label: PlayerController.speedText(value),
                         selected: abs(model.speed - value) < 0.01,
                         action: { model.setSpeed(value) })
                    })
                }
            }

            if !model.qualities.isEmpty {
                // 画质：原生 popover 卡片
                cardButton(.quality,
                           maxSize: Self.choiceCardMaxSize,
                           label: { barText(shortQualityName(model.currentQualityName ?? "画质"),
                                            selected: model.presentedPanel == .quality) },
                           accessibility: "画质") {
                    choiceList(options: model.qualities.map { quality in
                        (label: quality.name,
                         selected: quality.id == model.currentQualityId,
                         action: { model.selectQuality(quality) })
                    })
                }
            }

            // AirPlay：系统路由选择器，原生入口 + 原生面板，投屏中自己高亮
            RoutePickerButton()
                .frame(width: BarMetrics.hitWidth, height: BarMetrics.hitHeight)

            if model.supportsPictureInPicture {
                Button {
                    model.togglePictureInPicture()
                } label: {
                    barIcon(model.isPictureInPictureActive ? "pip.exit" : "pip.enter")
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
                        : "arrow.up.left.and.arrow.down.right")
            }
            .accessibilityLabel(model.isFullscreen ? "退出全屏" : "全屏")

        }
        .buttonStyle(.plain)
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

    /// 栏内控件的尺寸：整排按钮 44x40（系统推荐的最小可点尺寸），图标跟着放大一档
    private enum BarMetrics {
        static let hitWidth: CGFloat = 44
        static let hitHeight: CGFloat = 40
        static let iconSize: CGFloat = 19
        static let textSize: CGFloat = 15
    }

    private func barIcon(_ systemName: String, selected: Bool = false) -> some View {
        Image(systemName: systemName)
            .font(.system(size: BarMetrics.iconSize, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: BarMetrics.hitWidth, height: BarMetrics.hitHeight)
            .background(panelSelection(selected))
            .contentShape(Rectangle())
    }

    private func barText(_ text: String, selected: Bool = false) -> some View {
        Text(text)
            .font(.system(size: BarMetrics.textSize, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(.white)
            // 单行、必要时缩字：换行会把整排按钮顶高、栏高跟着抖
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .fixedSize(horizontal: true, vertical: false)
            .frame(minWidth: BarMetrics.hitWidth)
            .frame(height: BarMetrics.hitHeight)
            .background(panelSelection(selected))
            .contentShape(Rectangle())
    }

    /// 面板开着时给对应按钮一点底色，表明「这张卡是它叫出来的」
    @ViewBuilder
    private func panelSelection(_ selected: Bool) -> some View {
        if selected {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(.white.opacity(0.18))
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
    private func choiceList(options: [(label: String, selected: Bool, action: () -> Void)]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                Button {
                    option.action()
                    model.closeCard()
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
                    .frame(height: 36)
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
        picker.activeTintColor = .white
        picker.tintColor = .white
        picker.prioritizesVideoDevices = true
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

// MARK: - 空降标记

/// 进度条正下方的色块带，按时间比例摆放（iOS 版）。
///
/// 与 macOS 的 `SponsorMarkerStrip` 同一画法：不叠在 Slider 上，另起一条细带，
/// 免得挡住滑块或盖住轨道。
private struct IOSPlayerMarkerStrip: View {
    let markers: [SponsorMarker]
    let duration: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                ForEach(markers) { marker in
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(Color(hex: marker.category.markerColorHex) ?? .accentColor)
                        .frame(width: max(2, geometry.size.width * fraction(of: marker)),
                               height: 3)
                        .offset(x: geometry.size.width * startFraction(of: marker))
                }
            }
        }
        .frame(height: 3)
        // 与 Slider 轨道两端对齐：系统 Slider 两头各留出滑块半径的余量
        .padding(.horizontal, 10)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func startFraction(of marker: SponsorMarker) -> Double {
        guard duration > 0 else { return 0 }
        return min(max(marker.start / duration, 0), 1)
    }

    private func fraction(of marker: SponsorMarker) -> Double {
        guard duration > 0 else { return 0 }
        return min(max((marker.end - marker.start) / duration, 0), 1)
    }
}
#endif
