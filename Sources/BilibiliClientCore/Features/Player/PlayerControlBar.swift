// 本文件是 macOS 专属播放器实现（AVPlayerView + 自绘控制栏 + 分离窗口）。
// iOS 用自建播放器（AVPlayerLayer + 自绘控制栏），见 IOSPlayerSurface.swift。
#if os(macOS)
import AppKit
import AVFoundation
import SwiftUI

// MARK: - 配置

/// 自绘控制栏的输入：展示所需状态 + 宿主动作闭包。
struct PlayerBarConfig {
    /// 直播流没有时间轴，改显示"直播"徽标
    var isLive = false
    /// 弹幕开关状态；nil 表示这个播放器没有弹幕层（直播），不显示按钮
    var danmakuEnabled: Bool?
    /// 清晰度列表；空表示不显示画质入口（直播）
    var qualities: [PlayerController.Quality] = []
    var currentQualityId: Int?
    /// 当前倍速（同步自 PlayerController，避免切清晰度/重建控制栏时被覆盖回 1.0×）
    var speed: Float = 1
    /// 空降助手在进度条上要画的片段标记（空 = 不画）
    var sponsorMarkers: [SponsorMarker] = []
    /// 空降提示卡片；nil = 不显示
    var sponsorNotice: SponsorNotice?
    /// 在线人数文案（如 "9.4万+"）
    var onlineText: String?
    /// CC 外挂字幕轨道列表与当前选中轨
    var subtitles: [VideoSubtitleTrack] = []
    var currentSubtitleId: String?
    var subtitleCues: [VideoSubtitleCue] = []
    /// 视频章节列表
    var chapters: [VideoChapter] = []
    /// 官方 PBP / 弹幕密度归一化曲线（0...1）
    var danmakuHeatmap: [CGFloat] = []
    var onSelectSubtitle: @MainActor (VideoSubtitleTrack?) -> Void = { _ in }
    var onSponsorUndo: @MainActor () -> Void = {}
    var onSponsorDismiss: @MainActor () -> Void = {}
    var onTogglePlay: @MainActor () -> Void = {}
    var onSeek: @MainActor (Double) -> Void = { _ in }
    var onSkip: @MainActor (Double) -> Void = { _ in }
    var onToggleDanmaku: @MainActor () -> Void = {}
    var onSelectQuality: @MainActor (PlayerController.Quality) -> Void = { _ in }
    var onSetSpeed: @MainActor (Float) -> Void = { _ in }
}

// MARK: - 状态中枢

/// macOS 自绘控制栏与字幕/OSD 状态中枢。
///
/// 改用 `AVPlayer.addPeriodicTimeObserver`（仅在窗口可见时运行），替代原先切走标签仍 4Hz 空转的 Timer。
@MainActor
final class PlayerBarModel: ObservableObject {
    // MARK: 宿主推入的状态
    @Published private(set) var isLive = false
    @Published private(set) var hasDanmakuToggle = false
    @Published private(set) var danmakuEnabled = true
    @Published private(set) var qualities: [PlayerController.Quality] = []
    @Published private(set) var currentQualityId: Int?
    @Published private(set) var sponsorMarkers: [SponsorMarker] = []
    @Published private(set) var sponsorNotice: SponsorNotice?
    @Published private(set) var onlineText: String?
    @Published private(set) var subtitles: [VideoSubtitleTrack] = []
    @Published private(set) var currentSubtitleId: String?
    @Published private(set) var chapters: [VideoChapter] = []
    @Published private(set) var danmakuHeatmap: [CGFloat] = []
    @Published private(set) var activeSubtitleText: String?
    @Published var supportsPictureInPicture = false

    // MARK: 从 AVPlayer 读出的状态
    @Published private(set) var position: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var isFullscreen = false
    @Published private(set) var speed: Float = 1
    @Published private(set) var volume: Float = 1
    @Published private(set) var isMuted = false

    // MARK: 交互状态
    @Published private(set) var isScrubbing = false
    @Published private(set) var scrubPreview: Double?
    @Published private(set) var hoverFraction: Double?
    @Published private(set) var isBarVisible = true
    @Published private(set) var isPanelOpen = false
    @Published private(set) var osdText: String?
    @Published private(set) var osdSymbol: String?

