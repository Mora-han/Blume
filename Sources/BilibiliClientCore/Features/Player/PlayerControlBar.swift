// 自绘播放控制栏：macOS 与 iOS 共用的状态中枢与栏体（进度 / 倍速 / 弹幕 /
// 画质 / 画中画 / AirPlay / 全屏）。宿主层按平台分居：macOS 是本文件末尾的
// AppKit 承载层（悬停显隐 + 双击进出全屏），iOS 是同文件末尾的 UIKit 孪生，
// 由 IOSPlayerSurface 接线（点按显隐、系统控件条关闭后的全屏入口）。
#if os(macOS)
import AppKit
#else
import UIKit
import AVKit
#endif
import AVFoundation
import SwiftUI

// MARK: - 配置

/// 自绘控制栏的输入：展示所需状态 + 宿主动作闭包。
///
/// 由 SwiftUI 播放组件在每次更新时整体推给 `PlayerBarModel.apply(_:)`
/// （与 `PlayerSurfaceView.updateNSView` 同一条路径）。
/// 全屏与画中画不在此处：它们要直接操作 `AVPlayerView`，由 `DanmakuPlayerView` 自己接。
struct PlayerBarConfig {
    /// 直播流没有时间轴，改显示"直播"徽标
    var isLive = false
    /// 弹幕开关状态；nil 表示这个播放器没有弹幕层（直播），不显示按钮
    var danmakuEnabled: Bool?
    /// 清晰度列表；空表示不显示画质入口（直播）
    var qualities: [PlayerController.Quality] = []
    var currentQualityId: Int?
    /// 空降助手在进度条上要画的片段标记（空 = 不画）
    var sponsorMarkers: [SponsorMarker] = []
    /// 空降提示卡片；nil = 不显示
    var sponsorNotice: SponsorNotice?
    var onSponsorUndo: @MainActor () -> Void = {}
    var onSponsorDismiss: @MainActor () -> Void = {}
    var onTogglePlay: @MainActor () -> Void = {}
    var onSeek: @MainActor (Double) -> Void = { _ in }
    var onSkip: @MainActor (Double) -> Void = { _ in }
    var onToggleDanmaku: @MainActor () -> Void = {}
    var onSelectQuality: @MainActor (PlayerController.Quality) -> Void = { _ in }
    /// 倍速变化回传宿主：把权威值同步进 `PlayerController`（iOS 页面工具行读它），
    /// 否则控制栏显示 1.5×、页面行还停在 1×。
    var onSetSpeed: @MainActor (Float) -> Void = { _ in }
}

// MARK: - 状态中枢

/// 自绘控制栏的状态中枢。
///
/// 它由 `DanmakuPlayerView` 持有（而不是 SwiftUI 侧）：控制栏必须活在
/// `AVPlayerView.contentOverlayView` 里，才能跟着播放器一起被系统搬进全屏窗口。
/// 时间/播放状态按 0.25s 节拍从 `AVPlayer` 读取，只刷新这个小对象，
/// 不往播放页 body 发布，避免整页重算（与 PlayerController 的取舍一致）。
@MainActor
final class PlayerBarModel: ObservableObject {
    // MARK: 宿主推入的状态
    @Published private(set) var isLive = false
    @Published private(set) var hasDanmakuToggle = false
    @Published private(set) var danmakuEnabled = true
    @Published private(set) var qualities: [PlayerController.Quality] = []
    @Published private(set) var currentQualityId: Int?
    /// 空降助手标记：跟着宿主推入的配置更新，不在节拍里重算。
    @Published private(set) var sponsorMarkers: [SponsorMarker] = []
    /// 空降提示卡片：同样由宿主推入。
    @Published private(set) var sponsorNotice: SponsorNotice?
    /// 画中画入口是否可用（AVKit 未提供该入口时隐藏按钮）
    @Published var supportsPictureInPicture = false

