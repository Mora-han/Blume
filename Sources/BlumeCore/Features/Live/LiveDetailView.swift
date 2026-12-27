#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif
import SwiftUI

/// 直播路由：由直播卡片/列表/动态直播卡点击进入，携带直播间基础信息做首屏展示。
struct LiveRoute: Hashable {
    let roomId: Int
    let uname: String?
    let face: String?
    let title: String?
    let cover: String?

    init(roomId: Int, uname: String? = nil, face: String? = nil, title: String? = nil, cover: String? = nil) {
        self.roomId = roomId
        self.uname = uname
        self.face = face
        self.title = title
        self.cover = cover
    }

    init(room: LiveRoomCard) {
        roomId = room.roomid
        uname = room.uname
        face = room.face
        title = room.title
        cover = room.cover
    }
}

/// 直播间详情页：1:1 对齐视频播放页（`VideoDetailView`）的 iPadOS 26 / iOS 26 / macOS 架构。
///
/// - **宽屏（iPad / 宽窗 macOS）**：左栏「20pt 同心圆角直播画面 + 分组信息卡片」、中间可拖动分栏抓手、
///   右栏「22pt 悬浮圆角检视器（顶部原生分段切换：实时弹幕 / 更多直播）」；
/// - **竖屏（iPhone / 窄 iPad）**：全宽贴顶画面 + 吸顶三段原生切换「弹幕 / 简介 / 更多直播」；
/// - **功能完整对齐**：画面实时飘屏弹幕（支持开关与弹幕设置）、直播清晰度自由切换、多 CDN 自动容灾、
///   一键刷新直播流、进场刷屏过滤、回到底部浮钮、关注主播、复制分享链接与更多热门直播推荐。
struct LiveDetailView: View {
    let route: LiveRoute

    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var session: SessionStore
    @EnvironmentObject private var tabVisibility: TabVisibility
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// iPhone 横屏（垂直紧凑）：全屏期间刻意不算紧凑，防止切换视图树拆毁全屏控制器。
    private var isCompactHeight: Bool {
        verticalSizeClass == .compact && !PlayerPresentationState.shared.isFullscreen
    }

    @StateObject private var model = LivePlayerModel()
    /// 刻意不用 `@StateObject`：避免高频弹幕 WebSocket 每次冲刷都触发整棵 `LiveDetailView` 重绘。
    /// 所有 UI 订阅全部下沉到叶子视图（`LiveChatPanel`、`LiveDanmakuStatusLabel`、`LiveDanmakuBridge`）。
    @State private var danmaku: LiveDanmakuEngine
    /// 画面飘屏弹幕引擎：与视频播放页共用同一套无重影 2-pass CoreText 渲染管线。
    @State private var overlayDanmaku = DanmakuEngine()

    @AppStorage("danmakuEnabled") private var danmakuEnabled = true
    @AppStorage("danmakuOpacity") private var danmakuOpacity = DanmakuSettings.default.opacity
    @AppStorage("danmakuFontScale") private var danmakuFontScale = DanmakuSettings.default.fontScale
    @AppStorage("danmakuFullscreenScale") private var danmakuFullscreenScale = DanmakuSettings.default.fullscreenScale
    @AppStorage("danmakuDisplayArea") private var danmakuDisplayArea = DanmakuSettings.default.displayArea.rawValue
    @AppStorage("danmakuShowsFloating") private var danmakuShowsFloating = DanmakuSettings.default.showsFloating
    @AppStorage("danmakuShowsTop") private var danmakuShowsTop = DanmakuSettings.default.showsTop
    @AppStorage("danmakuShowsBottom") private var danmakuShowsBottom = DanmakuSettings.default.showsBottom
    @AppStorage("danmakuAllowsOverlap") private var danmakuAllowsOverlap = DanmakuSettings.default.allowsOverlap
    /// 与视频详情页共享同一套右栏自定义宽度比例，保持跨页一致。
    @AppStorage("videoDetailRightColumnRatio") private var savedRightColumnRatio: Double = 0
    /// 聊天室隐藏「xxx 进入了直播间」进场刷屏提示
    @AppStorage("liveHideWelcomeMessages") private var hideWelcomeMessages = false

    private enum SidePanelTab: Int, CaseIterable, Identifiable {
        case chat = 0
        case more = 1
        var id: Int { rawValue }
    }
    @State private var sidePanelTab: SidePanelTab = .chat

    #if os(iOS)
    private enum PortraitTab: Int, CaseIterable, Identifiable {
        case chat = 0
        case info = 1
        case more = 2
        var id: Int { rawValue }
    }
    @State private var portraitTab: PortraitTab = .chat
    #endif

    // 两栏自适应与拖动状态（与 VideoDetailView 同一套回差与防抖机制）
    @State private var isWideLayout = false
    @State private var hasMeasuredLayout = false
    @State private var liveRightColumnWidth: CGFloat?
    @State private var dragStartRightWidth: CGFloat?
    @State private var isDraggingSplitDivider = false
    @State private var splitBoundHitCount = 0
    @State private var wasAtSplitBound = false
    #if os(macOS)
    @State private var isHoveringSplitDivider = false
    @State private var didPushSplitCursor = false
    #endif