    private static let volumeKey = "macPlayerVolume"
    private static let hideDelay: Double = 2.5

    var onToggleFullscreen: @MainActor () -> Void = {}
    var onTogglePictureInPicture: @MainActor () -> Void = {}
    var onSponsorUndo: @MainActor () -> Void = {}
    var onSponsorDismiss: @MainActor () -> Void = {}

    private var config = PlayerBarConfig()
    private var subtitleCues: [VideoSubtitleCue] = []
    private weak var player: AVPlayer?
    private weak var observedPlayer: AVPlayer?
    private var timeObserverToken: Any?
    private var statusObservation: NSKeyValueObservation?
    private var hideTask: Task<Void, Never>?
    private var osdTask: Task<Void, Never>?
    private var hoveringBar = false
    private var isInWindow = false
    private var lastNonZeroVolume: Float = 1

    init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.volumeKey) != nil {
            let saved = Float(defaults.double(forKey: Self.volumeKey))
            let clamped = min(max(saved, 0), 1)
            volume = clamped
            if clamped > 0.01 { lastNonZeroVolume = clamped }
        }
    }

    // MARK: - 生命周期

    func bind(player: AVPlayer?) {
        let changed = self.player !== player
        if changed {
            detachTimeObserver()
            self.player = player
            if let player {
                player.biliDefaultRate = speed
                player.volume = isMuted ? 0 : volume
                player.isMuted = isMuted
            }
        }
        if isInWindow {
            attachTimeObserverIfNeeded()
        }
        if changed {
            refresh()
            pokeActivity()
        }
    }

    func setFullscreen(_ fullscreen: Bool) {
        isFullscreen = fullscreen
        pokeActivity()
    }

    func setInWindow(_ inWindow: Bool) {
        isInWindow = inWindow
        if inWindow {
            attachTimeObserverIfNeeded()
            refresh()
        } else {
            hideTask?.cancel()
            hideTask = nil
            detachTimeObserver()
        }
    }

    func apply(_ config: PlayerBarConfig) {
        self.config = config
        if isLive != config.isLive { isLive = config.isLive }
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
        if sponsorNotice != config.sponsorNotice { sponsorNotice = config.sponsorNotice }
        if onlineText != config.onlineText { onlineText = config.onlineText }
        if subtitles != config.subtitles { subtitles = config.subtitles }
        if currentSubtitleId != config.currentSubtitleId { currentSubtitleId = config.currentSubtitleId }
        if subtitleCues != config.subtitleCues {
            subtitleCues = config.subtitleCues
            updateSubtitleCaption(at: position)
        }
        if chapters != config.chapters { chapters = config.chapters }
        if danmakuHeatmap != config.danmakuHeatmap { danmakuHeatmap = config.danmakuHeatmap }
    }

    private func attachTimeObserverIfNeeded() {
        guard timeObserverToken == nil, let player else { return }
        observedPlayer = player
        let interval = CMTime(seconds: 0.2, preferredTimescale: 600)
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refresh()
            }
        }
        statusObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in
                self?.refresh()
            }
        }
    }

    private func detachTimeObserver() {
        if let token = timeObserverToken {
            observedPlayer?.removeTimeObserver(token)
            timeObserverToken = nil
        }
        observedPlayer = nil
        statusObservation?.invalidate()
        statusObservation = nil
    }

    deinit {
        hideTask?.cancel()
        osdTask?.cancel()
        if let token = timeObserverToken {
            observedPlayer?.removeTimeObserver(token)
        }
        statusObservation?.invalidate()
    }

    private func refresh() {
        guard let player else { return }
        let playing = player.timeControlStatus == .playing
        if isPlaying != playing {
            isPlaying = playing
        }
        if !playing, !isScrubbing, !isBarVisible {
            isBarVisible = true
        }
        let seconds = player.currentTime().seconds
        if seconds.isFinite {
            let clamped = max(seconds, 0)
            updateSubtitleCaption(at: clamped)
            if (isBarVisible || isScrubbing), !isScrubbing, abs(position - clamped) >= 0.05 {
                position = clamped
            }
        }
        if (isBarVisible || isScrubbing), let item = player.currentItem {
            let total = item.duration.seconds
            let normalized = (total.isFinite && total > 0) ? total : 0
            if abs(duration - normalized) >= 0.05 {
                duration = normalized
            }
        }
    }

    private func updateSubtitleCaption(at seconds: Double) {
        let next = VideoMetaService.activeCueText(in: subtitleCues, at: seconds)
        if activeSubtitleText != next {
            activeSubtitleText = next
        }
    }

    // MARK: - 控制栏显隐与 OSD

    func pokeActivity() {
        if !isBarVisible { isBarVisible = true }
        hideTask?.cancel()
        hideTask = Task { @MainActor [weak self] in
            await Task.biliSleep(seconds: Self.hideDelay)
            guard !Task.isCancelled else { return }
            self?.hideIfIdle()
        }
    }

    func mouseLeftPlayer() {
        hoverFraction = nil
        hideTask?.cancel()
        hideTask = nil
        hideIfIdle()
    }

    func setHoveringBar(_ hovering: Bool) {
        hoveringBar = hovering
        if !hovering { hoverFraction = nil }
        if hovering { pokeActivity() }
    }

    func setHoverFraction(_ fraction: Double?) {
        hoverFraction = fraction.map { min(max($0, 0), 1) }
    }

    func setPanelOpen(_ open: Bool) {
        isPanelOpen = open
        pokeActivity()
    }

    private func hideIfIdle() {
        guard isPlaying, !isScrubbing, !hoveringBar, !isPanelOpen else { return }
        isBarVisible = false
        if isFullscreen {
            NSCursor.setHiddenUntilMouseMoves(true)
        }
    }

    func showOSD(_ text: String, systemImage: String) {
        osdTask?.cancel()
        osdSymbol = systemImage
        withAnimation(.snappy(duration: 0.16)) {
            osdText = text
        }
        osdTask = Task { @MainActor [weak self] in
            await Task.biliSleep(seconds: 0.95)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                self?.osdText = nil
                self?.osdSymbol = nil
            }
        }
    }

    // MARK: - 播放控制

    var hasTimeline: Bool { !isLive }
    var displayPosition: Double { scrubPreview ?? position }

    func togglePlay(showFeedback: Bool = false) {
        config.onTogglePlay()
        if showFeedback {
            let willPlay = !isPlaying
            showOSD(willPlay ? "播放" : "暂停", systemImage: willPlay ? "play.fill" : "pause.fill")
        }
        pokeActivity()
        Task { @MainActor [weak self] in self?.refresh() }
    }

    func beginScrub() {
        isScrubbing = true
        scrubPreview = position
    }

    func updateScrub(_ value: Double) {
        isScrubbing = true
        scrubPreview = min(max(value, 0), max(duration, 1))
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

    func seek(to seconds: Double, showFeedback: Bool = false) {
        let target = min(max(seconds, 0), duration > 0 ? duration : max(seconds, 0))
        position = target
        config.onSeek(target)
        if showFeedback {
            showOSD(Formatters.duration(Int(target)), systemImage: "arrow.right.to.line")
        }
        pokeActivity()
    }

    func skip(by seconds: Double) {
        config.onSkip(seconds)
        let label = seconds >= 0 ? "+\(Int(seconds))s" : "\(Int(seconds))s"
        showOSD(label, systemImage: seconds >= 0 ? "goforward.15" : "gobackward.15")
        pokeActivity()
    }

    func setSpeed(_ newSpeed: Float, showFeedback: Bool = false) {
        let clamped = min(max(newSpeed, 0.5), 3.0)
        speed = clamped
        config.onSetSpeed(clamped)
        if let player {
            player.biliDefaultRate = clamped
            if player.timeControlStatus == .playing {
                player.rate = clamped
            }
        }
        if showFeedback {
            showOSD(PlayerController.speedText(clamped), systemImage: "gauge")
        }
        pokeActivity()
    }

    func stepSpeed(delta: Int) {
        let options = PlayerController.speedOptions
        let currentIdx = options.enumerated().min(by: { abs($0.element - speed) < abs($1.element - speed) })?.offset ?? 0
        let nextIdx = min(max(currentIdx + delta, 0), options.count - 1)
        setSpeed(options[nextIdx], showFeedback: true)
    }

    func setVolume(_ newVolume: Float, showFeedback: Bool = false) {
        let clamped = min(max(newVolume, 0), 1)
        volume = clamped
        if clamped > 0.01 {
            lastNonZeroVolume = clamped
            if isMuted { isMuted = false }
        } else {
            isMuted = true
        }
        player?.volume = isMuted ? 0 : clamped
        player?.isMuted = isMuted
        PlaybackMenuState.shared.setMuted(isMuted)
        UserDefaults.standard.set(Double(clamped), forKey: Self.volumeKey)
        if showFeedback {
            let pct = Int((isMuted ? 0 : clamped) * 100)
            showOSD("音量 \(pct)%", systemImage: volumeSymbolName)
        }
        pokeActivity()
    }

    func adjustVolume(by delta: Float) {
        let base = isMuted ? 0 : volume
        setVolume(base + delta, showFeedback: true)
    }

    func toggleMute() {
        isMuted.toggle()
        if !isMuted && volume <= 0.01 {
            volume = lastNonZeroVolume > 0.01 ? lastNonZeroVolume : 0.8
        }
        player?.isMuted = isMuted
        player?.volume = isMuted ? 0 : volume
        PlaybackMenuState.shared.setMuted(isMuted)
        showOSD(isMuted ? "静音" : "音量 \(Int(volume * 100))%", systemImage: volumeSymbolName)
        pokeActivity()
    }

    var volumeSymbolName: String {
        if isMuted || volume <= 0.001 { return "speaker.slash.fill" }
        if volume < 0.35 { return "speaker.wave.1.fill" }
        if volume < 0.7 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }

    func toggleDanmaku() {
        config.onToggleDanmaku()
        danmakuEnabled.toggle()
        showOSD(danmakuEnabled ? "弹幕已开" : "弹幕已关",
                systemImage: danmakuEnabled ? "text.bubble.fill" : "text.bubble")
        pokeActivity()
    }

    func selectQuality(_ quality: PlayerController.Quality) {
        config.onSelectQuality(quality)
        pokeActivity()
    }

    func selectSubtitle(_ track: VideoSubtitleTrack?) {
        currentSubtitleId = track?.id
        config.onSelectSubtitle(track)
        showOSD(track?.lanDoc ?? "字幕已关", systemImage: "captions.bubble")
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

// MARK: - 控制栏 + 字幕 + OSD 组合叠加视图

struct PlayerOverlayChromeView: View {
    @ObservedObject var model: PlayerBarModel

    var body: some View {
        ZStack(alignment: .bottom) {
            // 顶部左侧在线人数仅在全屏模式下浮在画面内（非全屏移至视频外下方工具栏）
            if model.isFullscreen, model.isBarVisible, let online = model.onlineText, !online.isEmpty {
                VStack {
                    HStack {
                        PlayerOnlineBadge(text: online)
                            .padding(.top, 14)
                            .padding(.leading, 14)
                        Spacer()
                    }
                    Spacer()
                }
                .transition(.opacity)
            }

            // 画面中央音量 / 倍速 / 快进 OSD 玻璃胶囊
            if let osdText = model.osdText {
                VStack {
                    Spacer()
                    HStack(spacing: 8) {
                        if let symbol = model.osdSymbol {
                            Image(systemName: symbol)
                                .font(.system(size: 16, weight: .semibold))
                        }
                        Text(osdText)
                            .font(.system(size: 15, weight: .semibold))
                            .monospacedDigit()
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(.black.opacity(0.62), in: Capsule(style: .continuous))
                    .environment(\.colorScheme, .dark)
                    Spacer()
                }
                .allowsHitTesting(false)
                .transition(.opacity.combined(with: .scale(scale: 0.94)))
            }

            // 原生画面底部 CC 字幕浮层（常驻可见，自动随控制栏显隐避让）
            SubtitleCaptionOverlay(
                text: model.activeSubtitleText,
                isFullscreen: model.isFullscreen,
                isBarShown: model.isBarVisible
            )

            // 底部控制栏：显式 VStack + Spacer 锚死在底边（修复非全屏无全高兄弟时被 .frame 居中飞到半空）
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                if model.isBarVisible {
                    PlayerControlBar(model: model)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 14)
                        .frame(maxWidth: 740)
                        .transition(.opacity.combined(with: .offset(y: 6)))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
        .animation(.easeOut(duration: 0.18), value: model.isBarVisible)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }
}

// MARK: - 控制栏 UI

struct PlayerControlBar: View {
    @ObservedObject var model: PlayerBarModel
    @State private var showDanmakuSettings = false
    @State private var showChapterPopover = false
    @State private var showSubtitlePopover = false
    @State private var showSpeedPopover = false
    @State private var showQualityPopover = false
    @State private var hoveringVolume = false

    private var anyPopoverOpen: Bool {
        showDanmakuSettings || showChapterPopover || showSubtitlePopover || showSpeedPopover || showQualityPopover
    }

    private var activePreviewFraction: Double? {
        if model.isScrubbing, model.duration > 0 {
            return min(max(model.displayPosition / model.duration, 0), 1)
        }
        return model.hoverFraction
    }

    private var previewSeconds: Double? {
        guard model.duration > 0, let f = activePreviewFraction else { return nil }
        return model.duration * f
    }

    private var previewChapterTitle: String? {
        guard let seconds = previewSeconds else { return nil }
        return VideoMetaService.activeChapter(in: model.chapters, at: seconds)?.title
    }

    var body: some View {
        Group {
            if model.isFullscreen {
                // 全屏模式：完整多功能悬浮玻璃控制条（所有功能都在画面底部一键可达）
                VStack(spacing: 7) {
                    if model.hasTimeline {
                        progressRow
                    }
                    fullscreenActionRow
                }
            } else {
                // 非全屏模式：极简播放条——只保留播放/暂停按钮与分段进度条，
                // 其余功能（在线人数/清晰度/倍速/字幕/章节/静音/弹幕/画中画/全屏）统一放在画面下方外置栏
                HStack(spacing: 10) {
                    playPauseButton
                    if model.hasTimeline {
                        progressRow
                    } else {
                        liveBadge
                        Spacer(minLength: 0)
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .padding(.horizontal, 14)
        .padding(.vertical, model.isFullscreen ? 9 : 7)
        .background {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.black.opacity(0.42))
                .biliGlass(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        // 高能波形与时间/章节提示浮在控制栏正上方（与 iOS 完全一致），
        // 无大面积背景、不撑高控制栏胶囊。
        .overlay(alignment: .top) {
            if model.hasTimeline,
               let seconds = previewSeconds,
               (!model.danmakuHeatmap.isEmpty || previewChapterTitle != nil || model.hoverFraction != nil) {
                VStack(spacing: 4) {
                    HStack(spacing: 5) {
                        Text(Formatters.duration(Int(seconds)))
                            .font(.caption2.weight(.semibold))
                            .monospacedDigit()
                        if let chapter = previewChapterTitle {
                            Text("· \(chapter)")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.88))
                                .lineLimit(1)
                        }
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.black.opacity(0.68), in: Capsule(style: .continuous))

                    if !model.danmakuHeatmap.isEmpty {
                        DanmakuHeatmapWave(values: model.danmakuHeatmap,
                                           progress: CGFloat(activePreviewFraction ?? 0))
                            .frame(height: 22)
                            .padding(.leading, model.isFullscreen ? 72 : 112)
                            .padding(.trailing, 72)
                    }
                }
                .offset(y: model.danmakuHeatmap.isEmpty ? -30 : -52)
                .allowsHitTesting(false)
                .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottom)))
            }
        }
        .onHover { model.setHoveringBar($0) }
        // 全屏控制栏贴在屏幕底边，所有弹出卡片统一从按钮上边缘顺滑向上展开，绝不翻转闪跳
        .anchoredCardPopover(isPresented: $showDanmakuSettings, direction: .up) {
            DanmakuSettingsCard()
        }
        .biliOnChange(of: anyPopoverOpen) { _, open in
            model.setPanelOpen(open)
        }
    }

    private var playPauseButton: some View {
        Button {
            model.togglePlay()
        } label: {
            Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: 12, weight: .semibold))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 26, height: 22)
        }
        .controlPill()
        .help(model.isPlaying ? "暂停（空格 / K）" : "播放（空格 / K）")
    }

    private var fullscreenActionRow: some View {
        HStack(spacing: 6) {
            playPauseButton

            if model.hasTimeline {
                volumeControl
            } else {
                liveBadge
            }

            Spacer(minLength: 8)

            if !model.chapters.isEmpty {
                chapterMenu
            }

            if !model.subtitles.isEmpty {
                subtitleMenu
            }

            if model.hasTimeline {
                speedButton
            }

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

                Button {
                    showDanmakuSettings.toggle()
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 24, height: 22)
                }
                .controlPill()
                .help("弹幕设置")
            }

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

            Button {
                model.toggleFullscreen()
            } label: {
                Image(systemName: "arrow.down.right.and.arrow.up.left")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 24, height: 22)
            }
            .controlPill()
            .help("退出全屏（⌘F / Esc）")
        }
    }

    // MARK: 进度排（章节分段 + 悬停预览 + 点击直跳 + 拖动）

    private var progressRow: some View {
        HStack(spacing: 10) {
            Text(Formatters.duration(Int(model.displayPosition)))
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .frame(width: 48, alignment: .leading)

            MacSegmentedScrubBar(
                value: model.displayPosition,
                duration: max(model.duration, 1),
                markers: model.sponsorMarkers,
                chapters: model.chapters,
                onHoverFraction: { model.setHoverFraction($0) },
                onBegin: { model.beginScrub() },
                onChange: { model.updateScrub($0) },
                onEnd: { model.endScrub() }
            )
            .frame(height: 18)

            Text(Formatters.duration(Int(model.duration)))
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 48, alignment: .trailing)
        }
    }

    // MARK: 音量滑块与静音

    private var volumeControl: some View {
        HStack(spacing: 4) {
            Button {
                model.toggleMute()
            } label: {
                Image(systemName: model.volumeSymbolName)
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 24, height: 22)
            }
            .controlPill()
            .help(model.isMuted ? "取消静音（M）" : "静音（M）")

            if hoveringVolume {
                Slider(
                    value: Binding(
                        get: { Double(model.isMuted ? 0 : model.volume) },
                        set: { model.setVolume(Float($0)) }
                    ),
                    in: 0...1
                )
                .controlSize(.mini)
                .frame(width: 68)
                .tint(.white)
                .transition(.opacity.combined(with: .scale(scale: 0.85, anchor: .leading)))
            }
        }
        .onHover { hovering in
            withAnimation(.snappy(duration: 0.18)) {
                hoveringVolume = hovering
            }
        }
    }

    private var liveBadge: some View {
        HStack(spacing: 5) {
            Circle().fill(.red).frame(width: 6, height: 6)
            Text("直播").font(.system(size: 11, weight: .semibold))
        }
    }

    // MARK: 章节 / 字幕 / 倍速 / 画质弹出卡片（与弹幕设置同款样式）

    private var chapterMenu: some View {
        Button {
            showChapterPopover.toggle()
        } label: {
            Image(systemName: "list.bullet")
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 24, height: 22)
        }
        .controlPill()
        .help("视频章节")
        .anchoredCardPopover(isPresented: $showChapterPopover, direction: .up) {
            PlayerOptionCardPopover(
                title: "视频章节",
                systemImage: "list.bullet",
                items: model.chapters,
                itemTitle: { $0.title },
                itemSubtitle: { Formatters.duration(Int($0.from)) },
                isSelected: { VideoMetaService.activeChapter(in: model.chapters, at: model.position)?.id == $0.id },
                onSelect: { chapter in
                    showChapterPopover = false
                    model.seek(to: chapter.from, showFeedback: true)
                },
                width: 276
            )
        }
    }

    private var subtitleMenu: some View {
        let items: [PlayerChoiceItem<VideoSubtitleTrack?>] = [
            PlayerChoiceItem(id: "__off__", title: "关闭字幕", value: nil)
        ] + model.subtitles.map {
            PlayerChoiceItem(id: $0.id, title: $0.lanDoc, value: $0)
        }
        return Button {
            showSubtitlePopover.toggle()
        } label: {
            Image(systemName: model.currentSubtitleId != nil ? "captions.bubble.fill" : "captions.bubble")
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 24, height: 22)
        }
        .controlPill()
        .help("字幕")
        .anchoredCardPopover(isPresented: $showSubtitlePopover, direction: .up) {
            PlayerOptionCardPopover(
                title: "CC 字幕",
                systemImage: "captions.bubble",
                items: items,
                itemTitle: { $0.title },
                isSelected: { choice in
                    model.currentSubtitleId == choice.value?.id
                },
                onSelect: { choice in
                    showSubtitlePopover = false
                    model.selectSubtitle(choice.value)
                },
                width: 220
            )
        }
    }

    private var speedButton: some View {
        let items: [PlayerChoiceItem<Float>] = PlayerController.speedOptions.map {
            PlayerChoiceItem(id: "\($0)", title: PlayerController.speedText($0), value: $0)
        }
        return Button {
            showSpeedPopover.toggle()
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "gauge")
                    .font(.system(size: 10, weight: .semibold))
                Text(PlayerController.speedText(model.speed))
                    .font(.system(size: 11, weight: .semibold))
                    .monospacedDigit()
            }
            .frame(height: 22)
        }
        .fixedSize()
        .controlPill()
        .help("播放速度（Z/X/C）")
        .anchoredCardPopover(isPresented: $showSpeedPopover, direction: .up) {
            PlayerOptionCardPopover(
                title: "播放速度",
                systemImage: "gauge",
                items: items,
                itemTitle: { $0.title },
                isSelected: { abs($0.value - model.speed) < 0.01 },
                onSelect: { choice in
                    showSpeedPopover = false
                    model.setSpeed(choice.value, showFeedback: true)
                },
                width: 200
            )
        }
    }

    private var qualityMenu: some View {
        Button {
            showQualityPopover.toggle()
        } label: {
            Text(currentQualityName ?? "画质")
                .font(.system(size: 11, weight: .semibold))
                .frame(height: 22)
        }
        .fixedSize()
        .controlPill()
        .help("清晰度")
        .anchoredCardPopover(isPresented: $showQualityPopover, direction: .up) {
            PlayerOptionCardPopover(
                title: "清晰度",
                systemImage: "sparkles.tv",
                items: model.qualities,
                itemTitle: { $0.name },
                isSelected: { $0.id == model.currentQualityId },
                onSelect: { quality in
                    showQualityPopover = false
                    model.selectQuality(quality)
                },
                width: 228
            )
        }
    }

    private var currentQualityName: String? {
        guard let id = model.currentQualityId else { return nil }
        return model.qualities.first { $0.id == id }?.name
    }
}