    // MARK: 从 AVPlayer 读出的状态
    @Published private(set) var position: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var isFullscreen = false
    @Published private(set) var speed: Float = 1

    // MARK: 交互状态
    @Published private(set) var isScrubbing = false
    @Published private(set) var scrubPreview: Double?
    @Published private(set) var isBarVisible = true
    /// 弹幕设置弹层打开中：控制栏不自动收起
    @Published private(set) var isPanelOpen = false

    /// 鼠标不动多久后收起控制栏（播放中才收）
    private static let hideDelay: Duration = .seconds(2.5)

    var onToggleFullscreen: @MainActor () -> Void = {}
    var onTogglePictureInPicture: @MainActor () -> Void = {}

    private var config = PlayerBarConfig()
    private weak var player: AVPlayer?
    private var tickTimer: Timer?
    private var hideTask: Task<Void, Never>?
    private var hoveringBar = false

    // MARK: - 生命周期

    /// 绑定播放器并启动节拍；换 player 时重新绑（倍速偏好会套用到新播放器）。
    func bind(player: AVPlayer?) {
        if self.player !== player {
            self.player = player
            if let player {
                player.defaultRate = speed
            }
        }
        startTicking()
        refresh()
        pokeActivity()
    }

    /// 宿主每次 SwiftUI 更新时推入的配置
    func apply(_ config: PlayerBarConfig) {
        self.config = config
        isLive = config.isLive
        if let enabled = config.danmakuEnabled {
            hasDanmakuToggle = true
            danmakuEnabled = enabled
        } else {
            hasDanmakuToggle = false
        }
        qualities = config.qualities
        currentQualityId = config.currentQualityId
        if sponsorMarkers != config.sponsorMarkers {
            sponsorMarkers = config.sponsorMarkers
        }
        if sponsorNotice != config.sponsorNotice {
            sponsorNotice = config.sponsorNotice
        }
    }

    /// 空降卡片上的动作（由宿主接线到 PlayerController）
    var onSponsorUndo: @MainActor () -> Void = {}
    var onSponsorDismiss: @MainActor () -> Void = {}

    func setFullscreen(_ fullscreen: Bool) {
        isFullscreen = fullscreen
        pokeActivity()
    }

    private func startTicking() {
        guard tickTimer == nil else { return }
        // 0.25s 足够让时间码与进度条看起来连续，又不至于频繁刷新
        tickTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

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
        isPlaying = player.timeControlStatus == .playing
        if !isPlaying, !isScrubbing {
            // 暂停时控制栏常驻，避免找不到播放键
            isBarVisible = true
        }
    }

    // MARK: - 控制栏显隐