    @State private var navBaseCount = 0
    @State private var visibilityBaseline: Bool?
    @State private var detail: LiveRoomDetail?
    @State private var anchorName: String?
    @State private var anchorFace: String?
    @State private var recommendedRooms: [LiveRoomCard] = []
    @State private var isLoading = true
    @State private var isDetailLoadInFlight = false
    @State private var errorMessage: String?
    @State private var danmakuDraft = ""
    @State private var isSendingDanmaku = false
    @State private var showLogin = false
    @State private var sendError: String?
    @State private var isFollowingAnchor = false
    @State private var relationLoaded = false
    @State private var showUnfollowConfirm = false
    @State private var isDescExpanded = false
    @State private var copiedLinkToast = false
    /// 记录最后一次注入飘屏弹幕的消息 id，避免重复发射
    @State private var lastShotMessageId = 0

    init(route: LiveRoute) {
        self.route = route
        _danmaku = State(initialValue: LiveDanmakuEngine(roomId: route.roomId))
        _anchorName = State(initialValue: route.uname)
        _anchorFace = State(initialValue: route.face)
    }

    private var danmakuSettings: DanmakuSettings {
        DanmakuSettings(opacity: danmakuOpacity,
                        fontScale: danmakuFontScale,
                        fullscreenScale: danmakuFullscreenScale,
                        displayArea: DanmakuDisplayArea(rawValue: danmakuDisplayArea) ?? .full,
                        showsFloating: danmakuShowsFloating,
                        showsTop: danmakuShowsTop,
                        showsBottom: danmakuShowsBottom,
                        allowsOverlap: danmakuAllowsOverlap)
    }

    private var currentRoomId: Int {
        detail?.roomId ?? route.roomId
    }

    private var currentTitle: String {
        if let title = detail?.title, !title.isEmpty { return title }
        if let title = route.title, !title.isEmpty { return title }
        return "直播间 \(currentRoomId)"
    }

    private var currentCover: String? {
        if let cover = detail?.userCover, !cover.isEmpty { return cover }
        if let cover = detail?.cover, !cover.isEmpty { return cover }
        if let cover = route.cover, !cover.isEmpty { return cover }
        return nil
    }

    private var currentOnlineText: String? {
        if let liveText = model.onlineText, !liveText.isEmpty {
            return liveText
        }
        if let online = detail?.online, online > 0 {
            return Formatters.count(online)
        }
        return nil
    }