// MARK: - 按钮样式

private struct ControlPill: ViewModifier {
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 5)
            .frame(height: 24)
            .background {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(.primary.opacity(hovering ? 0.14 : 0.001))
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

/// macOS 章节分段进度条（支持悬停高亮、章节间隙分段、内嵌空降色块、点击直跳与拖动 scrub）。
private struct MacSegmentedScrubBar: View {
    let value: Double
    let duration: Double
    let markers: [SponsorMarker]
    let chapters: [VideoChapter]
    let onHoverFraction: (Double?) -> Void
    let onBegin: () -> Void
    let onChange: (Double) -> Void
    let onEnd: () -> Void

    @State private var isDragging = false
    @State private var isHovering = false

    private var progress: CGFloat {
        guard duration > 0 else { return 0 }
        return CGFloat(min(max(value / duration, 0), 1))
    }

    var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            let active = isDragging || isHovering
            let trackHeight: CGFloat = isDragging ? 7 : (isHovering ? 6 : 4)
            let thumbDiameter: CGFloat = active ? 12 : 0
            let filledWidth = width * progress

            ZStack(alignment: .leading) {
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

                    // 章节自动分段：在每个章节起点切开一条清晰间隙（与 iOS / YouTube 分段条一致）
                    if chapters.count > 1 && duration > 0 {
                        ForEach(chapters.dropFirst()) { chapter in
                            let frac = min(max(chapter.from / duration, 0), 1)
                            Rectangle()
                                .fill(.black.opacity(0.75))
                                .frame(width: 2.5, height: trackHeight + 1)
                                .offset(x: width * CGFloat(frac) - 1.25)
                        }
                    }
                }
                .frame(height: trackHeight)
                .clipShape(Capsule(style: .continuous))
                .animation(.snappy(duration: 0.16), value: trackHeight)

                if thumbDiameter > 0 {
                    Circle()
                        .fill(.white)
                        .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                        .frame(width: thumbDiameter, height: thumbDiameter)
                        .offset(x: min(max(filledWidth - thumbDiameter / 2, 0), max(width - thumbDiameter, 0)))
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let loc):
                    if !isHovering { isHovering = true }
                    onHoverFraction(min(max(loc.x / width, 0), 1))
                case .ended:
                    isHovering = false
                    if !isDragging { onHoverFraction(nil) }
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        let fraction = min(max(gesture.location.x / width, 0), 1)
                        if !isDragging {
                            withAnimation(.snappy(duration: 0.14)) {
                                isDragging = true
                            }
                            onBegin()
                        }
                        onHoverFraction(fraction)
                        onChange(Double(fraction) * duration)
                    }
                    .onEnded { gesture in
                        let fraction = min(max(gesture.location.x / width, 0), 1)
                        onChange(Double(fraction) * duration)
                        onEnd()
                        withAnimation(.snappy(duration: 0.18)) {
                            isDragging = false
                        }
                        if !isHovering { onHoverFraction(nil) }
                    }
            )
        }
    }
}