    /// 鼠标在播放区里动了：显示控制栏并重新计时收起
    func pokeActivity() {
        isBarVisible = true
        hideTask?.cancel()
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.hideDelay)
            guard !Task.isCancelled else { return }
            self?.hideIfIdle()
        }
    }

    /// 鼠标离开播放区：播放中就立刻收起
    func mouseLeftPlayer() {
        hideTask?.cancel()
        hideTask = nil
        hideIfIdle()
    }

    /// 点按画面切换控制栏（iOS 自绘控制栏的主交互；暂停态 refresh 会强制常驻）。
    /// 显示中点一下立即收起，收起中点一下重新浮现并重新计时。
    func toggleBarOnTap() {
        if isBarVisible {
            hideTask?.cancel()
            hideTask = nil
            isBarVisible = false
        } else {
            pokeActivity()
        }
    }

    /// 指针悬停在控制栏上：不收起
    func setHoveringBar(_ hovering: Bool) {
        hoveringBar = hovering
        if hovering { pokeActivity() }
    }

    /// 弹幕设置弹层开合：打开期间控制栏保持可见
    func setPanelOpen(_ open: Bool) {
        isPanelOpen = open
        pokeActivity()
    }

    private func hideIfIdle() {
        guard isPlaying, !isScrubbing, !hoveringBar, !isPanelOpen else { return }
        isBarVisible = false
    }

    // MARK: - 播放控制

    var hasTimeline: Bool { !isLive && duration > 0 }
    /// 进度条上显示的时间：拖动中优先显示拖到的位置
    var displayPosition: Double { scrubPreview ?? position }

    func togglePlay() {
        config.onTogglePlay()
        pokeActivity()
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

    /// 拖动进度条时的快进快退（供快捷键复用同一入口）
    func skip(by seconds: Double) {
        config.onSkip(seconds)
        pokeActivity()
    }

    func setSpeed(_ newSpeed: Float) {
        speed = newSpeed
        // 同步进 PlayerController 的权威值（iOS 页面工具行读它），
        // 两端各自持一份会导致「控制栏显示 1.5×、页面行显示 1×」。
        config.onSetSpeed(newSpeed)
        if let player {
            player.defaultRate = newSpeed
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
}

// MARK: - 控制栏 UI

/// 自绘播放控制栏：液态玻璃胶囊，两层布局——顶部一整排是进度，下面一排是按钮。
/// 悬停/移动鼠标时浮现，播放中闲置 2.5s 自动收起（弹幕设置打开时保持可见）。
///
/// 内容按"简洁优先"取舍：播放/暂停 · 倍速 · 弹幕开关 · 弹幕设置 · 画质 · 画中画 · 全屏。
/// 直播没有时间轴，进度排整体不显示，按钮排里换成"直播"徽标。
/// 外观随系统深浅自适应，弹幕设置卡片等弹层也跟随系统配色。
struct PlayerControlBar: View {
    @ObservedObject var model: PlayerBarModel
    @State private var showDanmakuSettings = false

    var body: some View {
        #if os(macOS)
        capsuleBar
        #else
        sheetBar
        #endif
    }

    // MARK: macOS：悬浮玻璃胶囊（悬停显隐 + 双击全屏那套桌面交互）

    private var capsuleBar: some View {
        VStack(spacing: 8) {
            // 顶部一排：整排都是进度（拖动 + 两端时间）
            if model.hasTimeline {
                progressRow
            }

            buttonRow
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.white.opacity(0.06))
                .glassEffect(.regular, in: .rect(cornerRadius: 18))
        }
        .onHover { model.setHoveringBar($0) }
        .popover(isPresented: $showDanmakuSettings, arrowEdge: .bottom) {
            DanmakuSettingsCard()
        }
        .onChange(of: showDanmakuSettings) { _, open in
            model.setPanelOpen(open)
        }
        .opacity(model.isBarVisible ? 1 : 0)
        .offset(y: model.isBarVisible ? 0 : 6)
        .allowsHitTesting(model.isBarVisible)
        .animation(.easeOut(duration: 0.18), value: model.isBarVisible)
    }

    // MARK: iOS：贴底全宽面板（一比一对照原生控制栏的形态与操作）

    private var sheetBar: some View {
        VStack(spacing: 10) {
            if model.hasTimeline {
                progressRow
            }

            buttonRow
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity)
        .background {
            // 深色玻璃贴底面板：内容停在安全区之上（系统内边距自动让开 Home 指示条），
            // 背景一路铺到屏幕底缘——与原生控制栏同一套观感
            UnevenRoundedRectangle(topLeadingRadius: 16, topTrailingRadius: 16, style: .continuous)
                .fill(.black.opacity(0.45))
                .background(.ultraThinMaterial)
                .ignoresSafeArea(edges: .bottom)
        }
        .popover(isPresented: $showDanmakuSettings, arrowEdge: .bottom) {
            DanmakuSettingsCard()
        }
        .onChange(of: showDanmakuSettings) { _, open in
            model.setPanelOpen(open)
        }
        .opacity(model.isBarVisible ? 1 : 0)
        // 收起时向下滑出（原生控制栏的退场方向），浮现同理
        .offset(y: model.isBarVisible ? 0 : 34)
        .allowsHitTesting(model.isBarVisible)
        .animation(.easeOut(duration: 0.2), value: model.isBarVisible)
    }

    // MARK: 按钮排（两端共用；快进快退与 AirPlay 仅 iOS）

    private var buttonRow: some View {
        HStack(spacing: 8) {
            Button {
                model.togglePlay()
            } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 26, height: 22)
            }
            .controlPill()
            .help(model.isPlaying ? "暂停（空格）" : "播放（空格）")

            #if os(iOS)
            // 原生控制栏的 ±15 秒快进快退
            if model.hasTimeline {
                Button {
                    model.skip(by: -15)
                } label: {
                    Image(systemName: "gobackward.15")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 26, height: 22)
                }
                .controlPill()

                Button {
                    model.skip(by: 15)
                } label: {
                    Image(systemName: "goforward.15")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 26, height: 22)
                }
                .controlPill()
            }
            #endif

            if model.isLive {
                // 只有真直播才挂徽标：点播在时长未知（缓冲/风控拉流失败）时
                // hasTimeline 也是 false，不能把「暂时没有进度条」显示成「直播」
                liveBadge
            }

            Spacer(minLength: 10)

            speedButton

                if model.hasDanmakuToggle {
                    Button {
                        model.toggleDanmaku()
                    } label: {
                        Image(systemName: model.danmakuEnabled ? "text.bubble.fill" : "text.bubble")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 24, height: 22)
                    }
                    .controlPill()
                    .help(model.danmakuEnabled ? "关闭弹幕（⌘D）" : "开启弹幕（⌘D）")

                    #if os(macOS)
                    // iOS 把弹幕设置收进「•••」：窄屏按钮排装不下（见溢出菜单）
                    Button {
                        showDanmakuSettings.toggle()
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 24, height: 22)
                    }
                    .controlPill()
                    .help("弹幕设置")
                    #endif
                }

                #if os(macOS)
                if !model.qualities.isEmpty {
                    qualityMenu
                }

                if model.supportsPictureInPicture {
                    Button {
                        model.togglePictureInPicture()
                    } label: {
                        Image(systemName: "pip")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 24, height: 22)
                    }
                    .controlPill()
                    .help("画中画")
                }
                #endif

                #if os(iOS)
                // 移动端专属：AirPlay 路由入口（macOS 的对应能力在系统播放菜单里）
                AirPlayRoutePicker()
                    .frame(height: 24)
                    .controlPill()

                // 原生控制栏的「•••」溢出菜单：画质/弹幕设置/画中画这类低频入口
                // 收进来，按钮排才在 402pt 窄屏上排得开
                if !model.qualities.isEmpty || model.hasDanmakuToggle
                    || model.supportsPictureInPicture {
                    Menu {
                        if !model.qualities.isEmpty {
                            Menu("清晰度") {
                                ForEach(model.qualities) { quality in
                                    Button {
                                        model.selectQuality(quality)
                                    } label: {
                                        if quality.id == model.currentQualityId {
                                            Label(quality.name, systemImage: "checkmark")
                                        } else {
                                            Text(quality.name)
                                        }
                                    }
                                }
                            }
                        }
                        if model.hasDanmakuToggle {
                            Button {
                                model.toggleDanmaku()
                            } label: {
                                if model.danmakuEnabled {
                                    Label("弹幕", systemImage: "checkmark")
                                } else {
                                    Text("弹幕")
                                }
                            }
                            Button("弹幕设置") {
                                showDanmakuSettings = true
                            }
                        }
                        if model.supportsPictureInPicture {
                            Button("画中画") {
                                model.togglePictureInPicture()
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 24, height: 22)
                    }
                    .menuStyle(.button)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .controlPill()
                }
                #endif

                Button {
                    model.toggleFullscreen()
                } label: {
                    Image(systemName: model.isFullscreen
                          ? "arrow.down.right.and.arrow.up.left"
                          : "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 24, height: 22)
                }
                .controlPill()
                .help(model.isFullscreen ? "退出全屏（⌘F）" : "全屏（⌘F）")
        }
    }

    // MARK: 进度（顶部整排）

    private var progressRow: some View {
        HStack(spacing: 10) {
            Text(Formatters.duration(Int(model.displayPosition)))
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .frame(width: 48, alignment: .leading)

            VStack(spacing: 2) {
                slider
                // 没有空降片段时这一层完全不出现，控制栏高度与改造前一致
                if !model.sponsorMarkers.isEmpty {
                    SponsorMarkerStrip(markers: model.sponsorMarkers, duration: model.duration)
                }
            }

            Text(Formatters.duration(Int(model.duration)))
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 48, alignment: .trailing)
        }
    }

    // MARK: 进度

    private var slider: some View {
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
        .controlSize(.small)
        .tint(.primary)
    }

    private var liveBadge: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(.red)
                .frame(width: 6, height: 6)
            Text("直播")
                .font(.system(size: 11, weight: .semibold))
        }
    }

    // MARK: 倍速

    /// 独立的倍速调节按钮：点开倍速菜单，按钮上直接显示当前倍速
    private var speedButton: some View {
        Menu {
            ForEach(PlayerController.speedOptions, id: \.self) { option in
                Button {
                    model.setSpeed(option)
                } label: {
                    if abs(model.speed - option) < 0.01 {
                        Label(speedText(option), systemImage: "checkmark")
                    } else {
                        Text(speedText(option))
                    }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "gauge")
                    .font(.system(size: 10, weight: .semibold))
                Text(speedText(model.speed))
                    .font(.system(size: 11, weight: .semibold))
                    .monospacedDigit()
            }
            .frame(height: 22)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .fixedSize()
        .controlPill()
        .help("播放速度")
    }

    private func speedText(_ value: Float) -> String {
        PlayerController.speedText(value)
    }

    // MARK: 画质

    private var qualityMenu: some View {
        Menu {
            ForEach(model.qualities) { quality in
                Button {
                    model.selectQuality(quality)
                } label: {
                    if quality.id == model.currentQualityId {
                        Label(quality.name, systemImage: "checkmark")
                    } else {
                        Text(quality.name)
                    }
                }
            }
        } label: {
            Text(currentQualityName ?? "画质")
                .font(.system(size: 11, weight: .semibold))
                .frame(height: 22)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .fixedSize()
        .controlPill()
        .help("清晰度")
    }

    private var currentQualityName: String? {
        guard let id = model.currentQualityId else { return nil }
        return model.qualities.first { $0.id == id }?.name
    }
}

// MARK: - 按钮样式

/// 控制栏按钮的悬停小胶囊：平时透明，指针移上去浮出一层浅底，
/// 让"弹幕设置""倍速"这些图标看起来是可点的按钮而不是装饰。
private struct ControlPill: ViewModifier {
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 5)
            .frame(height: 24)
            .background {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(.primary.opacity(hovering ? 0.12 : 0.001))
            }
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .onHover { hovering = $0 }
    }
}