    var body: some View {
        Group {
            if let errorMessage, detail == nil, model.player == nil {
                ScrollView {
                    LoadErrorView(message: errorMessage) {
                        await load()
                    }
                    .contentWidth()
                    .padding(24)
                }
            } else {
                // 首帧直接渲染完整直播间布局（带路由封面、标题与主播信息），彻底移除突兀的空白骨架页。
                content(detail)
            }
        }
        #if os(macOS)
        .navigationTitle(detail?.title ?? route.title ?? "直播间")
        #endif
        .task { await load() }
        .sheet(isPresented: $showLogin) { LoginView() }
        .alert("操作失败", isPresented: Binding(
            get: { sendError != nil },
            set: { if !$0 { sendError = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(sendError ?? "")
        }
        .onAppear {
            navBaseCount = router.path.count
        }
        .biliOnChange(of: router.path.count) { _, newCount in
            guard tabVisibility.isVisible else { return }
            if newCount > navBaseCount {
                closePlayback()
            } else if newCount == navBaseCount {
                Task { await load() }
            }
        }
        .onDisappear {
            guard !PlayerPresentationState.shared.isFullscreen else { return }
            closePlayback()
        }
        .onReceive(tabVisibility.$isVisible) { visible in
            guard let baseline = visibilityBaseline else {
                visibilityBaseline = visible
                return
            }
            guard baseline != visible else { return }
            visibilityBaseline = visible
            guard !PlayerPresentationState.shared.isFullscreen else { return }
            if visible {
                Task { await load() }
            } else {
                closePlayback()
            }
        }
        .background {
            LiveDanmakuBridge(engine: danmaku,
                              overlay: overlayDanmaku,
                              danmakuEnabled: danmakuEnabled,
                              model: model,
                              lastShotMessageId: $lastShotMessageId)
                .allowsHitTesting(false)
        }
        .biliOnChange(of: model.state) { _, newState in
            if newState == .ready {
                SystemMediaCenter.shared.bindLive(
                    model: model,
                    title: currentTitle,
                    artist: anchorName ?? "B站直播",
                    artworkURL: currentCover.flatMap { Formatters.https($0) }
                )
            }
        }
        .userActivity("com.mora.blume.viewLive", isActive: detail != nil) { activity in
            activity.title = detail?.title ?? route.title ?? "直播间"
            activity.isEligibleForHandoff = true
            activity.webpageURL = URL(string: "https://live.bilibili.com/\(currentRoomId)")
        }
    }

    // MARK: - 加载

    private func load() async {
        if let data = detail {
            if model.player == nil {
                await model.load(roomId: data.roomId)
            }
            await danmaku.connect()
            return
        }
        guard !isDetailLoadInFlight else { return }
        isDetailLoadInFlight = true
        isLoading = true
        errorMessage = nil

        // 首帧零等待：已知 route.roomId，立即并发拉流、连弹幕、拉房间详情与更多推荐直播！
        async let playerTask: Void = model.load(roomId: route.roomId)
        async let danmakuTask: Void = danmaku.connect()
        async let moreTask: Void = loadMoreLives(excluding: route.roomId)
        do {
            let data = try await LiveService().roomInfo(roomId: route.roomId)
            detail = data
            isLoading = false
            model.updateOnlineText(watchingText(data.online))
            async let anchorTask: Void = loadAnchorIfNeeded(uid: data.uid)
            _ = await (playerTask, danmakuTask, anchorTask, moreTask)
        } catch {
            errorMessage = error.localizedDescription
            _ = await (playerTask, danmakuTask, moreTask)
        }
        isLoading = false
        isDetailLoadInFlight = false
    }

    private func loadAnchorIfNeeded(uid: Int) async {
        guard (route.uname?.isEmpty ?? true) || (route.face?.isEmpty ?? true), uid > 0 else { return }
        if let anchor = try? await LiveService().anchorInfo(uid: uid) {
            if anchorName == nil || anchorName?.isEmpty == true {
                anchorName = anchor.info?.uname
            }
            if anchorFace == nil || anchorFace?.isEmpty == true {
                anchorFace = anchor.info?.face
            }
        }
    }

    private func loadMoreLives(excluding roomId: Int) async {
        if let list = try? await LiveService().recommend(page: 1, pageSize: 20) {
            recommendedRooms = list.filter { $0.roomid != roomId }
        }
    }

    /// 页面销毁/被覆盖时统一收尾：停流、断开弹幕并清理飘屏层。
    private func closePlayback() {
        SystemMediaCenter.shared.liveDidStop(model)
        model.stop()
        danmaku.disconnect()
        danmaku.reset()
        overlayDanmaku.reset()
        lastShotMessageId = 0
    }

    private func watchingText(_ online: Int) -> String? {
        guard online > 0 else { return nil }
        return Formatters.count(online)
    }

    // MARK: - 响应式两栏与分栏拖动（1:1 对齐 VideoDetailView）

    private static let twoColumnMinWidth: CGFloat = 820
    private static let twoColumnExitWidth: CGFloat = 780
    private static let twoColumnEnterWhitespace: CGFloat = 220
    private static let twoColumnExitWhitespace: CGFloat = 160

    private var layoutAnimation: Animation {
        reduceMotion ? .easeInOut(duration: 0.18) : Motion.layoutSwitch
    }

    private func shouldUseWideLayout(size: CGSize, currentlyWide: Bool) -> Bool {
        #if os(iOS)
        guard horizontalSizeClass == .regular else { return false }
        return size.width >= (currentlyWide ? Self.twoColumnExitWidth : Self.twoColumnMinWidth)
        #else
        guard size.width >= Self.twoColumnMinWidth else { return false }
        let stackedContentHeight = max(size.height - 24 - 18 - 360, 200)
        let stackedWidth = min(size.width - 48, LayoutMetrics.contentMaxWidth, stackedContentHeight * 16 / 9)
        let whitespace = size.width - stackedWidth
        return whitespace > (currentlyWide ? Self.twoColumnExitWhitespace : Self.twoColumnEnterWhitespace)
        #endif
    }

    private static func defaultRightColumnWidth(for width: CGFloat) -> CGFloat {
        #if os(iOS)
        return min(max(width * 0.36, 340), 430)
        #else
        return min(max(width * 0.38, 340), 480)
        #endif
    }

    private func rightColumnBounds(for totalWidth: CGFloat) -> ClosedRange<CGFloat> {
        let minRight: CGFloat = 280
        let minLeft: CGFloat = 420
        let maxByLeft = max(minRight, totalWidth - minLeft)
        let maxByRatio = max(minRight, totalWidth * 0.56)
        return minRight...min(maxByLeft, maxByRatio)
    }

    private func resolvedRightColumnWidth(for totalWidth: CGFloat) -> CGFloat {
        let bounds = rightColumnBounds(for: totalWidth)
        if let live = liveRightColumnWidth {
            return min(max(live, bounds.lowerBound), bounds.upperBound)
        }
        if savedRightColumnRatio > 0 {
            let preferred = totalWidth * CGFloat(savedRightColumnRatio)
            return min(max(preferred, bounds.lowerBound), bounds.upperBound)
        }
        let fallback = Self.defaultRightColumnWidth(for: totalWidth)
        return min(max(fallback, bounds.lowerBound), bounds.upperBound)
    }

    @ViewBuilder
    private func content(_ detail: LiveRoomDetail?) -> some View {
        GeometryReader { proxy in
            let target = shouldUseWideLayout(size: proxy.size, currentlyWide: isWideLayout)
            let wide = hasMeasuredLayout ? isWideLayout : target
            Group {
                if isCompactHeight, !wide {
                    compactContent(detail)
                } else {
                    adaptiveContent(detail, size: proxy.size, wide: wide)
                }
            }
            .biliOnChange(of: target, initial: true) { _, newValue in
                if !hasMeasuredLayout {
                    hasMeasuredLayout = true
                    isWideLayout = newValue
                } else if newValue != isWideLayout {
                    withAnimation(layoutAnimation) { isWideLayout = newValue }
                }
            }
        }
    }

    /// iPhone 横屏：画面随内容滚动，下方可切换实时弹幕与更多直播。
    private func compactContent(_ detail: LiveRoomDetail?) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                playerSection
                liveInfoCore(detail)
                Divider()
                sidePanelPicker
                if sidePanelTab == .chat {
                    chatStatusHeader
                    LiveChatPanel(engine: danmaku, hideWelcome: hideWelcomeMessages)
                        .frame(height: 360)
                    liveDanmakuComposer
                } else {
                    moreLivesList
                }
                Spacer(minLength: 32)
            }
            .contentWidth(alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
    }

    /// 画面块：单栏与两栏共用同一棵视图树，换档丝滑插值不黑闪。
    private var playerBlock: some View {
        #if os(iOS)
        let cornerRadius: CGFloat = isWideLayout ? 20 : 0
        return playerSection
            .frame(maxWidth: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay {
                if isWideLayout {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(.white.opacity(0.10), lineWidth: 0.75)
                        .allowsHitTesting(false)
                }
            }
            .shadow(color: (isWideLayout && !isDraggingSplitDivider) ? .black.opacity(0.12) : .clear, radius: 10, y: 4)
            .padding(.leading, isWideLayout ? 20 : 0)
            .padding(.trailing, isWideLayout ? 2 : 0)
            .padding(.top, isWideLayout ? 12 : 0)
            .fixedSize(horizontal: false, vertical: true)
        #else
        return playerSection
            .contentWidth()
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .padding(.horizontal, 24)
            .padding(.top, 24)
        #endif
    }

    /// 主自适应版式：iPad/macOS 宽屏两栏（左画面信息 + 中间可拖动抓手 + 右浮动弹幕/更多直播检视器），
    /// iPhone 竖屏为吸顶三段切换（弹幕 / 简介 / 更多直播）。
    private func adaptiveContent(_ detail: LiveRoomDetail?,
                                 size: CGSize,
                                 wide: Bool) -> some View {
        let rightWidth = wide ? resolvedRightColumnWidth(for: size.width) : 0
        let infoPadding: CGFloat = wide ? 20 : (horizontalSizeClass == .compact ? 16 : 24)

        return HStack(alignment: .top, spacing: 0) {
            VStack(spacing: 0) {
                playerBlock

                #if os(iOS)
                if !wide {
                    // iPhone 竖屏 / 窄 iPad：三段原生切换「弹幕 / 简介 / 更多直播」
                    Picker("直播分区", selection: $portraitTab) {
                        Text("弹幕").tag(PortraitTab.chat)
                        Text("简介").tag(PortraitTab.info)
                        Text("更多直播").tag(PortraitTab.more)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .biliSensoryFeedback(.selection, trigger: portraitTab)

                    Divider()

                    switch portraitTab {
                    case .chat:
                        VStack(spacing: 0) {
                            chatStatusHeader
                                .padding(.horizontal, infoPadding)
                                .padding(.vertical, 8)
                            Divider().opacity(0.45)
                            LiveChatPanel(engine: danmaku, hideWelcome: hideWelcomeMessages)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            Divider()
                            liveDanmakuComposer
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                        }
                    case .info:
                        ScrollView {
                            VStack(alignment: .leading, spacing: 16) {
                                liveInfoCore(detail)
                                Divider()
                                liveDescriptionBlock(detail)
                                Spacer(minLength: 28)
                            }
                            .padding(.horizontal, infoPadding)
                            .padding(.top, 12)
                            .padding(.bottom, 24)
                        }
                    case .more:
                        ScrollView {
                            moreLivesList
                                .padding(.horizontal, infoPadding)
                                .padding(.vertical, 12)
                        }
                    }
                } else {
                    // iPad 宽屏左栏：同心圆角分组信息卡，与视频详情页 1:1 统一
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            iPadLiveInfoSections(detail)
                            Spacer(minLength: 28)
                        }
                        .padding(.leading, 20)
                        .padding(.trailing, 2)
                        .padding(.top, 16)
                        .padding(.bottom, 24)
                    }
                }
                #else
                Color.clear.frame(height: 18)

                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        liveInfoCore(detail)
                        Divider()
                        liveDescriptionBlock(detail)

                        if !wide {
                            Divider()
                            sidePanelPicker
                            if sidePanelTab == .chat {
                                chatStatusHeader
                                LiveChatPanel(engine: danmaku, hideWelcome: hideWelcomeMessages)
                                    .frame(height: 400)
                                liveDanmakuComposer
                            } else {
                                moreLivesList
                            }
                        }
                        Spacer(minLength: 36)
                    }
                    .contentWidth(alignment: wide ? .leading : .center)
                    .padding(.horizontal, infoPadding)
                    .padding(.bottom, 24)
                }
                #endif
            }
            .frame(maxWidth: .infinity)

            if wide {
                splitResizeHandle(totalWidth: size.width, currentRightWidth: rightWidth)
            }

            // 右栏：iPadOS 26 浮动圆角检视器（实时弹幕 / 更多直播） / macOS 独立侧栏
            VStack(spacing: 0) {
                if wide {
                    sideInspectorColumn(detail)
                } else {
                    Color.clear
                }
            }
            .frame(width: rightWidth)
            .clipped()
        }
        .coordinateSpace(name: "liveDetailSplit")
        #if os(iOS)
        .background(wide ? Color(uiColor: .systemGroupedBackground) : Color(uiColor: .systemBackground))
        #endif
    }