// MARK: - 承载层

/// 挂在 `contentOverlayView` 里的控制层宿主（包含底部控制栏、CC 字幕、中央 OSD 与在线徽标）。
final class PlayerControlsHostView: NSView {
    private let model: PlayerBarModel
    private let overlayView: NSHostingView<PlayerOverlayChromeView>
    private var trackingArea: NSTrackingArea?
    private var singleClickTask: Task<Void, Never>?

    init(model: PlayerBarModel) {
        self.model = model
        self.overlayView = NSHostingView(rootView: PlayerOverlayChromeView(model: model))
        super.init(frame: .zero)

        overlayView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(overlayView)
        NSLayoutConstraint.activate([
            overlayView.leadingAnchor.constraint(equalTo: leadingAnchor),
            overlayView.trailingAnchor.constraint(equalTo: trailingAnchor),
            overlayView.topAnchor.constraint(equalTo: topAnchor),
            overlayView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        singleClickTask?.cancel()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let inWindow = (window != nil)
        model.setInWindow(inWindow)
        if inWindow {
            window?.acceptsMouseMovedEvents = true
        } else {
            singleClickTask?.cancel()
            singleClickTask = nil
        }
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
        // 点击播放画面时释放输入框焦点（如侧栏搜索框 / 评论框），确保空格/方向键立刻恢复可用
        if let responder = window?.firstResponder as? NSView,
           (responder as? NSTextView)?.isEditable == true || (responder as? NSTextField)?.isEditable == true {
            window?.makeFirstResponder(nil)
        }
        let loc = convert(event.locationInWindow, from: nil)
        // 控制栏区域留给内部按钮/滑块处理
        if model.isBarVisible && loc.y < 120 {
            super.mouseDown(with: event)
            return
        }
        if event.clickCount == 2 {
            singleClickTask?.cancel()
            singleClickTask = nil
            model.toggleFullscreen()
            return
        }
        if event.clickCount == 1 {
            singleClickTask?.cancel()
            singleClickTask = Task { @MainActor [weak self] in
                await Task.biliSleep(seconds: 0.22)
                guard !Task.isCancelled else { return }
                self?.model.togglePlay(showFeedback: true)
            }
            return
        }
        super.mouseDown(with: event)
    }
}
#endif