extension View {
    fileprivate func controlPill() -> some View {
        modifier(ControlPill())
    }
}

// MARK: - 空降片段标记

#if os(iOS)
/// 画面正中的大播放/暂停键：控制层可见时浮现，点它直接切播放；
/// 点按画面或自动收起时与底部面板一起淡出——原生播放器的核心交互。
struct MobileCenterPlayButton: View {
    @ObservedObject var model: PlayerBarModel

    var body: some View {
        Button {
            model.togglePlay()
        } label: {
            Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: 26, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 64, height: 64)
                .background {
                    Circle().fill(.black.opacity(0.35))
                    Circle().fill(.ultraThinMaterial)
                }
        }
        .buttonStyle(.plain)
        .opacity(model.isBarVisible ? 1 : 0)
        .scaleEffect(model.isBarVisible ? 1 : 0.7)
        .allowsHitTesting(model.isBarVisible)
        .animation(.easeOut(duration: 0.18), value: model.isBarVisible)
    }
}

/// AirPlay 路由选择器（移动端专属入口）。配色跟 `.primary` 一致，随系统深浅走。
private struct AirPlayRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = .label
        view.activeTintColor = .label
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
#endif

/// 空降片段的色块带，贴在进度条正下方，按时间比例摆放。
///
/// 不叠在系统 `Slider` 上是有原因的：macOS 的 Slider 轨道不透明，
/// 画在背后会被轨道盖住，画在前面又会挡住滑块。另起一条细带既清楚
/// 又完全不碰 Slider 自己的拖动手感。
private struct SponsorMarkerStrip: View {
    let markers: [SponsorMarker]
    let duration: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                ForEach(markers) { marker in
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(Color(hex: marker.category.markerColorHex) ?? .accentColor)
                        .frame(width: max(2, geometry.size.width * fraction(marker)), height: 3)
                        .offset(x: geometry.size.width * startFraction(marker))
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .leading)
        }
        .frame(height: 3)
        // 让色块带与 Slider 轨道两端对齐（系统 Slider 两端会留出滑块半径的余量）
        .padding(.horizontal, 8)
        .allowsHitTesting(false)
        .help("进度条上的色块：空降助手标记的可跳过片段")
    }

    private func startFraction(_ marker: SponsorMarker) -> Double {
        guard duration > 0 else { return 0 }
        return min(max(marker.start / duration, 0), 1)
    }

    private func fraction(_ marker: SponsorMarker) -> Double {
        guard duration > 0 else { return 0 }
        return min(max((marker.end - marker.start) / duration, 0), 1)
    }
}