    /// 中间可拖动分栏抓手：与视频详情页同款 1:1 实时跟手、安全限位、触感反馈与双击复位。
    private func splitResizeHandle(totalWidth: CGFloat, currentRightWidth: CGFloat) -> some View {
        let isActive: Bool = {
            #if os(macOS)
            return isDraggingSplitDivider || isHoveringSplitDivider
            #else
            return isDraggingSplitDivider
            #endif
        }()
        let bounds = rightColumnBounds(for: totalWidth)
        return ZStack {
            #if os(macOS)
            Rectangle()
                .fill(isActive ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.10))
                .frame(width: isActive ? 2 : 1)
            #endif
            Capsule(style: .continuous)
                .fill(isActive ? Color.accentColor.opacity(0.85) : Color.primary.opacity(0.20))
                .frame(width: isActive ? 5 : 4, height: isActive ? 54 : 38)
                .animation(.snappy(duration: 0.18), value: isActive)
        }
        #if os(iOS)
        .frame(width: 18)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle().inset(by: -4))
        .biliSensoryFeedback(.selection, trigger: isDraggingSplitDivider)
        .biliSensoryFeedback(.impactRigid, trigger: splitBoundHitCount)
        #else
        .frame(width: 12)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .onHover { hovering in
            isHoveringSplitDivider = hovering
            if hovering && !didPushSplitCursor {
                didPushSplitCursor = true
                NSCursor.resizeLeftRight.push()
            } else if !hovering && didPushSplitCursor {
                didPushSplitCursor = false
                NSCursor.pop()
            }
        }
        .onDisappear {
            isHoveringSplitDivider = false
            if didPushSplitCursor {
                didPushSplitCursor = false
                NSCursor.pop()
            }
        }
        #endif
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .named("liveDetailSplit"))
                .onChanged { value in
                    if dragStartRightWidth == nil {
                        dragStartRightWidth = currentRightWidth
                        isDraggingSplitDivider = true
                        wasAtSplitBound = false
                    }
                    let start = dragStartRightWidth ?? currentRightWidth
                    let raw = start - value.translation.width
                    let clamped = min(max(raw, bounds.lowerBound), bounds.upperBound)
                    liveRightColumnWidth = clamped

                    let hitBound = (raw <= bounds.lowerBound || raw >= bounds.upperBound)
                    if hitBound && !wasAtSplitBound {
                        wasAtSplitBound = true
                        splitBoundHitCount += 1
                    } else if !hitBound {
                        wasAtSplitBound = false
                    }
                }
                .onEnded { value in
                    let start = dragStartRightWidth ?? currentRightWidth
                    let raw = start - value.translation.width
                    let clamped = min(max(raw, bounds.lowerBound), bounds.upperBound)
                    if totalWidth > 0 {
                        savedRightColumnRatio = Double(clamped / totalWidth)
                    }
                    liveRightColumnWidth = nil
                    dragStartRightWidth = nil
                    isDraggingSplitDivider = false
                    wasAtSplitBound = false
                }
        )
        .onTapGesture(count: 2) {
            withAnimation(layoutAnimation) {
                savedRightColumnRatio = 0
                liveRightColumnWidth = nil
            }
        }
        .accessibilityLabel("调整直播画面与弹幕区宽度")
        .accessibilityHint("左右拖动调整分栏比例，双击恢复默认比例")
    }

    // MARK: - 右栏检视器（实时弹幕 / 更多直播）

    private var sidePanelPicker: some View {
        Picker("直播侧栏", selection: $sidePanelTab) {
            Text("实时弹幕").tag(SidePanelTab.chat)
            Text("更多直播").tag(SidePanelTab.more)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        #if os(iOS)
        .biliSensoryFeedback(.selection, trigger: sidePanelTab)
        #endif
    }

    private func sideInspectorColumn(_ detail: LiveRoomDetail?) -> some View {
        #if os(iOS)
        VStack(spacing: 0) {
            sidePanelPicker
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 12)

            Divider().opacity(0.45)

            if sidePanelTab == .chat {
                chatStatusHeader
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)

                Divider().opacity(0.35)

                LiveChatPanel(engine: danmaku, hideWelcome: hideWelcomeMessages)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                Divider().opacity(0.45)
                liveDanmakuComposer
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .padding(.bottom, 4)
            } else {
                ScrollView {
                    moreLivesList
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                }
            }
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .padding(.top, 12)
        .padding(.trailing, 20)
        .padding(.bottom, 16)
        #else
        VStack(spacing: 0) {
            sidePanelPicker
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .padding(.bottom, 12)

            Divider()

            if sidePanelTab == .chat {
                chatStatusHeader
                    .padding(.horizontal, 18)
                    .padding(.vertical, 9)

                Divider()

                LiveChatPanel(engine: danmaku, hideWelcome: hideWelcomeMessages)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                Divider()
                liveDanmakuComposer
                    .padding(12)
            } else {
                ScrollView {
                    moreLivesList
                        .padding(.horizontal, 18)
                        .padding(.vertical, 12)
                }
            }
        }
        #endif
    }

    // MARK: - 左侧信息卡片（对齐 VideoDetailView）

    #if os(iOS)
    @ViewBuilder
    private func iPadLiveInfoSections(_ detail: LiveRoomDetail?) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(currentTitle)
                .font(.title2.bold())
                .textSelection(.enabled)

            infoRow(detail)

            if let detail {
                statusRow(detail)
            }

            liveActionBar(detail)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 20, style: .continuous))

        if let detail {
            liveDescriptionBlock(detail)
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(uiColor: .secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
    }
    #endif

    @ViewBuilder
    private func liveInfoCore(_ detail: LiveRoomDetail?) -> some View {
        Text(currentTitle)
            .font(.title3.bold())
            .textSelection(.enabled)

        infoRow(detail)
        if let detail {
            statusRow(detail)
        }
        liveActionBar(detail)
    }

    /// 快捷功能栏：刷新直播流、飘屏弹幕开关、画质选择菜单、复制直播间链接。
    private func liveActionBar(_ detail: LiveRoomDetail?) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                Button {
                    Task { await model.reloadStream() }
                } label: {
                    Label(model.isReloading ? "刷新中…" : "刷新流",
                          systemImage: "arrow.clockwise")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.primary.opacity(0.06), in: Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(model.isReloading)

                Button {
                    danmakuEnabled.toggle()
                    if !danmakuEnabled {
                        overlayDanmaku.reset()
                    }
                } label: {
                    Label(danmakuEnabled ? "飘屏弹幕开" : "飘屏弹幕关",
                          systemImage: danmakuEnabled ? "text.bubble.fill" : "text.bubble")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(danmakuEnabled ? Color.accentColor : Color.secondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(
                            danmakuEnabled ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06),
                            in: Capsule(style: .continuous)
                        )
                }
                .buttonStyle(.plain)

                if !model.qualities.isEmpty {
                    Menu {
                        ForEach(model.qualities) { quality in
                            Button {
                                Task { await model.selectQuality(quality) }
                            } label: {
                                if quality.id == model.currentQualityId {
                                    Label(quality.name, systemImage: "checkmark")
                                } else {
                                    Text(quality.name)
                                }
                            }
                        }
                    } label: {
                        let currentName = model.qualities.first { $0.id == model.currentQualityId }?.name ?? "画质"
                        Label(currentName, systemImage: "sparkles.tv")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color.primary.opacity(0.06), in: Capsule(style: .continuous))
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    copyRoomLink(roomId: detail?.roomId ?? currentRoomId)
                } label: {
                    Label(copiedLinkToast ? "已复制链接" : "复制链接",
                          systemImage: copiedLinkToast ? "checkmark" : "link")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(copiedLinkToast ? Color.green : Color.primary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.primary.opacity(0.06), in: Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func copyRoomLink(roomId: Int) {
        let link = "https://live.bilibili.com/\(roomId)"
        #if os(iOS)
        UIPasteboard.general.string = link
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link, forType: .string)
        #endif
        withAnimation(.biliSnappy(duration: 0.2)) {
            copiedLinkToast = true
        }
        Task {
            await Task.biliSleep(seconds: 1.5)
            await MainActor.run {
                withAnimation(.easeOut(duration: 0.2)) {
                    copiedLinkToast = false
                }
            }
        }
    }

    private func liveDescriptionBlock(_ detail: LiveRoomDetail?) -> some View {
        let rawDesc = detail?.description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let text = rawDesc.isEmpty ? "主播还没有填写直播间简介" : rawDesc
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("直播间简介").font(.headline)
                Spacer()
                if text.count > 70 || text.contains("\n") {
                    Button(isDescExpanded ? "收起" : "展开") {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            isDescExpanded.toggle()
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .buttonStyle(.plain)
                }
            }
            RichText(text: text, font: .callout, lineSpacing: 4)
                .foregroundStyle(.secondary)
                .lineLimit(isDescExpanded ? nil : 3)
        }
    }

    // MARK: - 播放器

    @ViewBuilder
    private var playerSection: some View {
        ZStack {
            switch model.state {
            case .idle, .loading:
                Color.black
                if let cover = currentCover, !cover.isEmpty {
                    RemoteImage(url: Formatters.https(cover), variant: .card)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                }
                ProgressView()
                    .tint(.white)
                    .controlSize(.regular)
            case .offline:
                Rectangle().fill(.black)
                PlayerPlaceholderView(content: .offline(icon: "moon.zzz",
                                                        title: "主播还未开播",
                                                        subtitle: "可以先去看看右侧更多推荐直播"))
            case .failed:
                Rectangle().fill(.black)
                PlayerPlaceholderView(content: .failed(icon: "wifi.exclamationmark",
                                                       title: "直播加载失败",
                                                       detail: model.errorMessage ?? "未知错误") {
                    await model.retry(roomId: currentRoomId)
                })
            case .ready:
                if model.player != nil {
                    LivePlayerSurface(
                        model: model,
                        danmakuEngine: overlayDanmaku,
                        danmakuEnabled: danmakuEnabled,
                        danmakuSettings: danmakuSettings,
                        posterURL: currentCover.flatMap { Formatters.https($0) },
                        onToggleDanmaku: {
                            danmakuEnabled.toggle()
                            if !danmakuEnabled {
                                overlayDanmaku.reset()
                            }
                        }
                    )
                } else {
                    Color.clear
                }
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .overlay {
            if model.player == nil {
                Rectangle()
                    .strokeBorder(.white.opacity(0.08), lineWidth: 1)
            }
        }
    }

    // MARK: - 主播信息与状态

    private func infoRow(_ detail: LiveRoomDetail?) -> some View {
        let uid = detail?.uid ?? 0
        let anchorLabel = HStack(spacing: 8) {
            RemoteImage(url: Formatters.https(anchorFace ?? ""), variant: .avatar)
                .frame(width: 34, height: 34)
                .clipShape(Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(anchorName?.isEmpty == false ? anchorName! : "未知主播")
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Text("房间号 \(detail?.roomId ?? currentRoomId)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        return HStack(spacing: 12) {
            if uid > 0 {
                BiliLink(value: UpRoute(mid: uid)) {
                    anchorLabel
                }
                .buttonStyle(.plain)
            } else {
                anchorLabel
            }

            Spacer(minLength: 8)

            if uid > 0 && session.loggedIn && relationLoaded {
                if isFollowingAnchor {
                    Button("已关注") {
                        showUnfollowConfirm = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .confirmationDialog("取消关注 \(anchorName ?? "该主播")？",
                                        isPresented: $showUnfollowConfirm,
                                        titleVisibility: .visible) {
                        Button("取消关注", role: .destructive) {
                            Task { await setAnchorFollow(uid: uid, follow: false) }
                        }
                        Button("保留关注", role: .cancel) {}
                    }
                } else {
                    Button("+ 关注") {
                        Task { await setAnchorFollow(uid: uid, follow: true) }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.pink)
                    .controlSize(.small)
                }
            }
        }
        .task(id: "\(uid)-\(session.loggedIn)") {
            guard session.loggedIn, uid > 0 else {
                relationLoaded = false
                return
            }
            if let relation = try? await RelationService().relation(fid: uid) {
                isFollowingAnchor = relation.isFollowing
                relationLoaded = true
            }
        }
    }

    private func setAnchorFollow(uid: Int, follow: Bool) async {
        guard session.loggedIn else {
            showLogin = true
            return
        }
        do {
            try await RelationService().modify(fid: uid, follow: follow)
            isFollowingAnchor = follow
            #if os(iOS)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            #endif
        } catch {
            sendError = error.localizedDescription
        }
    }

    private func statusRow(_ detail: LiveRoomDetail) -> some View {
        HStack(spacing: 14) {
            HStack(spacing: 5) {
                Circle()
                    .fill(detail.isLive ? Color.red : Color.secondary)
                    .frame(width: 7, height: 7)
                Text(detail.isLive ? "直播中" : "未开播")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(detail.isLive ? Color.red : Color.secondary)
            }
            if let onlineText = currentOnlineText {
                Label("\(onlineText) 人气", systemImage: "flame.fill")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            let area = [detail.parentAreaName, detail.areaName]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            if !area.isEmpty {
                Label(area, systemImage: "square.grid.2x2")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: - 实时弹幕控制条与发送栏

    private var chatStatusHeader: some View {
        HStack(spacing: 10) {
            LiveDanmakuStatusLabel(engine: danmaku)

            Spacer()

            Button {
                hideWelcomeMessages.toggle()
            } label: {
                Label(hideWelcomeMessages ? "已隐藏进场" : "隐藏进场",
                      systemImage: hideWelcomeMessages ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(hideWelcomeMessages ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .help("过滤「进入直播间」提示消息")
        }
    }

    private var liveDanmakuComposer: some View {
        HStack(spacing: 8) {
            TextField("发条弹幕和大家聊聊…", text: $danmakuDraft)
                .textFieldStyle(.plain)
                .font(.subheadline)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                )
                .onSubmit {
                    Task { await sendLiveDanmaku() }
                }

            Button {
                Task { await sendLiveDanmaku() }
            } label: {
                if isSendingDanmaku {
                    ProgressView().controlSize(.small)
                        .frame(width: 36, height: 34)
                } else {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(canSendDanmaku ? Color.accentColor : Color.secondary.opacity(0.35))
                }
            }
            .buttonStyle(.plain)
            .disabled(!canSendDanmaku)
            .accessibilityLabel("发送直播弹幕")
        }
    }

    private var canSendDanmaku: Bool {
        !isSendingDanmaku && !danmakuDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func sendLiveDanmaku() async {
        guard session.loggedIn else {
            showLogin = true
            return
        }
        let trimmed = danmakuDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isSendingDanmaku else { return }
        isSendingDanmaku = true
        defer { isSendingDanmaku = false }
        let roomId = currentRoomId
        do {
            try await LiveService().sendDanmaku(roomId: roomId, message: trimmed)
            danmakuDraft = ""
            if danmakuEnabled {
                overlayDanmaku.shootLive(text: trimmed, color: 0x00AEEC)
            }
            #if os(iOS)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            #endif
        } catch {
            sendError = error.localizedDescription
        }
    }

    // MARK: - 更多推荐直播列表

    @ViewBuilder
    private var moreLivesList: some View {
        if recommendedRooms.isEmpty {
            BiliContentUnavailable(title: "暂无更多推荐直播", systemImage: "dot.radiowaves.left.and.right", message: nil, actionTitle: nil, action: nil)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 36)
        } else {
            LazyVStack(spacing: 12) {
                ForEach(recommendedRooms.prefix(16)) { room in
                    BiliLink(value: LiveRoute(room: room)) {
                        MediaListRow(
                            coverURL: room.cover,
                            title: room.title ?? "直播中",
                            line2: room.uname ?? "未知主播",
                            line3: moreLiveSubtitle(for: room),
                            durationText: "直播中"
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func moreLiveSubtitle(for room: LiveRoomCard) -> String {
        var parts: [String] = []
        if let area = room.areaName, !area.isEmpty {
            parts.append(area)
        }
        if let watching = room.watchingText, !watching.isEmpty {
            parts.append("\(watching) 人看过")
        }
        return parts.joined(separator: " · ")
    }
}

/// 零尺寸弹幕观测叶子视图：仅自身订阅 `LiveDanmakuEngine`，
/// 将高频 WebSocket 冲刷与整个 `LiveDetailView` / `LivePlayerSurface` 彻底隔离。
private struct LiveDanmakuBridge: View {
    @ObservedObject var engine: LiveDanmakuEngine
    let overlay: DanmakuEngine
    let danmakuEnabled: Bool
    let model: LivePlayerModel
    @Binding var lastShotMessageId: Int

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .biliOnChange(of: engine.popularity) { _, popularity in
                if let popularity, popularity > 0 {
                    model.updateOnlineText(Formatters.count(popularity))
                }
            }
            .biliOnChange(of: engine.messages.last?.id) { _, _ in
                guard danmakuEnabled else {
                    if let lastId = engine.messages.last?.id {
                        lastShotMessageId = lastId
                    }
                    return
                }
                var fresh: [LiveDanmakuMessage] = []
                fresh.reserveCapacity(4)
                for msg in engine.messages.reversed() {
                    if msg.id <= lastShotMessageId { break }
                    if msg.kind == .danmaku || msg.kind == .superChat {
                        fresh.append(msg)
                        if fresh.count == 4 { break }
                    }
                }
                guard let newestId = engine.messages.last?.id, newestId > lastShotMessageId else { return }
                lastShotMessageId = newestId
                for msg in fresh.reversed() {
                    switch msg.kind {
                    case .danmaku:
                        overlay.shootLive(text: msg.text, color: 0xFFFFFF)
                    case .superChat:
                        overlay.shootLive(text: "★ \(msg.user)：\(msg.text)", color: 0xFFD54F)
                    case .gift, .welcome:
                        break
                    }
                }
            }
    }
}

/// 弹幕连接状态叶子视图（独立订阅连接态与错误文案）。
private struct LiveDanmakuStatusLabel: View {
    @ObservedObject var engine: LiveDanmakuEngine

    var body: some View {
        if engine.isConnected {
            HStack(spacing: 5) {
                Circle().fill(Color.green).frame(width: 6, height: 6)
                Text("实时弹幕已连接")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        } else if let error = engine.errorText {
            HStack(spacing: 6) {
                Circle().fill(Color.orange).frame(width: 6, height: 6)
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Button("重连") {
                    Task { await engine.connect() }
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
            }
        } else {
            HStack(spacing: 5) {
                ProgressView().controlSize(.mini)
                Text("弹幕连接中…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// 实时弹幕聊天面板：撑满可用高度，新弹幕自动吸附底部，手动上滑暂停跟随并浮现「回到底部」毛玻璃胶囊。
private struct LiveChatPanel: View {
    @ObservedObject var engine: LiveDanmakuEngine
    var hideWelcome: Bool = false

    @State private var autoFollow = true
    @State private var lastUserScroll: Date?
    private let scrollBackDelay: TimeInterval = 4

    private struct ScrollMetrics: Equatable {
        var offsetY: CGFloat
        var remainingToBottom: CGFloat
    }

    private var visibleMessages: [LiveDanmakuMessage] {
        hideWelcome ? engine.messages.filter { $0.kind != .welcome } : engine.messages
    }

    var body: some View {
        let messages = visibleMessages
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(messages) { message in
                        LiveChatRow(message: message)
                            .id(message.id)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .biliOnChange(of: messages.last?.id) { _, _ in
                guard let last = messages.last else { return }
                let idleSinceScroll = lastUserScroll
                    .map { Date().timeIntervalSince($0) >= scrollBackDelay } ?? true
                guard autoFollow || idleSinceScroll else { return }
                if !autoFollow {
                    autoFollow = true
                }
                proxy.scrollTo(last.id, anchor: .bottom)
            }
            .biliOnScrollGeometry(of: ScrollMetrics.self) { geometry in
                ScrollMetrics(
                    offsetY: geometry.contentOffset.y,
                    remainingToBottom: geometry.contentSize.height
                        - geometry.contentOffset.y
                        - geometry.containerSize.height
                )
            } action: { old, new in
                if new.remainingToBottom < 36 {
                    if !autoFollow {
                        withAnimation(.snappy(duration: 0.2)) { autoFollow = true }
                    }
                } else if new.offsetY < old.offsetY - 1 {
                    if autoFollow {
                        withAnimation(.snappy(duration: 0.2)) { autoFollow = false }
                    }
                    lastUserScroll = Date()
                }
            }
            .task(id: lastUserScroll) {
                guard let scrollTime = lastUserScroll else { return }
                await Task.biliSleep(seconds: scrollBackDelay)
                guard !Task.isCancelled, !autoFollow,
                      Date().timeIntervalSince(scrollTime) >= scrollBackDelay,
                      let last = messages.last else { return }
                withAnimation(.snappy(duration: 0.2)) {
                    autoFollow = true
                }
                withAnimation(.easeOut(duration: 0.25)) {
                    proxy.scrollTo(last.id, anchor: .bottom)
                }
            }
            .overlay {
                if messages.isEmpty {
                    liveChatPlaceholder
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if !autoFollow, let last = messages.last {
                    Button {
                        withAnimation(.snappy(duration: 0.22)) {
                            autoFollow = true
                            lastUserScroll = nil
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    } label: {
                        Label("最新弹幕", systemImage: "arrow.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .biliGlass(Capsule(style: .continuous), interactive: true)
                    }
                    .buttonStyle(.plain)
                    .padding(12)
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
                }
            }
        }
    }

    private var liveChatPlaceholder: some View {
        VStack(spacing: 6) {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.title3)
                .foregroundStyle(.tertiary)
            Text(engine.errorText ?? "等待弹幕…")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 12)
        .allowsHitTesting(false)
    }
}

/// 弹幕聊天区的一行：紧凑精致的昵称与正文层次。
private struct LiveChatRow: View {
    let message: LiveDanmakuMessage

    var body: some View {
        switch message.kind {
        case .danmaku:
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(message.user)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.accentColor.opacity(0.88))
                    .lineLimit(1)
                Text(message.text)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 1)
        case .welcome:
            HStack(spacing: 5) {
                Image(systemName: "person.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
                Text("\(message.user) 进入了直播间")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        case .gift:
            HStack(spacing: 6) {
                Image(systemName: "gift.fill")
                    .font(.caption)
                    .foregroundStyle(Color.orange)
                Text(message.user)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(message.text)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.orange)
                    .lineLimit(2)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        case .superChat:
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Image(systemName: "star.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Text(message.user.isEmpty ? "醒目留言" : message.user)
                        .font(.caption.weight(.semibold))
                }
                Text(message.text)
                    .font(.subheadline.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.orange.opacity(0.12))
            )
            .padding(.vertical, 2)
        }
    }
}