// MARK: - 承载层

#if os(macOS)
/// 挂在 `contentOverlayView` 里的控制栏宿主。
///
/// 职责：
/// 1. 底部居中摆放胶囊控制栏（约束让它在窄画面里自动压缩）；
/// 2. 鼠标移动/进出播放区 → 控制栏显隐；
/// 3. 画面区域双击 = 进出全屏（撤掉 AVKit 控件条后这颗手势由自绘层接管）。
final class PlayerControlsHostView: NSView {
    private let model: PlayerBarModel
    private let barView: NSHostingView<PlayerControlBar>
    private var trackingArea: NSTrackingArea?

    init(model: PlayerBarModel) {
        self.model = model
        self.barView = NSHostingView(rootView: PlayerControlBar(model: model))
        super.init(frame: .zero)

        barView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(barView)
        NSLayoutConstraint.activate([
            barView.centerXAnchor.constraint(equalTo: centerXAnchor),
            barView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14),
            barView.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 14),
            barView.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -14),
            barView.widthAnchor.constraint(lessThanOrEqualToConstant: 680),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // mouseMoved 只有窗口接受鼠标移动事件时才会派发
        window?.acceptsMouseMovedEvents = true
    }

    override func layout() {
        super.layout()
        window?.acceptsMouseMovedEvents = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        model.pokeActivity()
    }

    override func mouseEntered(with event: NSEvent) {
        model.pokeActivity()
    }

    override func mouseExited(with event: NSEvent) {
        model.mouseLeftPlayer()
    }

    override func mouseDown(with event: NSEvent) {
        // 画面区域双击进出全屏；控制栏上不触发
        if event.clickCount == 2, !isPointInBar(event.locationInWindow) {
            model.toggleFullscreen()
            return
        }
        super.mouseDown(with: event)
    }

    private func isPointInBar(_ windowPoint: NSPoint) -> Bool {
        barView.frame.contains(convert(windowPoint, from: nil))
    }
}

#else
// MARK: - 承载层（iOS）

/// 挂在 `contentOverlayView` 里的控制栏宿主（UIKit 孪生）。
///
/// 与 macOS 版职责一一对应，交互按平台习惯换轨：
/// 1. 底部居中摆放胶囊控制栏——底边约束钉在**安全区**上，全屏时让开 Home 指示条；
/// 2. 显隐由 `PlayerBarModel` 驱动（点按画面切换，见 `toggleBarOnTap`）；
/// 3. `hitTest` 只承接落在控制栏上的触摸，画面其余区域穿透给弹幕层与
///    覆盖层上的点按/长按手势（否则整块覆盖层会吃掉所有触摸）。
final class PlayerControlsHostView: UIView {
    private let model: PlayerBarModel
    /// 底部面板与中央大播放键分居两个寄生宿主（都不 addChild：进全屏时视图跟着
    /// 覆盖层搬家，不触发视图控制器层级检查），几何与点按排除区各自独立。
    private let panel: UIHostingController<AnyView>
    private let centerHost: UIHostingController<AnyView>

    init(model: PlayerBarModel) {
        self.model = model
        // 深色观感固定：控制栏永远压在画面上，浅色模式黑图标叠全屏黑底会整条隐形
        self.panel = UIHostingController(rootView: AnyView(
            PlayerControlBar(model: model).environment(\.colorScheme, .dark)
        ))
        self.centerHost = UIHostingController(rootView: AnyView(
            MobileCenterPlayButton(model: model).environment(\.colorScheme, .dark)
        ))
        super.init(frame: .zero)

        applyClearLayerBackground()

        // 内容长高（点播时长就绪后进度排出现）时 intrinsic 高度要跟着刷新，
        // 否则面板卡在一行高，得等全屏/退屏逼一次重排才纠正
        panel.sizingOptions = [.intrinsicContentSize]

        // 底部面板：全宽贴宿主底缘，背景自然铺进 Home 指示条安全区，
        // 内容由 SwiftUI 自身的安全区内边距让开
        let panelView = panel.view!
        panelView.backgroundColor = .clear
        panelView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(panelView)
        NSLayoutConstraint.activate([
            panelView.leadingAnchor.constraint(equalTo: leadingAnchor),
            panelView.trailingAnchor.constraint(equalTo: trailingAnchor),
            panelView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        // 中央大播放键：画面正中
        let centerView = centerHost.view!
        centerView.backgroundColor = .clear
        centerView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(centerView)
        NSLayoutConstraint.activate([
            centerView.centerXAnchor.constraint(equalTo: centerXAnchor),
            centerView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 点按排除区：底部面板与中央大键。栏已收起时恒 false——否则底部那一条
    /// 隐形区域会永远点不醒控制栏。
    func isPointInControls(_ point: CGPoint) -> Bool {
        guard model.isBarVisible else { return false }
        let panelView = panel.view!
        if panelView.bounds.contains(panelView.convert(point, from: self)) { return true }
        let centerView = centerHost.view!
        return centerView.bounds.contains(centerView.convert(point, from: self))
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        // 只认领面板/大键上的触摸；其余交给下层（弹幕 cell 的点按、覆盖层手势）
        guard let hit = super.hitTest(point, with: event), hit !== self else { return nil }
        return hit
    }

    /// 调试用：面板与大键的几何、可见性一目了然（`-playerDebug` 输出）
    var debugBarInfo: String {
        "panel=\(panel.view!.frame) center=\(centerHost.view!.frame)"
            + " vis=\(model.isBarVisible)"
            + " live=\(model.isLive) timeline=\(model.hasTimeline)"
            + " dur=\(String(format: "%.1f", model.duration)) playing=\(model.isPlaying)"
            + " window=\(panel.view!.window == nil ? "nil" : "ok")"
    }

    /// 调试用：模拟一次画面点按（`-playerDebug barcycle` 验证隐藏→再现链路）
    func debugToggleBar() {
        MainActor.assumeIsolated { model.toggleBarOnTap() }
    }
}
#endif
