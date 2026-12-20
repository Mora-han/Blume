#if os(macOS)
import AppKit
#endif
import AVFoundation
import SwiftUI

struct VideoDetailView: View {
    let bvid: String

    @EnvironmentObject private var session: SessionStore
    @EnvironmentObject private var router: AppRouter
    /// 本页所在的标签页是否可见：隐藏标签不响应全局 path 变化、切走暂暂停、切回恢复。
    /// 用每栈一份的 `TabVisibility`（EnvironmentObject）而不是自定义环境值——
    /// 实测环境值变化不会触发 push 页的 onChange，这个通道则一直可靠。
    @EnvironmentObject private var tabVisibility: TabVisibility
    /// 宽度类：用来区分 iPad（regular）与 iPhone / 窄 iPad（compact）。
    /// 只在 iOS 的两栏布局里读；macOS 不参与，行为不变。
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    /// 高度类：iPhone 横屏为 compact。用来切横屏的播放页布局。
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    /// 「减弱动态效果」开启时不做版式交叉淡化，直接换（与 `HoverScaleModifier` 同一约定）。
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// iPhone 横屏（垂直方向紧凑）：此时可用高度不足以同时容纳 16:9 画面与信息区。
    ///
    /// **全屏期间刻意不算紧凑**：单栏（`adaptiveContent`）与横屏（`compactContent`）是
    /// 两棵结构完全不同的视图树，转横屏一翻这一档，SwiftUI 就会把播放组件整个拆掉重建
    /// —— 自建全屏的画面正挂在那个控制器上，控制器一死，全屏容器就成了没人 dismiss 的
    /// 孤儿（表现为「退出全屏后一片黑」）。等全屏退出、状态解除，再让它正常换档。
    private var isCompactHeight: Bool {
        verticalSizeClass == .compact && !PlayerPresentationState.shared.isFullscreen
    }
    /// 全局唯一的播放器：页面被导航栈销毁重建时，播放位置不跟着丢（见 `PlayerController.shared`）。
    @ObservedObject private var player = PlayerController.shared
    @ObservedObject private var queue = PlaybackQueueStore.shared
    @State private var danmaku = DanmakuEngine()
    /// 按需创建的播放窗口：默认不存在，画面就播在页面里
    @StateObject private var playbackWindow = PlayerWindowController()
    /// 页面里播放区域的屏幕位置：创建播放窗口时用它把窗口精确覆盖到画面处
    @State private var playerArea = PlayerAreaFrameBox()
    /// 当前选中的分P cid（nil = 播放详情默认分P，即第一个分P）
    @State private var selectedPageCid: Int?
    /// 当前落在哪一档版式（单栏 / 两栏）。判据本身由尺寸算出，这个状态只用来记档位：
    /// 好留出回差（见 `shouldUseWideLayout`），也是换档动画的事务来源——
    /// 版式只有在 `withAnimation` 里被它改掉，才能真的插值着过去。
    @State private var isWideLayout = false
    /// 尺寸是否已经量过第一轮。第一轮只定档、不带画（否则开着宽窗口进播放页会先
    /// 按单栏画一帧再跳成两栏）。
    @State private var hasMeasuredLayout = false
    @AppStorage("danmakuEnabled") private var danmakuEnabled = true
    @AppStorage("danmakuOpacity") private var danmakuOpacity = DanmakuSettings.default.opacity
    @AppStorage("danmakuFontScale") private var danmakuFontScale = DanmakuSettings.default.fontScale
    @AppStorage("danmakuFullscreenScale") private var danmakuFullscreenScale = DanmakuSettings.default.fullscreenScale
    @AppStorage("danmakuDisplayArea") private var danmakuDisplayArea = DanmakuSettings.default.displayArea.rawValue
    @AppStorage("danmakuShowsFloating") private var danmakuShowsFloating = DanmakuSettings.default.showsFloating
    @AppStorage("danmakuShowsTop") private var danmakuShowsTop = DanmakuSettings.default.showsTop
    @AppStorage("danmakuShowsBottom") private var danmakuShowsBottom = DanmakuSettings.default.showsBottom
    @AppStorage("danmakuAllowsOverlap") private var danmakuAllowsOverlap = DanmakuSettings.default.allowsOverlap
    @AppStorage("autoPlayNextPart") private var autoPlayNextPart = true
    @State private var liked = false
    /// 自己给这个视频投过的硬币数（0…2）。与 `coinCount`（全站总数）分开记：
    /// 投过 1 枚之后仍要允许补第 2 枚，用单一 `coined` 布尔会把按钮直接锁死。
    @State private var myCoins = 0
    @State private var showCoinPicker = false
    /// 投币请求在途：挡住连点造成的重复投币（服务端会回 34005，但不该发第二次）。
    @State private var coinBusy = false
    @State private var likeBusy = false
    @State private var favBusy = false
    @State private var watchLaterBusy = false
    @State private var followBusy = false
    @State private var faved = false
    @State private var watchLaterAdded = false
    @State private var favoriteFolders: [FavFolder] = []
    @State private var showFavoritePicker = false
    @State private var showDanmakuSettings = false
    @State private var isFollowing = false
    @State private var relationLoaded = false
    @State private var likeCount = 0
    @State private var coinCount = 0
    @State private var favCount = 0
    @State private var actionError: String?
    @State private var showLogin = false
    @State private var detail: VideoDetailData?
    /// 详情请求在途标志：三个触发源（`.task` / 回到本页 / 标签切回）撞车时靠它只发一次。
    @State private var isDetailLoadInFlight = false
    @State private var errorMessage: String?
    @State private var comments: [CommentItem] = []
    @State private var commentPage = 0
    @State private var isLoadingComments = false
    @State private var hasMoreComments = true
    @State private var commentError: String?
    @State private var commentTotal: Int?
    @State private var commentSort: CommentService.Sort = .hot
    @State private var commentDraft = ""
    @State private var replyTarget: CommentItem?
    @State private var isPostingComment = false
    @State private var tags: [VideoTagData] = []
    @State private var subtitles: [VideoSubtitleTrack] = []
    @State private var currentSubtitleId: String?
    @State private var subtitleCues: [VideoSubtitleCue] = []
    @State private var chapters: [VideoChapter] = []
    @State private var danmakuHeatmap: [CGFloat] = []
    @State private var isDescExpanded = false
    @State private var showUnfollowConfirm = false
    @State private var showDanmakuComposer = false

    private enum SidePanelTab: Int, CaseIterable, Identifiable {
        case comments = 0
        case related = 1
        var id: Int { rawValue }
    }
    @State private var sidePanelTab: SidePanelTab = .comments
    /// iPad / 宽屏两栏模式下，点击 UP 主头像在右侧评论区原位展开的 UP 主页 mid（nil = 显示默认评论/相关推荐）
    @State private var inspectorUpMid: Int?
    /// 侧栏展开 UP 主页时的标题缓存（主页接口返回前即可即时展示昵称）
    @State private var inspectorUpName: String?

    /// 用户自定义右栏宽度比例（0 = 使用默认黄金比例，跨视频持久化记住）
    @AppStorage("videoDetailRightColumnRatio") private var savedRightColumnRatio: Double = 0
    /// 拖动分栏边界期间的实时右栏宽度（非 nil 时绕过动画直接 1:1 跟手）
    @State private var liveRightColumnWidth: CGFloat?
    /// 本次拖动手势起点时的右栏宽度
    @State private var dragStartRightWidth: CGFloat?
    /// 是否正在拖动中间分栏抓手
    @State private var isDraggingSplitDivider = false
    /// 拖动触碰最小/最大边界时的触感触发计数
    @State private var splitBoundHitCount = 0
    @State private var wasAtSplitBound = false
    #if os(macOS)
    @State private var isHoveringSplitDivider = false
    #endif

    private enum PortraitTab: Int, CaseIterable, Identifiable {
        case info = 0
        case comments = 1
        case related = 2
        var id: Int { rawValue }
    }
    @State private var portraitTab: PortraitTab = .info

    /// 本页首次出现时导航栈的深度（记录后，栈变深=被新页面覆盖，变回=回到本页）
    @State private var navBaseCount = 0
    /// `tabVisibility.$isVisible` 的基线：订阅瞬间会回放当前值，第一次只立基线。
    @State private var visibilityBaseline: Bool?

    var body: some View {
        Group {
            if let errorMessage, detail == nil {
                ScrollView {
                    // 统一走共享的加载失败占位（图标/文案/重试按钮与其余页面一致）
                    LoadErrorView(message: errorMessage) {
                        await load()
                    }
                    .contentWidth()
                    .padding(24)
                }
            } else {
                // 首帧直接渲染真实播放页布局（配合内存封面预览无缝承接卡片平滑放大转场），
                // 彻底去掉突兀的 MediaDetailSkeleton 空白占位页。
                content(detail?.view)
            }
        }
        #if os(macOS)
        // 顶部大标题在 iOS 上删掉：标题只保留视频下方那一行（`videoInfoSection` 里的
        // Text），同一行标题重复出现两遍只是白占一整行高度。iOS 这里**完全不设**
        // navigationTitle——设成空串时 iOS 26 会在页面顶部画一个空的玻璃胶囊框，
        // 比有标题还难看；不设才是真正的「没有标题」。返回键与侧滑不受影响。
        // macOS 走工具栏/窗口标题，保留原样。
        .navigationTitle(detail?.view.title ?? "视频详情")
        #endif
        .task {
            await load()
        }
        .onAppear {
            navBaseCount = router.path.count
            bindPlaybackMenu()
            player.attachView()
            #if os(iOS)
            // 调试参数 `-landscape`：模拟器没有旋转 UI，横屏排版靠它触发
            PlayerDebugHooks.armOrientationIfNeeded()
            #endif
        }
        .biliOnChange(of: danmakuEnabled) { _, newValue in
            PlaybackMenuState.shared.setDanmakuEnabled(newValue)
        }
        .biliOnChange(of: playbackWindow.isDetached) { _, newValue in
            PlaybackMenuState.shared.setDetached(newValue)
        }
        .biliOnChange(of: router.path.count) { _, newCount in
            // 隐藏标签里这一页的 `navBaseCount` 与全局计数是两回事：别的标签把深度动回
            // 这个数时会误判成「回到本页」，于是被暂停的播放器又被 `load()` 拉起来，
            // 出现两个标签同时出声。不可见时一律不响应。
            guard tabVisibility.isVisible else { return }
            if newCount > navBaseCount {
                // 被推入的新页面盖住（UP 主页、评论里的 UP…）：像「自动暂停」一样停下，
                // 进度留着；返回时**仍是暂停状态**，不会自动播起来
                pausePlayback()
            } else if newCount == navBaseCount {
                // 回到本页：画面停在刚才的位置，把弹幕补回来（播放由用户自己按）
                Task { await load() }
                restoreAfterReturn()
            }
        }
        .onDisappear {
            PlaybackMenuState.shared.unbind()
            closePlaybackWindow()
            // iOS 的全屏会把播放视图从页面里搬进全屏容器，SwiftUI 因此可能发一次
            // `onDisappear` —— 可用户并没有离开播放页。按"离开"处理就会：一点
            // 全屏就暂停、弹幕立刻消失，而且播放器一被拆掉，退出全屏时也失去了
            // 可以平滑缩回去的落点。
            // 全屏中与否由发起转场的那一方写进状态（见 `IOSPlayerViewController`）；
            // macOS 没有这个形态，恒为 false，行为与改动前完全一致。
            guard !PlayerPresentationState.shared.isFullscreen else { return }
            // `onDisappear` 既可能是「被新页面盖住 / 切走标签」，也可能是「真的退出
            // 播放页」：两种情况都先原地暂停——进度留着、不再出声，也省掉重新拉流。
            player.pauseForNavigation()
            // 真的退出播放页（既没被新页面盖着、也没切走标签）就顺手安排停掉播放器，
            // 释放资源并上报观看进度；切标签会销毁并重建播放页，那种情况由
            // `attachView` 的代次把它取消掉。
            let base = navBaseCount
            player.scheduleStopAfterDeparture { [tabVisibility, router] in
                tabVisibility.isVisible && router.path.count <= base
            }
            danmaku.reset()
        }
        .onReceive(tabVisibility.$isVisible) { visible in
            // @Published 订阅瞬间会回放当前值：第一次只立基线、不当事件处理；
            // 之后值变了才算「标签切走/切回」。
            guard let baseline = visibilityBaseline else {
                visibilityBaseline = visible
                return
            }
            guard baseline != visible else { return }
            visibilityBaseline = visible
            // keep-alive 之后，标签切走时本页只是被藏起来（不销毁），收不到
            // `onDisappear` —— 必须在这里镜像它的收尾，否则切走后播放器还在出声。
            guard !PlayerPresentationState.shared.isFullscreen else {
                return
            }
            if visible {
                Task { await load() }
                restoreAfterReturn()
            } else {
                pausePlayback()
            }
        }
        .biliOnChange(of: player.state) { _, state in
            guard state == .ready,
                  tabVisibility.isVisible,
                  router.path.count == navBaseCount,
                  player.isLoaded(bvid: detail?.view.bvid ?? bvid, cid: activePageCid) else { return }
            bindSystemPlayer()
        }
        .biliOnChange(of: session.loggedIn) { _, loggedIn in
            if loggedIn, let view = detail?.view {
                Task { await loadUserInteractionState(aid: view.aid, bvid: view.bvid, ownerMid: view.owner.mid) }
            } else if !loggedIn {
                liked = false
                myCoins = 0
                faved = false
                watchLaterAdded = false
                isFollowing = false
                relationLoaded = false
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime)) { note in
            guard let finished = note.object as? AVPlayerItem,
                  finished === player.player?.currentItem,
                  tabVisibility.isVisible,
                  router.path.count == navBaseCount,
                  player.isLoaded(bvid: detail?.view.bvid ?? bvid, cid: activePageCid) else { return }
            player.flushHistory(completed: true)
            if autoPlayNextPart,
               let pages = detail?.view.pages, pages.count > 1,
               let idx = pages.firstIndex(where: { $0.cid == activePageCid }),
               idx + 1 < pages.count {
                let nextPage = pages[idx + 1]
                Task { await selectPart(nextPage) }
                return
            }
            if let nextBvid = queue.nextBvid(after: bvid), nextBvid != bvid {
                router.openVideo(nextBvid)
            }
        }
        .userActivity(AppRouter.viewVideoActivityType, isActive: detail != nil) { activity in
            activity.title = detail?.view.title ?? bvid
            activity.isEligibleForHandoff = true
            activity.userInfo = ["bvid": bvid]
            activity.webpageURL = URL(string: "https://www.bilibili.com/video/\(bvid)")
        }
        .sheet(isPresented: $showLogin) { LoginView() }
        .sheet(isPresented: $showFavoritePicker) {
            FavoritePickerView(folders: favoriteFolders) { addIds, delIds, stillFaved in
                Task { await commitFavorites(addIds: addIds, delIds: delIds, stillFaved: stillFaved) }
            }
        }
        .sheet(isPresented: $showDanmakuComposer) {
            if let view = detail?.view {
                DanmakuComposerSheet(aid: view.aid,
                                     cid: activePageCid,
                                     progressSeconds: player.player?.currentTime().seconds ?? 0) { sentItem in
                    danmaku.inject(sentItem)
                }
            }
        }
        .environment(\.biliSeekTimestamp) { seconds in
            player.seek(to: seconds)
        }
        .alert("操作失败", isPresented: Binding(
            get: { actionError != nil },
            set: { if !$0 { actionError = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
    }

    private func load() async {
        if let data = detail {
            // 返回后再进入：恢复播放器与弹幕。播放器是全局单例，里面装的**可能不是
            // 这个视频**（连着点开另一个视频时会被换掉），所以按 bvid/cid 判断，
            // 不是同一个才重新拉流；是同一个就直接沿用（暂停位置原地保留）。
            if player.player == nil || !player.isLoaded(bvid: data.view.bvid, cid: activePageCid) {
                await player.load(aid: data.view.aid, bvid: data.view.bvid, cid: activePageCid)
                await loadDanmaku(cid: activePageCid)
            }
            return
        }
        guard !isDetailLoadInFlight else { return }
        isDetailLoadInFlight = true
        errorMessage = nil
        do {
            let data = try await VideoStartupPreloader.shared.detail(bvid: bvid)
            detail = data
            if let related = data.related {
                BiliImages.prefetch(related.map(\.pic), variant: .card)
            }
            likeCount = data.view.stat.like
            coinCount = data.view.stat.coin ?? 0
            favCount = data.view.stat.favorite ?? 0

            // 关键路径零阻塞：详情一回来立刻并发起播 + 弹幕 + 评论 + 互动状态 + TAG，
            // 绝不再等 5 个互动接口（尤其全量稍后再看列表）返回才开始拉流！
            let targetAid = data.view.aid
            let targetBvid = data.view.bvid
            let targetCid = activePageCid
            let ownerMid = data.view.owner.mid

            async let playerTask: Void = player.load(aid: targetAid, bvid: targetBvid, cid: targetCid)
            async let danmakuTask: Void = loadDanmaku(cid: targetCid)
            async let metaTask: Void = loadPlayerMeta(bvid: targetBvid, cid: targetCid)
            async let commentsTask: Void = loadComments(aid: targetAid)
            async let tagsTask: Void = loadTags(aid: targetAid, bvid: targetBvid)
            async let userStateTask: Void = loadUserInteractionState(aid: targetAid, bvid: targetBvid, ownerMid: ownerMid)

            _ = await (playerTask, danmakuTask, metaTask, commentsTask, tagsTask, userStateTask)
            isDetailLoadInFlight = false
            return
        } catch {
            errorMessage = error.localizedDescription
        }
        isDetailLoadInFlight = false
    }

    /// 并行拉取当前登录用户的互动状态（点赞/投币/收藏/稍后再看/关注），不阻塞播放器首帧。
    private func loadUserInteractionState(aid: Int, bvid: String, ownerMid: Int) async {
        guard session.loggedIn else { return }
        async let likedTask = try? UserActionService().hasLiked(aid: aid)
        async let coinedTask = try? UserActionService().coinCount(aid: aid)
        async let favedTask = try? UserActionService().hasFavorite(aid: aid)
        async let watchLaterTask = try? LibraryService().watchLater()
        async let relationTask = try? RelationService().relation(fid: ownerMid)
        let (likedResult, coinedResult, favedResult, watchLaterResult, relationResult) =
            await (likedTask, coinedTask, favedTask, watchLaterTask, relationTask)
        liked = likedResult ?? false
        myCoins = min(max(coinedResult ?? 0, 0), 2)
        faved = favedResult ?? false
        watchLaterAdded = watchLaterResult?.list.contains { $0.aid == aid || $0.bvid == bvid } ?? false
        if let relationResult {
            isFollowing = relationResult.isFollowing
            relationLoaded = true
        }
    }

    /// iPad 两栏布局的最小宽度。低于它就说明是「竖屏窄 iPad、分屏、Stage Manager 小窗」——
    /// 硬拆两栏会两边都挤，不如回到单栏。
    private static let twoColumnMinWidth: CGFloat = 820
    /// 已经两栏时往回退的宽度：比进档阈值低 40pt，形成回差（见 `shouldUseWideLayout`）。
    private static let twoColumnExitWidth: CGFloat = 780
    /// macOS 进两栏的留白阈值：单栏画面两侧留白合计超过它（单侧 110pt，视觉上已是
    /// 明显的空带）就切两栏——画面右移到左栏铺满，评论吃掉右侧空白，正好消除留白。
    private static let twoColumnEnterWhitespace: CGFloat = 220
    /// macOS 退出两栏的留白阈值：低 60pt 形成回差。窗口拖到临界点、鼠标带一两个点的
    /// 抖动时，判据在这里被「锁住」，不会来回切。
    private static let twoColumnExitWhitespace: CGFloat = 160

    /// 播放页主体。
    ///
    /// - 宽屏（iPad 规则宽度 + 屏幕够宽；macOS 拉宽到单栏留白过多时）：两栏 ——
    ///   左「画面 + 视频信息」、右「评论」。
    /// - 其余（窄 iPad / iPhone / 窄 macOS 窗口）：原来那一栏纵向排布，画面固定在顶部。
    ///
    /// 用 `GeometryReader` 而不是先量后布局：宽度在首帧就已经拿到。
    /// 判据（`shouldUseWideLayout`）只负责在尺寸跨过阈值时把 `isWideLayout` 翻一格，
    /// **翻的这一下必须包在 `withAnimation` 里**——版式是靠状态驱动的：
    /// 右栏宽度、左栏收到的宽度、评论列表挂在哪一列，全都由这一个 Bool 决定，
    /// 把它放进显式动画事务，SwiftUI 才会逐帧插值着挪过去（见 `adaptiveContent`）。
    /// 反过来，靠 `.animation(_:value:)` 挂在一个由尺寸算出来的值上只能做到
    /// 「整棵子树换掉 + 交叉淡化」，画面会瞬间跳位——那正是之前"很突兀"的原因。
    @ViewBuilder
    private func content(_ view: VideoDetailData.VideoView?) -> some View {
        GeometryReader { proxy in
            // 还没量过第一轮时直接用尺寸算出的档位渲染：宽窗口首帧就是两栏，不闪单栏
            let target = shouldUseWideLayout(size: proxy.size, currentlyWide: isWideLayout)
            let wide = hasMeasuredLayout ? isWideLayout : target
            Group {
                if isCompactHeight, !wide {
                    // iPhone 横屏：可用高度不够，画面随内容滚动，不参与两栏
                    compactContent(view)
                } else {
                    adaptiveContent(view, size: proxy.size, wide: wide)
                }
            }
            .biliOnChange(of: target, initial: true) { _, newValue in
                if !hasMeasuredLayout {
                    // 首次定档：不动画（此时渲染用的就是 target，改了也不会跳）
                    hasMeasuredLayout = true
                    isWideLayout = newValue
                } else if newValue != isWideLayout {
                    withAnimation(layoutAnimation) {
                        isWideLayout = newValue
                        if !newValue {
                            inspectorUpMid = nil
                            inspectorUpName = nil
                        }
                    }
                }
            }
        }
    }

    /// 换档动画：减弱动态效果时压到 0.18s 直淡（版式仍然要换，但不做大幅位移）。
    private var layoutAnimation: Animation {
        reduceMotion ? .easeInOut(duration: 0.18) : Motion.layoutSwitch
    }

    /// 是否切两栏布局。判据是纯函数（尺寸 → 档位），但**带上当前档位**做回差：
    /// 进档用较高的阈值、退档用较低的阈值，中间那段落差里维持原样。
    ///
    /// - iOS：横向规则宽度（排除 iPhone 与窄分屏）+ 内容区够宽（820pt 进档 / 780pt 退档，
    ///   见 `twoColumnMinWidth`）。分屏拖动时同样不会在 820 上反复切。
    /// - macOS：「窗口拉宽到一定程度」的自适应判据。单栏下画面宽度 = min(整行宽,
    ///   `contentWidth()` 的 980 上限, 可用高度下的 16:9 宽)：窗口一高，画面卡在
    ///   宽度上限、两侧留白；窗口一宽，画面占满整行、下方信息区只挤在底部。
    ///   两种情况都浪费宽度。留白超过 220pt 进两栏、掉到 160pt 以下才退回单栏，
    ///   窄窗留白不足则维持单栏，行为与改造前完全一致。
    ///
    /// 首次渲染时 `isWideLayout` 是 false，走的是「进档」分支——窗口本来就很宽时首帧
    /// 直接就是两栏，不会有单栏闪一帧；回差只会让**退出**比进入晚一点，不影响首帧。
    private func shouldUseWideLayout(size: CGSize, currentlyWide: Bool) -> Bool {
        #if os(iOS)
        guard horizontalSizeClass == .regular else { return false }
        return size.width >= (currentlyWide ? Self.twoColumnExitWidth : Self.twoColumnMinWidth)
        #else
        guard size.width >= Self.twoColumnMinWidth else { return false }
        let whitespace = stackedWhitespace(size: size)
        return whitespace > (currentlyWide ? Self.twoColumnExitWhitespace
                                           : Self.twoColumnEnterWhitespace)
        #endif
    }

    /// 单栏下画面两侧的留白合计（macOS 判据用）。
    ///
    /// 画面宽度取三个上限里最小的那个：整行宽（左右各 24pt 内边距）、`contentWidth()`
    /// 的 980pt、以及可用高度下 16:9 能撑到的宽度。漏掉 980 这道就会把 1512pt 窗口的
    /// 532pt 空带算成「整行占满」而误留单栏。
    private func stackedWhitespace(size: CGSize) -> CGFloat {
        // 单栏非紧凑高度下的纵向预算：画面顶距 24 + 固定空隙 18 + 信息区最低 360。
        // （紧凑高度走 isCompactHeight 分支、画面随内容滚动，不参与本判据。）
        let stackedContentHeight = max(size.height - 24 - 18 - 360, 200)
        let heightBoundWidth = stackedContentHeight * 16 / 9
        let stackedWidth = min(size.width - 48,
                               LayoutMetrics.contentMaxWidth,
                               heightBoundWidth)
        return size.width - stackedWidth
    }

    /// iPhone 横屏（垂直方向紧凑）：可用高度只有 ~330pt，把画面钉在顶部会占掉 16:9
    /// 所需的一大半，剩下的信息区被压到放不下。此时改成画面占满整幅宽度、随内容一起
    /// 滚动 —— 看画面时它就在最上方，往下读评论时它自然滚走。
    private func compactContent(_ view: VideoDetailData.VideoView?) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                playerSection
                if let view {
                    videoInfoSection(view)

                    Divider()

                    sidePanelPicker

                    if sidePanelTab == .comments {
                        commentHeader(aid: view.aid)
                        commentSection(view)
                    } else {
                        relatedVideosList()
                    }
                } else {
                    previewInfoBanner
                }

                Spacer(minLength: 40)
            }
            .contentWidth(alignment: .leading)
            .padding(.bottom, 24)
        }
        // 评论区同样走自动翻页：滚到接近底部即补下一页，不再等用户点按钮
        .autoLoadMore(enabled: view != nil && sidePanelTab == .comments) {
            if let aid = view?.aid {
                await loadMoreComments(aid: aid)
            }
        }
    }

    /// 详情接口在途（前 ~150ms）时直接用卡片预览缓存渲染真实标题与 UP 主，零灰色骨架占位块。
    @ViewBuilder
    private var previewInfoBanner: some View {
        if let preview = VideoPreviewRegistry.lookup(bvid), !preview.title.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(preview.title)
                    .font(.title3.bold())
                if !preview.ownerName.isEmpty {
                    Text(preview.ownerName)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// 画面块：单栏与两栏共用**同一份**修饰链。
    ///
    /// 这是换档能滑过去的前提——两栏不再是另一棵子树，画面始终挂在 `adaptiveContent`
    /// 左列的同一层，换档只改上级给它的宽度，于是它逐帧插值到新尺寸；
    /// 也不会像以前那样在换档瞬间重建 `AVPlayerView`（黑闪 + 弹幕层重挂）。
    private var playerBlock: some View {
        #if os(iOS)
        // iPad 两栏采用 20pt 连续圆角 + 悬浮投影，与右侧浮动评论面板形成同心圆角层次；
        // iPhone 竖屏保持全宽贴边（最大化小屏可视面积）。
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

    /// 评论栏默认黄金比例宽度：iPadOS 26 侧边检视器（38%，350–440pt），让左侧视频画面占 ~62% 主导视野。
    private static func commentColumnWidth(for width: CGFloat) -> CGFloat {
        #if os(iOS)
        return min(max(width * 0.38, 350), 440)
        #else
        return min(max(width * 0.40, 340), 500)
        #endif
    }

    /// 右栏允许拖动的合法宽度区间：既保证右栏分段/评论/相关推荐完整可读，又保证左栏视频与三连栏不被挤爆。
    private func commentColumnBounds(for totalWidth: CGFloat) -> ClosedRange<CGFloat> {
        let minRight: CGFloat = 280
        let minLeft: CGFloat = 420
        let maxByLeft = max(minRight, totalWidth - minLeft)
        let maxByRatio = max(minRight, totalWidth * 0.58)
        return minRight...min(maxByLeft, maxByRatio)
    }

    /// 计算当前应呈现的右栏实际宽度：拖动中优先用实时值，其次用用户保存的比例，否则回退默认比例。
    private func resolvedCommentColumnWidth(for totalWidth: CGFloat) -> CGFloat {
        let bounds = commentColumnBounds(for: totalWidth)
        if let live = liveRightColumnWidth {
            return min(max(live, bounds.lowerBound), bounds.upperBound)
        }
        if savedRightColumnRatio > 0 {
            let preferred = totalWidth * CGFloat(savedRightColumnRatio)
            return min(max(preferred, bounds.lowerBound), bounds.upperBound)
        }
        let fallback = Self.commentColumnWidth(for: totalWidth)
        return min(max(fallback, bounds.lowerBound), bounds.upperBound)
    }

    /// 宽屏分栏中央可拖动抓手：支持 1:1 实时缩放平移左右栏、限位触感与双击恢复默认比例。
    private func splitResizeHandle(totalWidth: CGFloat, currentRightWidth: CGFloat) -> some View {
        let isActive: Bool = {
            #if os(macOS)
            return isDraggingSplitDivider || isHoveringSplitDivider
            #else
            return isDraggingSplitDivider
            #endif
        }()
        let bounds = commentColumnBounds(for: totalWidth)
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
        .sensoryFeedback(.selection, trigger: isDraggingSplitDivider)
        .sensoryFeedback(.impact(flexibility: .rigid, intensity: 0.5), trigger: splitBoundHitCount)
        #else
        .frame(width: 12)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .onHover { hovering in
            isHoveringSplitDivider = hovering
            if hovering {
                NSCursor.resizeLeftRight.push()
            } else {
                NSCursor.pop()
            }
        }
        .onDisappear {
            if isHoveringSplitDivider {
                isHoveringSplitDivider = false
                NSCursor.pop()
            }
        }
        #endif
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .named("videoDetailSplit"))
                .onChanged { value in
                    if dragStartRightWidth == nil {
                        dragStartRightWidth = currentRightWidth
                        isDraggingSplitDivider = true
                        wasAtSplitBound = false
                    }
                    let start = dragStartRightWidth ?? currentRightWidth
                    // 向左拖（translation < 0）右栏变宽、视频缩小；向右拖右栏变窄、视频放大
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
        .accessibilityLabel("调整视频与评论区宽度")
        .accessibilityHint("左右拖动调整分栏比例，双击恢复默认比例")
    }

    /// 当前视频真实宽高比（优先分P元数据 → 播放器实时尺寸 → 详情元数据 → 16:9 兜底），安全夹在 0.42...2.8 之间。
    private var effectiveAspectRatio: CGFloat {
        let activePageDim = detail?.view.pages?.first { $0.cid == activePageCid }?.dimension?.aspectRatio
        let liveRatio: CGFloat? = {
            let bvidMatch = detail?.view.bvid ?? bvid
            guard player.isLoaded(bvid: bvidMatch, cid: activePageCid) else { return nil }
            return player.videoAspectRatio
        }()
        let fallbackDim = detail?.view.dimension?.aspectRatio
        let raw = activePageDim ?? liveRatio ?? fallbackDim ?? (16.0 / 9.0)
        guard raw.isFinite, raw > 0 else { return 16.0 / 9.0 }
        return min(max(raw, 0.42), 2.8)
    }

    /// 竖屏视频判据（9:16、3:4、4:5、2:3 等）：大屏下启用「左侧满高竖屏影院 + 右侧全内容面板」专属排版。
    private var isVerticalVideo: Bool {
        effectiveAspectRatio < 0.92
    }

    /// 非紧凑高度下的版式：
    /// - 宽屏 + 竖屏视频：启用专属「左满高竖屏无黑边播放器 + 右简介/评论/相关推荐」双栏影院排版；
    /// - 宽屏 + 横屏/方屏视频：左「自适应无黑边画面 + 信息」、右「可拖动宽度的评论/相关推荐」；
    /// - 窄屏：单栏纵向排布。
    @ViewBuilder
    private func adaptiveContent(_ view: VideoDetailData.VideoView?,
                                 size: CGSize,
                                 wide: Bool) -> some View {
        Group {
            if wide && isVerticalVideo {
                verticalCinemaContent(view, size: size)
            } else {
                standardAdaptiveContent(view, size: size, wide: wide)
            }
        }
        .animation(.smooth(duration: 0.28), value: isVerticalVideo)
        .animation(.smooth(duration: 0.24), value: effectiveAspectRatio)
    }

    /// 大屏竖屏视频专属无边框影院排版：
    /// - 左侧按视频真实比例撑满可用高度（左右零黑边，柔和连续圆角 + 悬浮投影）；
    /// - 右侧集中收纳「简介 / 评论 / 相关推荐」三段切换（并完整支持点击 UP 头像原位展开 UP 主页）。
    private func verticalCinemaContent(_ view: VideoDetailData.VideoView?,
                                       size: CGSize) -> some View {
        let hPad: CGFloat = 20
        let vPad: CGFloat = 14
        let gap: CGFloat = 18
        let aspect = effectiveAspectRatio

        let maxStageHeight = max(size.height - vPad * 2, 260)
        let minRightWidth: CGFloat = 340
        let idealRightWidth = min(max(size.width * 0.44, minRightWidth), 600)
        let maxStageWidth = max(size.width - idealRightWidth - hPad * 2 - gap, 220)
        let fitWidthByHeight = maxStageHeight * aspect
        let stageWidth = min(fitWidthByHeight, maxStageWidth)
        let stageHeight = min(stageWidth / aspect, maxStageHeight)
        let actualRightWidth = min(max(size.width - stageWidth - hPad * 2 - gap, minRightWidth), 640)
        #if os(iOS)
        let cornerRadius: CGFloat = 24
        #else
        let cornerRadius: CGFloat = 18
        #endif

        return HStack(alignment: .center, spacing: gap) {
            Spacer(minLength: 0)

            // 左侧：满高无黑边竖屏播放器舞台
            playerStageContent
                .frame(width: stageWidth, height: stageHeight)
                .background(Color.black)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(.white.opacity(0.10), lineWidth: 0.75)
                        .allowsHitTesting(false)
                }
                .shadow(color: .black.opacity(0.16), radius: 14, y: 6)

            // 右侧：承载简介 / 评论 / 相关推荐 / 内嵌 UP 主页的统一圆角面板
            verticalRightPanel(view)
                .frame(width: actualRightWidth, height: maxStageHeight)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, hPad)
        .padding(.vertical, vPad)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if os(iOS)
        .background(Color(uiColor: .systemGroupedBackground))
        #endif
    }

    private func verticalRightPanel(_ view: VideoDetailData.VideoView?) -> some View {
        VStack(spacing: 0) {
            if let upMid = inspectorUpMid {
                inspectorUpHeader(mid: upMid)
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 10)

                Divider().opacity(0.45)

                UpProfileView(mid: upMid, isEmbeddedInInspector: true)
                    .id(upMid)
                    .transition(.opacity)
            } else {
                Picker("详情分区", selection: $portraitTab) {
                    Text("简介").tag(PortraitTab.info)
                    Text(commentTabTitle).tag(PortraitTab.comments)
                    Text("相关推荐").tag(PortraitTab.related)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 12)
                #if os(iOS)
                .sensoryFeedback(.selection, trigger: portraitTab)
                #endif

                Divider().opacity(0.45)

                switch portraitTab {
                case .info:
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            if let view {
                                #if os(iOS)
                                iPadInfoSections(view)
                                #else
                                videoInfoSection(view)
                                #endif
                            } else {
                                previewInfoBanner
                            }
                            Spacer(minLength: 28)
                        }
                        .padding(16)
                    }
                case .comments:
                    if let view {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 12) {
                                commentHeader(aid: view.aid)
                                commentSection(view)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 12)
                        }
                        .autoLoadMore { await loadMoreComments(aid: view.aid) }

                        Divider().opacity(0.45)
                        commentComposerBar(view)
                            .padding(.bottom, 4)
                    } else {
                        Spacer(minLength: 0)
                    }
                case .related:
                    ScrollView {
                        relatedVideosList()
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                    }
                }
            }
        }
        #if os(iOS)
        .sensoryFeedback(.selection, trigger: inspectorUpMid)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        #else
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.65))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
                .allowsHitTesting(false)
        }
        #endif
    }

    /// 常规横屏 / 方屏 / 超宽屏版式：单栏与两栏是**同一棵视图树**，档位只决定右栏宽度。
    private func standardAdaptiveContent(_ view: VideoDetailData.VideoView?,
                                         size: CGSize,
                                         wide: Bool) -> some View {
        let commentWidth = wide ? resolvedCommentColumnWidth(for: size.width) : 0
        let infoPadding: CGFloat = wide ? 20 : (horizontalSizeClass == .compact ? 16 : 24)
        return HStack(alignment: .top, spacing: 0) {
            // 左栏：画面固定在顶部，下面的视频信息自己滚动
            VStack(spacing: 0) {
                playerBlock

                #if os(iOS)
                if !wide {
                    // iPhone 竖屏三段原生切换：吸顶「简介 / 评论（总数）/ 相关推荐」
                    Picker("详情分区", selection: $portraitTab) {
                        Text("简介").tag(PortraitTab.info)
                        Text(commentTabTitle).tag(PortraitTab.comments)
                        Text("相关推荐").tag(PortraitTab.related)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .sensoryFeedback(.selection, trigger: portraitTab)

                    Divider()

                    switch portraitTab {
                    case .info:
                        ScrollView {
                            VStack(alignment: .leading, spacing: 16) {
                                if let view {
                                    videoInfoSection(view)
                                } else {
                                    previewInfoBanner
                                }
                                Spacer(minLength: 32)
                            }
                            .padding(.horizontal, infoPadding)
                            .padding(.top, 12)
                            .padding(.bottom, 24)
                        }
                    case .comments:
                        if let view {
                            VStack(spacing: 0) {
                                ScrollView {
                                    VStack(alignment: .leading, spacing: 12) {
                                        commentHeader(aid: view.aid)
                                        commentSection(view)
                                        Spacer(minLength: 24)
                                    }
                                    .padding(.horizontal, infoPadding)
                                    .padding(.top, 10)
                                }
                                .autoLoadMore { await loadMoreComments(aid: view.aid) }

                                Divider()
                                commentComposerBar(view)
                            }
                        } else {
                            Spacer(minLength: 0)
                        }
                    case .related:
                        ScrollView {
                            VStack(alignment: .leading, spacing: 12) {
                                relatedVideosList()
                                Spacer(minLength: 24)
                            }
                            .padding(.horizontal, infoPadding)
                            .padding(.top, 12)
                        }
                    }
                } else {
                    // iPad 宽屏左栏信息区：柔和间距 + 圆角分组面板，彻底告别直角硬分割
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            if let view {
                                iPadInfoSections(view)
                            } else if let preview = VideoPreviewRegistry.lookup(bvid), !preview.title.isEmpty {
                                VStack(alignment: .leading, spacing: 10) {
                                    Text(preview.title)
                                        .font(.title2.bold())
                                    if !preview.ownerName.isEmpty {
                                        Text(preview.ownerName)
                                            .font(.callout.weight(.medium))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .padding(18)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color(uiColor: .secondarySystemGroupedBackground),
                                            in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                            }
                            Spacer(minLength: 32)
                        }
                        .padding(.leading, 20)
                        .padding(.trailing, 2)
                        .padding(.top, 16)
                        .padding(.bottom, 24)
                    }
                }
                #else
                Color.clear
                    .frame(height: 18)

                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if let view {
                            videoInfoSection(view)

                            if !wide {
                                Divider()

                                sidePanelPicker

                                if sidePanelTab == .comments {
                                    commentHeader(aid: view.aid)
                                    commentComposerBar(view)
                                    commentSection(view)
                                } else {
                                    relatedVideosList()
                                }
                            }
                        } else {
                            previewInfoBanner
                        }

                        Spacer(minLength: 40)
                    }
                    .contentWidth(alignment: wide ? .leading : .center)
                    .padding(.horizontal, infoPadding)
                    .padding(.bottom, 24)
                }
                .autoLoadMore(enabled: !wide && view != nil && sidePanelTab == .comments) {
                    if let aid = view?.aid {
                        await loadMoreComments(aid: aid)
                    }
                }
                #endif
            }
            .frame(maxWidth: .infinity)

            if wide {
                splitResizeHandle(totalWidth: size.width, currentRightWidth: commentWidth)
            }

            // 右栏：iPad 悬浮圆角评论检视器 / macOS 独立评论列
            VStack(spacing: 0) {
                if wide {
                    commentColumn(view)
                } else {
                    Color.clear
                }
            }
            .frame(width: commentWidth)
            .clipped()
        }
        .coordinateSpace(name: "videoDetailSplit")
        #if os(iOS)
        .background(wide ? Color(uiColor: .systemGroupedBackground) : Color(uiColor: .systemBackground))
        #endif
    }

    #if os(iOS)
    /// iPad 宽屏左栏卡片化信息组：标题/UP 主/操作栏/发弹幕归为主卡片，简介/选集/相关推荐各成柔和同心圆角面板。
    @ViewBuilder
    private func iPadInfoSections(_ view: VideoDetailData.VideoView) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(view.title)
                .font(.title2.bold())
                .textSelection(.enabled)

            infoRow(view)

            actionBar(view)

            danmakuQuickBar
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 20, style: .continuous))

        if queue.contains(bvid: view.bvid) {
            queueBanner
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(uiColor: .secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }

        if let pages = view.pages, pages.count > 1 {
            partSelector(pages)
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(uiColor: .secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }

        if let season = view.ugcSeason {
            ugcSeasonSection(season, currentBvid: view.bvid)
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(uiColor: .secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }

        if !chapters.isEmpty {
            chaptersSection
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(uiColor: .secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }

        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("简介").font(.headline)
                Spacer()
                if view.desc.count > 70 || view.desc.contains("\n") {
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
            RichText(text: view.desc.isEmpty ? "该视频没有简介" : view.desc,
                     font: .callout, lineSpacing: 4)
                .foregroundStyle(.secondary)
                .lineLimit(isDescExpanded ? nil : 3)

            if !tags.isEmpty {
                FlowLayout(spacing: 8) {
                    ForEach(tags) { tag in
                        tagButton(tag)
                    }
                }
                .padding(.top, 4)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
    #endif

    private var danmakuQuickBar: some View {
        Button {
            if requireLogin() {
                showDanmakuComposer = true
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "text.bubble.fill")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text("发一条友善的弹幕见证当下…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("发弹幕")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("发送弹幕")
    }

    private var commentTabTitle: String {
        if let commentTotal, commentTotal > 0 {
            return "评论 \(Formatters.count(commentTotal))"
        }
        return "评论"
    }

    /// 视频信息：工具行、标题、UP 主与数据、操作栏、分P、合集、简介、TAG、相关推荐。
    @ViewBuilder
    private func videoInfoSection(_ view: VideoDetailData.VideoView) -> some View {
        playbackToolbar

        Text(view.title)
            .font(.title3.bold())
            .textSelection(.enabled)

        infoRow(view)

        actionBar(view)

        danmakuQuickBar

        if queue.contains(bvid: view.bvid) {
            queueBanner
                .padding(12)
                .background(Color.primary.opacity(0.05),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }

        if let pages = view.pages, pages.count > 1 {
            partSelector(pages)
        }

        if let season = view.ugcSeason {
            ugcSeasonSection(season, currentBvid: view.bvid)
        }

        if !chapters.isEmpty {
            chaptersSection
        }

        Divider()

        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("简介").font(.headline)
                Spacer()
                if view.desc.count > 70 || view.desc.contains("\n") {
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
            RichText(text: view.desc.isEmpty ? "该视频没有简介" : view.desc,
                     font: .callout, lineSpacing: 4)
                .foregroundStyle(.secondary)
                .lineLimit(isDescExpanded ? nil : 3)
        }

        if !tags.isEmpty {
            FlowLayout(spacing: 8) {
                ForEach(tags) { tag in
                    tagButton(tag)
                }
            }
            .padding(.top, 8)
        }
    }

    /// 合集选集（`ugc_season`）
    @ViewBuilder
    private func ugcSeasonSection(_ season: VideoDetailData.UGCSeason, currentBvid: String) -> some View {
        let episodes = season.sections?.flatMap { $0.episodes ?? [] } ?? []
        if !episodes.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Label("合集 · \(season.title)", systemImage: "rectangle.stack")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Text("共 \(season.epCount ?? episodes.count) 集")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 8) {
                        ForEach(episodes) { ep in
                            if let epBvid = ep.bvid ?? BVid.from(aid: ep.aid) {
                                let isCurrent = epBvid == currentBvid
                                BiliLink(value: epBvid) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(ep.title)
                                            .font(.caption.weight(isCurrent ? .semibold : .regular))
                                            .foregroundStyle(isCurrent ? Color.accentColor : Color.primary)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                        if let dur = ep.arc?.duration, dur > 0 {
                                            Text(Formatters.duration(dur))
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .monospacedDigit()
                                        }
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 8)
                                    .frame(width: 156, alignment: .leading)
                                    .background(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .fill(isCurrent ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06))
                                    )
                                }
                                .buttonStyle(.plain)
                                .disabled(isCurrent)
                            }
                        }
                    }
                }
            }
        }
    }

    /// 评论 / 相关推荐 原生分段切换控件
    private var sidePanelPicker: some View {
        Picker("侧栏分区", selection: $sidePanelTab) {
            Text(commentTabTitle).tag(SidePanelTab.comments)
            Text("相关推荐").tag(SidePanelTab.related)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        #if os(iOS)
        .sensoryFeedback(.selection, trigger: sidePanelTab)
        #endif
    }

    /// 相关视频推荐列表（用于标签页内，不重复显示大标题）
    @ViewBuilder
    private func relatedVideosList() -> some View {
        let items = detail?.related ?? []
        if items.isEmpty {
            ContentUnavailableView("暂无相关推荐", systemImage: "film.stack")
                .frame(maxWidth: .infinity)
                .padding(.vertical, 36)
        } else {
            LazyVStack(spacing: 12) {
                ForEach(items.prefix(20)) { item in
                    let statsText: String = {
                        guard let stat = item.stat else { return "" }
                        return "\(Formatters.count(stat.view)) 播放 · \(Formatters.count(stat.danmaku)) 弹幕"
                    }()
                    BiliLink(value: item.bvid) {
                        MediaListRow(
                            coverURL: item.pic,
                            title: item.title,
                            line2: item.owner?.name ?? "",
                            line3: statsText,
                            durationText: Formatters.duration(item.duration)
                        )
                    }
                    .buttonStyle(.plain)
                    .videoContextMenu(bvid: item.bvid,
                                      aid: item.aid,
                                      title: item.title,
                                      upMid: item.owner?.mid,
                                      upName: item.owner?.name)
                }
            }
        }
    }

    /// 右侧检视器内嵌 UP 主页顶部栏：提供「返回评论」「恢复全屏 UP 主页」与「关闭」按钮。
    private func inspectorUpHeader(mid: Int) -> some View {
        HStack(spacing: 10) {
            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                    inspectorUpMid = nil
                    inspectorUpName = nil
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left")
                        .font(.subheadline.weight(.semibold))
                    Text("评论")
                        .font(.subheadline.weight(.medium))
                }
                .foregroundStyle(Color.accentColor)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("返回评论区")

            Spacer(minLength: 4)

            Text(inspectorUpName ?? "UP 主页")
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 4)

            BiliLink(value: UpRoute(mid: mid)) {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 28, height: 28)
                    .background(Color.primary.opacity(0.08), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .simultaneousGesture(TapGesture().onEnded {
                player.pauseForNavigation()
                danmaku.reset()
            })
            .help("全屏打开 UP 主页")
            .accessibilityLabel("全屏打开 UP 主页")

            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                    inspectorUpMid = nil
                    inspectorUpName = nil
                }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 20))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("关闭 UP 主页并返回评论")
            .accessibilityLabel("关闭 UP 主页并返回评论")
        }
    }

    /// 右栏：iPadOS 26 浮动圆角检视器 / macOS 独立侧栏（顶部标签切换「评论 / 相关推荐」，
    /// 点击 UP 主头像时原位展开 UP 主页，支持全屏展开与一键返回评论）。
    private func commentColumn(_ view: VideoDetailData.VideoView?) -> some View {
        #if os(iOS)
        VStack(spacing: 0) {
            if let upMid = inspectorUpMid {
                inspectorUpHeader(mid: upMid)
                    .padding(.horizontal, 14)
                    .padding(.top, 12)
                    .padding(.bottom, 10)

                Divider().opacity(0.45)

                UpProfileView(mid: upMid, isEmbeddedInInspector: true)
                    .id(upMid)
                    .transition(.opacity)
            } else {
                sidePanelPicker
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                    .padding(.bottom, 12)

                Divider().opacity(0.45)

                if sidePanelTab == .comments {
                    if let view {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 12) {
                                commentHeader(aid: view.aid)
                                commentSection(view)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 12)
                        }
                        .autoLoadMore { await loadMoreComments(aid: view.aid) }

                        Divider().opacity(0.45)
                        commentComposerBar(view)
                            .padding(.bottom, 4)
                    } else {
                        Spacer(minLength: 0)
                    }
                } else {
                    ScrollView {
                        relatedVideosList()
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                    }
                }
            }
        }
        .sensoryFeedback(.selection, trigger: inspectorUpMid)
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
            if let upMid = inspectorUpMid {
                inspectorUpHeader(mid: upMid)
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 10)

                Divider()

                UpProfileView(mid: upMid, isEmbeddedInInspector: true)
                    .id(upMid)
                    .transition(.opacity)
            } else {
                sidePanelPicker
                    .padding(.horizontal, 20)
                    .padding(.top, 14)
                    .padding(.bottom, 12)

                Divider()

                if sidePanelTab == .comments {
                    if let view {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 12) {
                                commentHeader(aid: view.aid)
                                commentSection(view)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 12)
                        }
                        .autoLoadMore { await loadMoreComments(aid: view.aid) }

                        Divider()
                        commentComposerBar(view)
                    } else {
                        Spacer(minLength: 0)
                    }
                } else {
                    ScrollView {
                        relatedVideosList()
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 12)
                    }
                }
            }
        }
        #endif
    }

    // MARK: - 分P选集

    /// 当前应播放的分P cid：用户点选优先，未选时用详情默认 cid（第一个分P）。
    private var activePageCid: Int {
        guard let view = detail?.view else { return 0 }
        if let selectedPageCid,
           view.pages?.contains(where: { $0.cid == selectedPageCid }) == true {
            return selectedPageCid
        }
        return view.cid
    }

    /// 下载入口用的请求描述：跟着当前选中的分P 走，并携带封面/UP/时长供离线元数据展示。
    private func downloadRequest(for view: VideoDetailData.VideoView) -> DownloadRequest {
        let cid = activePageCid
        let page = view.pages?.first { $0.cid == cid }
        return DownloadRequest(bvid: view.bvid,
                               cid: cid,
                               title: view.title,
                               pageTitle: page?.part,
                               pageIndex: page?.page,
                               coverURL: view.pic,
                               ownerName: view.owner.name,
                               ownerMid: view.owner.mid,
                               duration: page?.duration ?? view.duration)
    }

    /// 分P选集：标题行 + 可横向滑动的分P卡片列表（点击切换播放）。
    private func partSelector(_ pages: [VideoDetailData.VideoPage]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("共 \(pages.count) 个分P", systemImage: "list.number")
                .font(.caption)
                .foregroundStyle(.secondary)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 8) {
                    ForEach(pages) { page in
                        partCard(page)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    /// 单个分P卡片：序号 + 标题 + 时长，横向排布、高度紧凑。
    private func partCard(_ page: VideoDetailData.VideoPage) -> some View {
        let isCurrent = page.cid == activePageCid
        return Button {
            Task { await selectPart(page) }
        } label: {
            HStack(spacing: 8) {
                Text("P\(page.page)")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(isCurrent ? Color.white : Color.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(isCurrent ? Color.pink : Color.primary.opacity(0.1)))

                VStack(alignment: .leading, spacing: 2) {
                    Text(page.part)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    Text(Formatters.duration(page.duration))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }

                Spacer(minLength: 0)

                if isCurrent {
                    Image(systemName: "play.fill")
                        .font(.caption2)
                        .foregroundStyle(Color.pink)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(width: 210, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 10)
                    .fill(isCurrent ? Color.pink.opacity(0.1) : Color.cardSolidBackground)
                    .overlay {
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(isCurrent ? Color.pink.opacity(0.45) : Color.primary.opacity(0.1), lineWidth: 1)
                    }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverScale(scale: 1.02)
    }

    /// 切换分P：重载播放器与弹幕；播放窗口保持吸附，流程与首次进入一致。
    private func selectPart(_ page: VideoDetailData.VideoPage) async {
        guard let view = detail?.view else { return }
        let cid = page.cid
        selectedPageCid = cid
        guard player.cid != cid || player.player == nil else { return }
        danmaku.reset()
        danmakuHeatmap = []
        subtitles = []
        currentSubtitleId = nil
        subtitleCues = []
        chapters = []
        async let playerTask: Void = player.load(aid: view.aid, bvid: view.bvid, cid: cid)
        async let dmTask: Void = loadDanmaku(cid: cid)
        async let metaTask: Void = loadPlayerMeta(bvid: view.bvid, cid: cid)
        _ = await (playerTask, dmTask, metaTask)
    }

    /// 播放画面区域。
    ///
    /// **几何由这里统一决定，播放器只负责填满**。
    ///
    /// 之前的问题：加载态用 `Rectangle`（严格服从外层的 `aspectRatio(.fit)`），
    /// 而 `IOSPlayerViewController`（`UIViewControllerRepresentable`）没有任何内在
    /// 尺寸，SwiftUI 会把它按「可用空间」撑开——于是视频一加载完，画面高度突然从
    /// 16:9 撑到可用高度，表现为「两侧被拉长、画面被裁」。
    ///
    /// 现在改成：外层用 `Color.black` 画底板并**显式给出 16:9 的固定高度**，
    /// 播放器作为 overlay 铺在这个盒子里。加载态、失败态、播放态三种情况共用
    /// 同一个盒子，转换时几何零变化。
    @ViewBuilder
    private var playerSection: some View {
        playerStageContent
            .background { Color.black }
            // 按真实宽高比动态贴合容器（16:9 / 21:9 / 4:3 / 1:1 均零黑边自适应）
            .modifier(PlayerAspectBox(aspect: effectiveAspectRatio))
            .clipped()
    }

    @ViewBuilder
    private var playerStageContent: some View {
        playerStage
            .clipped()
            .overlay { playerBorder }
        #if os(macOS)
        // 只有 macOS 需要知道画面的屏幕位置（分离窗口要精确覆盖到画面上）
        .background(
            PlayerAreaReporter(onFrame: { frame in
                playerArea.frame = frame
            })
        )
        #endif
    }

    /// 画面内容（加载 / 失败 / 播放三态）。放在与底板同尺寸的盒子里。
    @ViewBuilder
    private var playerStage: some View {
        switch player.state {
        case .idle, .loading:
            ZStack {
                Color.black
                if let pic = detail?.view.pic ?? VideoPreviewRegistry.lookup(bvid)?.pic, !pic.isEmpty {
                    RemoteImage(url: Formatters.https(pic), variant: .card)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                }
                ProgressView()
                    .tint(.white)
                    .controlSize(.regular)
            }
        case .failed:
            ZStack {
                Color.black
                PlayerPlaceholderView(content: .failed(icon: "play.slash",
                                                       title: "播放失败",
                                                       detail: player.errorMessage ?? "未知错误") {
                    await retryPlayer()
                })
            }
        case .ready:
            if isPlayingInline, player.player != nil {
                // 播放器只负责填满给定的盒子：`.frame(maxWidth:.infinity, maxHeight:.infinity)`
                // 保证它接受外层尺寸，而不是反过来撑大外层。
                surface()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // 画面已移入播放窗口（分离/全屏）：页面位置留空
                Color.clear
            }
        }
    }

    /// 非播放态的一圈细边（播放中不画，保持画面干净）。
    @ViewBuilder
    private var playerBorder: some View {
        if !isPlayingInline {
            Rectangle()
                .strokeBorder(.white.opacity(0.08), lineWidth: 1)
        }
    }

    /// 画面当前是否正在页面内播放（决定页面显示播放组件还是空位）。
    private var isPlayingInline: Bool {
        player.state == .ready && player.player != nil && !playbackWindow.isOpen
    }

    /// 视频下方那一行（仅 macOS）：观看人数、弹幕开关、分离窗口与清晰度切换。
    ///
    /// iOS 上这一行整行不再出现：弹幕开关、弹幕设置、画质、倍速都已经收进画面里的
    /// 控制栏（见 `IOSPlayerControlOverlay`），观看人数画在画面左上角，再留一行就是
    /// 同一批功能摆两处。macOS 保持原样。
    @ViewBuilder
    private var playbackToolbar: some View {
        #if os(iOS)
        EmptyView()
        #else
        if player.player != nil {
            HStack(spacing: 16) {
                if let text = player.onlineText {
                    HStack(spacing: 4) {
                        Image(systemName: "person.2.fill")
                        Text("\(text) 人在看")
                            .monospacedDigit()
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("同时在看的观众数")
                }

                Button {
                    danmakuEnabled.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: danmakuEnabled ? "text.bubble.fill" : "text.bubble")
                        Text("弹幕")
                    }
                    .font(.caption)
                    .foregroundStyle(danmakuEnabled ? Color.primary : Color.secondary)
                }
                .buttonStyle(.plain)
                .help(danmakuEnabled ? "关闭弹幕" : "开启弹幕")

                Button {
                    showDanmakuSettings = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "slider.horizontal.3")
                        Text("弹幕设置")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("调整不透明度、字号、显示区域、速度与显示类型")
                .popover(isPresented: $showDanmakuSettings, arrowEdge: .bottom) {
                    DanmakuSettingsCard()
                        // iPhone 上 popover 默认会自适应成 sheet / 全屏 cover，
                        // 一个设置小卡片被拉成整屏很突兀；显式要求紧凑宽度下仍按 popover 呈现。
                        .biliPresentationCompactPopover()
                }

                // iOS 上这里原本还挂着一个倍速 Menu（因为系统 AVPlayerViewController
                // 控制栏没有倍速入口）。产品要求删掉：它和弹幕设置并排、又多占一行，
                // 倍速改从画面控制栏走。macOS 自绘控制栏里的倍速保留。

                #if os(macOS)
                Button {
                    toggleDetach()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: playbackWindow.isDetached ? "pin" : "pin.slash")
                        Text(playbackWindow.isDetached ? "吸附回播放页" : "分离窗口")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(playbackWindow.isDetached ? "把画面收回播放页" : "把画面分离为独立窗口")
                #endif

                Spacer(minLength: 0)

                if !player.qualities.isEmpty {
                    // 原生 Menu：与画面内控制栏的画质入口（PlayerControlBar.qualityMenu）
                    // 同一套实现，同页不再并存「原生菜单 + 自绘卡」两种样式。
                    // 顺带白拿键盘导航 / VoiceOver，且 iPhone 上不会被拉成整屏 sheet。
                    Menu {
                        ForEach(player.qualities) { quality in
                            Button {
                                Task { await player.selectQuality(quality) }
                            } label: {
                                if quality.id == player.currentQualityId {
                                    Label(quality.name, systemImage: "checkmark")
                                } else {
                                    Text(quality.name)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "gear")
                            Text(player.currentQualityName ?? "清晰度")
                            Image(systemName: "chevron.up.chevron.down")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("清晰度")
                }
            }
        }
        #endif
    }

    private func infoRow(_ view: VideoDetailData.VideoView) -> some View {
        // 联合投稿视频：顶部横向展示全部创作团队成员（头像/昵称/分工/粉丝数），点击直达对应 UP 主页；
        // 发布时间与播放统计收在下方保持整洁。
        Group {
            if let staff = view.staff, staff.count > 1 {
                VStack(alignment: .leading, spacing: 10) {
                    staffSection(staff)
                    HStack(spacing: 14) {
                        publishTimeTag(view.pubdate)
                        statsSection(view)
                        Spacer(minLength: 0)
                    }
                }
            } else if horizontalSizeClass == .compact {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        ownerSection(view)
                        Spacer(minLength: 0)
                    }
                    HStack(spacing: 14) {
                        publishTimeTag(view.pubdate)
                        statsSection(view)
                        Spacer(minLength: 0)
                    }
                }
            } else {
                HStack(spacing: 14) {
                    ownerSection(view)
                    Spacer()
                    publishTimeTag(view.pubdate)
                    statsSection(view)
                }
            }
        }
    }

    /// 联合投稿创作团队横向列表：支持点击任意成员查看主页（宽屏在右侧检视器原位展开，窄屏推入页面）。
    private func staffSection(_ staff: [VideoDetailData.StaffMember]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("联合投稿 · \(staff.count) 人", systemImage: "person.2.fill")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(staff) { member in
                        staffChip(member)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    @ViewBuilder
    private func staffChip(_ member: VideoDetailData.StaffMember) -> some View {
        let isShowingInInspector = isWideLayout && inspectorUpMid == member.mid
        let content = HStack(spacing: 8) {
            RemoteImage(url: Formatters.https(member.face ?? ""), variant: .avatar)
                .frame(width: 32, height: 32)
                .clipShape(Circle())
                .overlay(
                    Circle()
                        .strokeBorder(isShowingInInspector ? Color.accentColor : .clear, lineWidth: 2)
                )

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(member.name)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(isShowingInInspector ? Color.accentColor : .primary)
                        .lineLimit(1)
                    if !member.title.isEmpty {
                        Text(member.title)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(isShowingInInspector ? Color.accentColor : .secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(
                                (isShowingInInspector ? Color.accentColor : Color.primary).opacity(0.08),
                                in: Capsule(style: .continuous)
                            )
                    }
                }
                if let follower = member.follower, follower > 0 {
                    Text("\(Formatters.count(follower)) 粉丝")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            isShowingInInspector ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.05),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

        if isWideLayout {
            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                    if isShowingInInspector {
                        inspectorUpMid = nil
                        inspectorUpName = nil
                    } else {
                        inspectorUpMid = member.mid
                        inspectorUpName = member.name
                    }
                }
            } label: {
                content
            }
            .buttonStyle(.plain)
            .help(isShowingInInspector ? "返回评论区" : "在侧栏查看 \(member.name) 的主页")
        } else {
            BiliLink(value: UpRoute(mid: member.mid)) {
                content
            }
            .buttonStyle(.plain)
            .simultaneousGesture(TapGesture().onEnded {
                player.pauseForNavigation()
                danmaku.reset()
            })
        }
    }

    /// UP 主头像 + 昵称 + 关注按钮
    @ViewBuilder
    private func ownerSection(_ view: VideoDetailData.VideoView) -> some View {
        if isWideLayout {
            let isShowingInInspector = inspectorUpMid == view.owner.mid
            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                    if isShowingInInspector {
                        inspectorUpMid = nil
                        inspectorUpName = nil
                    } else {
                        inspectorUpMid = view.owner.mid
                        inspectorUpName = view.owner.name
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    RemoteImage(url: Formatters.https(view.owner.face ?? ""), variant: .avatar)
                        .frame(width: 30, height: 30)
                        .clipShape(Circle())
                        .overlay(
                            Circle()
                                .strokeBorder(isShowingInInspector ? Color.accentColor : .clear, lineWidth: 2)
                        )
                    Text(view.owner.name)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(isShowingInInspector ? Color.accentColor : .primary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isShowingInInspector ? "返回评论区" : "在侧栏查看 UP 主页")
        } else {
            BiliLink(value: UpRoute(mid: view.owner.mid)) {
                HStack(spacing: 8) {
                    RemoteImage(url: Formatters.https(view.owner.face ?? ""), variant: .avatar)
                        .frame(width: 30, height: 30)
                        .clipShape(Circle())
                    Text(view.owner.name)
                        .font(.callout.weight(.medium))
                }
            }
            .buttonStyle(.plain)
            .simultaneousGesture(TapGesture().onEnded {
                // 点 UP 主是「被新页面盖住」，不是离开播放页：暂停就好（进度留着），
                // 从 UP 主页返回时会接着刚才的位置继续放。
                player.pauseForNavigation()
                danmaku.reset()
            })
        }
        if !session.loggedIn || !relationLoaded {
            EmptyView()
        } else if isFollowing {
            Button("已关注") {
                showUnfollowConfirm = true
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .confirmationDialog("取消关注 \(view.owner.name)？",
                                isPresented: $showUnfollowConfirm,
                                titleVisibility: .visible) {
                Button("取消关注", role: .destructive) {
                    Task { await unfollow(mid: view.owner.mid) }
                }
                Button("保留关注", role: .cancel) {}
            }
        } else {
            Button("+关注") { Task { await follow(mid: view.owner.mid) } }
                .buttonStyle(.borderedProminent).tint(.pink).controlSize(.small)
        }
    }

    /// 播放量 / 弹幕数 / 点赞数
    @ViewBuilder
    private func statsSection(_ view: VideoDetailData.VideoView) -> some View {
        stat(view.stat.view, "play.fill")
        stat(view.stat.danmaku, "text.bubble.fill")
        stat(view.stat.like, "hand.thumbsup.fill")
    }

    /// 发布时间标签：与播放量等并排，悬停（iOS 长按）可看完整日期。
    ///
    /// 相对时间用现成的 `Formatters.timeAgo`：一个月内是「N 天前」，
    /// 更早自动退回 `yyyy-MM-dd`，这正好是 B 站自己那套显示规则。
    @ViewBuilder
    private func publishTimeTag(_ timestamp: Int) -> some View {
        if timestamp > 0 {
            HStack(spacing: 4) {
                Image(systemName: "calendar")
                Text(Formatters.timeAgo(timestamp))
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background {
                Capsule().fill(Color.primary.opacity(0.07))
            }
            .help("发布于 \(Self.absoluteDateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(timestamp))))")
        }
    }

    /// 标签悬停提示里的完整时间。
    private static let absoluteDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    // MARK: - 点赞 / 投币 / 收藏 / 分享

    private func actionBar(_ view: VideoDetailData.VideoView) -> some View {
        // 动作栏又加了一项（下载），iPhone 的宽度放不下原来的 28pt 间距，
        // 紧凑宽度下收窄到 12（每一项都保证 44pt 热区后，14 在 iPhone SE 上会溢出）；
        // macOS 的 horizontalSizeClass 是 nil，间距维持原样。
        HStack(spacing: horizontalSizeClass == .compact ? 12 : 28) {
            LikeChargeButton(
                liked: liked,
                likeCount: likeCount,
                onTap: { Task { await toggleLike() } },
                onTriple: { Task { await triple() } }
            )

            // 投币：图标在上、数字在下，与点赞/收藏完全同款。
            //
            // 为什么不用 Menu：macOS 的 Menu 走 NSButton 机制，会丢弃 label 内部的排版
            // （图标和数字变并排）；上一版用「透明 Menu 覆盖」保住排版，代价是命中区
            // 只剩 6×14pt（实测），鼠标几乎点不到、点到的也常常是窗口标题栏。
            //
            // 现在用原生 Button + 原生 popover：排版由 VStack 决定，命中区由 Button
            // 撑满 44pt，选择面板是系统 popover，两端手感一致，也有完整的无障碍标签。
            Button {
                if requireLogin() {
                    showCoinPicker = true
                }
            } label: {
                VStack(spacing: 3) {
                    Image(systemName: myCoins > 0 ? "dollarsign.circle.fill" : "dollarsign.circle")
                    Text(Formatters.count(coinCount))
                        .font(.caption2)
                }
                .foregroundStyle(myCoins > 0 ? Color.orange : Color.primary)
                // 44×44 命中区：整块热区都可点，不再依赖 6pt 宽的透明 Menu
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverScale(scale: 1.06)
            .help(myCoins >= 2 ? "已投满 2 枚硬币" : "投币")
            .accessibilityLabel(myCoins > 0 ? "已投 \(myCoins) 枚硬币" : "投币")
            .popover(isPresented: $showCoinPicker, arrowEdge: .bottom) {
                CoinPickerCard(given: myCoins) { count in
                    showCoinPicker = false
                    Task { await coin(multiply: count) }
                }
                // iPhone 上 popover 默认会被拉成整屏 sheet（与播放页各弹层同一处理）
                .biliPresentationCompactPopover()
            }

            Button {
                Task { await toggleFavorite() }
            } label: {
                VStack(spacing: 3) {
                    Image(systemName: faved ? "bookmark.fill" : "bookmark")
                    Text(Formatters.count(favCount))
                        .font(.caption2)
                }
                .foregroundStyle(faved ? Color.blue : Color.primary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverScale(scale: 1.06)
            .accessibilityLabel(faved ? "取消收藏" : "收藏")

            // 按钮本体就是 ShareLink：点一下直接在按钮旁弹出系统分享面板。
            //
            // 不能把 ShareLink 包进 Menu——菜单关闭后分享面板失去锚点，
            // 会改从窗口顶部弹出（上一版的 bug）。
            if let shareURL {
                biliShareButton(item: shareURL) {
                    VStack(spacing: 3) {
                        Image(systemName: "arrowshape.turn.up.right")
                        Text("分享")
                            .font(.caption2)
                    }
                    .foregroundStyle(.primary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                // 新系统是 ShareLink（自带按钮样式，这里改成 .plain 与点赞/投币/收藏/
                // 稍后再看一致）；iOS 15 是普通按钮 + UIActivityViewController。
                .buttonStyle(.plain)
                .hoverScale(scale: 1.06)
                .help("分享这个视频")
                .accessibilityLabel("分享")
            }

            Button { Task { await addToWatchLater() } } label: {
                VStack(spacing: 3) {
                    Image(systemName: watchLaterAdded ? "clock.fill" : "clock")
                    Text("稍后再看").font(.caption2)
                }
                .foregroundStyle(watchLaterAdded ? .pink : .primary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverScale(scale: 1.06)
            .accessibilityLabel(watchLaterAdded ? "从稍后再看移除" : "加入稍后再看")

            // 下载入口：直连全局下载中心（支持多 P 勾选、合集批量、弹幕/字幕可选）
            DownloadActionItem(request: downloadRequest(for: view),
                               pages: view.pages ?? [],
                               season: view.ugcSeason)

            Spacer()
        }
        .font(.title3)
        // 动作栏整体保证 44pt 高：HIG 的最小可点尺寸，手机上点赞/投币/收藏
        // 原先的热区只有 ~36pt 且相邻仅隔 14pt，很容易点到隔壁
        .frame(minHeight: 44)
        .padding(.vertical, 4)
    }

    private func toggleLike() async {
        guard requireLogin(), !likeBusy else { return }
        guard let view = detail?.view else { return }
        likeBusy = true
        defer { likeBusy = false }
        do {
            try await UserActionService().like(aid: view.aid, bvid: view.bvid, liked: !liked)
            withAnimation(.snappy(duration: 0.2)) {
                liked.toggle()
                likeCount = max(0, likeCount + (liked ? 1 : -1))
            }
            #if os(iOS)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            #endif
        } catch {
            actionError = error.localizedDescription
        }
    }

    /// 一键三连：点赞 + 投币 1 枚 + 收藏到默认收藏夹。
    private func triple() async {
        guard requireLogin(), !likeBusy else { return }
        guard let view = detail?.view else { return }
        likeBusy = true
        defer { likeBusy = false }
        do {
            try await UserActionService().triple(aid: view.aid, bvid: view.bvid)
            withAnimation(.snappy(duration: 0.22)) {
                if !liked { liked = true; likeCount += 1 }
                if !faved { faved = true; favCount += 1 }
            }
            #if os(iOS)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            #endif
            await syncCoinState(aid: view.aid)
        } catch {
            actionError = error.localizedDescription
        }
    }

    /// 投币。`multiply` 是**本次**投几枚，不是总数；服务端上限是每个视频 2 枚。
    private func coin(multiply: Int) async {
        guard requireLogin() else { return }
        guard let view = detail?.view else { return }
        // 本地先挡住越界与连点：越界时服务端会回 34005，连点会重复投币。
        guard !coinBusy, multiply > 0, myCoins + multiply <= 2 else { return }
        coinBusy = true
        defer { coinBusy = false }
        do {
            try await UserActionService().coin(aid: view.aid, bvid: view.bvid, multiply: multiply)
            myCoins += multiply
            coinCount += multiply
            // 视频总投币数以服务端为准（可能被风控降级或已有并发投币）
            await syncCoinState(aid: view.aid, keepLocalFloor: true)
        } catch {
            actionError = error.localizedDescription
        }
    }

    /// 用服务端返回的「我投了几枚」校准本地状态。
    ///
    /// 三连与投币成功后都走这里：接口成功不等于硬币真的投进去了（已投满时三连
    /// 依旧是成功响应），只有 `/archive/coins` 的 `multiply` 是权威值。
    private func syncCoinState(aid: Int, keepLocalFloor: Bool = false) async {
        guard let mine = try? await UserActionService().coinCount(aid: aid) else { return }
        let resolved = min(max(mine, 0), 2)
        if keepLocalFloor {
            // 刚投成功、接口偶发延迟时不要把刚亮起的图标又灭掉
            myCoins = max(myCoins, resolved)
        } else {
            let delta = resolved - myCoins
            myCoins = resolved
            if delta > 0 { coinCount += delta }
        }
    }

    private func toggleFavorite() async {
        guard requireLogin(), !favBusy else { return }
        guard let view = detail?.view else { return }
        favBusy = true
        defer { favBusy = false }
        do {
            let folders = try await UserActionService().favoriteFolders(aid: view.aid)
            favoriteFolders = folders
            let behavior = FavoriteBehavior(rawValue: UserDefaults.standard.string(forKey: "favoriteBehavior") ?? "") ?? .defaultFolder
            if !faved && behavior == .defaultFolder, let first = folders.first {
                await commitFavorites(addIds: [first.id], delIds: [], stillFaved: true)
            } else {
                showFavoritePicker = true
            }
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func commitFavorites(addIds: [Int], delIds: [Int], stillFaved: Bool) async {
        guard let view = detail?.view else { return }
        guard !addIds.isEmpty || !delIds.isEmpty else { return }
        do {
            try await UserActionService().updateFavorites(aid: view.aid, addIds: addIds, delIds: delIds)
            let wasFaved = faved
            withAnimation(.snappy(duration: 0.2)) {
                faved = stillFaved
                if !wasFaved && stillFaved {
                    favCount += 1
                } else if wasFaved && !stillFaved {
                    favCount = max(0, favCount - 1)
                }
            }
            #if os(iOS)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            #endif
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func addToWatchLater() async {
        guard requireLogin(), !watchLaterBusy, let view = detail?.view else { return }
        watchLaterBusy = true
        defer { watchLaterBusy = false }
        do {
            if watchLaterAdded {
                try await LibraryService().removeFromWatchLater(aid: view.aid)
                withAnimation(.snappy(duration: 0.2)) { watchLaterAdded = false }
            } else {
                try await LibraryService().addToWatchLater(aid: view.aid, bvid: view.bvid)
                withAnimation(.snappy(duration: 0.2)) { watchLaterAdded = true }
            }
            #if os(iOS)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            #endif
        }
        catch { actionError = error.localizedDescription }
    }

    private func requireLogin() -> Bool {
        guard session.loggedIn else {
            showLogin = true
            return false
        }
        return true
    }

    private func follow(mid: Int) async {
        guard requireLogin(), !followBusy else { return }
        followBusy = true
        defer { followBusy = false }
        do {
            try await RelationService().modify(fid: mid, follow: true)
            withAnimation(.snappy(duration: 0.2)) { isFollowing = true }
            #if os(iOS)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            #endif
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func unfollow(mid: Int) async {
        guard requireLogin(), !followBusy else { return }
        followBusy = true
        defer { followBusy = false }
        do {
            try await RelationService().modify(fid: mid, follow: false)
            withAnimation(.snappy(duration: 0.2)) { isFollowing = false }
            #if os(iOS)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            #endif
        } catch {
            actionError = error.localizedDescription
        }
    }

    /// 本视频的网页地址（分享用）。
    private var shareURL: URL? {
        guard let bvid = detail?.view.bvid else { return nil }
        return URL(string: "https://www.bilibili.com/video/\(bvid)")
    }

    private func stat(_ value: Int, _ icon: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
            Text(Formatters.count(value))
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func commentHeader(aid: Int) -> some View {
        HStack {
            if let commentTotal, commentTotal > 0 {
                Text("共 \(Formatters.count(commentTotal)) 条评论")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            } else {
                Text("全部评论")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Menu {
                Picker("排序", selection: $commentSort) {
                    ForEach(CommentService.Sort.allCases) { sort in
                        Text(sort.title).tag(sort)
                    }
                }
            } label: {
                Label(commentSort.title, systemImage: "arrow.up.arrow.down")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .onChange(of: commentSort) { _, _ in
                Task { await loadComments(aid: aid, force: true) }
            }
        }
    }

    private func commentComposerBar(_ view: VideoDetailData.VideoView) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let target = replyTarget {
                HStack(spacing: 6) {
                    Text("回复 @\(target.member?.uname ?? "用户")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        replyTarget = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("取消回复")
                }
                .padding(.horizontal, 12)
                .padding(.top, 6)
            }
            HStack(spacing: 8) {
                TextField(replyTarget == nil ? "发一条友善的评论…" : "输入回复内容…",
                          text: $commentDraft,
                          axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                    )
                    .onSubmit {
                        Task { await submitComment(aid: view.aid) }
                    }

                Button {
                    Task { await submitComment(aid: view.aid) }
                } label: {
                    if isPostingComment {
                        ProgressView().controlSize(.small)
                            .frame(width: 44, height: 36)
                    } else {
                        Text("发送")
                            .font(.callout.weight(.semibold))
                            .padding(.horizontal, 12)
                            .frame(minHeight: 36)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isPostingComment || commentDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    private func commentSection(_ view: VideoDetailData.VideoView) -> some View {
        LazyVStack(alignment: .leading, spacing: 2) {
            ForEach(comments) { comment in
                CommentCardView(comment: comment, aid: view.aid) { target in
                    replyTarget = target
                }
                Divider().opacity(0.4)
            }

            if isLoadingComments {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
            } else if let commentError, comments.isEmpty {
                VStack(spacing: 6) {
                    Text(commentError)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button("点击重试") {
                        Task { await loadComments(aid: view.aid) }
                    }
                    .font(.caption)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 8)
            } else if comments.isEmpty {
                Text("暂无评论")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            } else if hasMoreComments {
                Button {
                    Task { await loadMoreComments(aid: view.aid) }
                } label: {
                    Text("加载更多评论")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func submitComment(aid: Int) async {
        guard requireLogin() else { return }
        let trimmed = commentDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isPostingComment else { return }
        isPostingComment = true
        defer { isPostingComment = false }
        let rootId = replyTarget?.rpid
        do {
            let created = try await CommentService().post(type: 1,
                                                          oid: "\(aid)",
                                                          message: trimmed,
                                                          root: rootId,
                                                          parent: rootId)
            commentDraft = ""
            replyTarget = nil
            if rootId == nil, let created {
                comments.insert(created, at: 0)
                if let total = commentTotal { commentTotal = total + 1 }
            } else {
                await loadComments(aid: aid, force: true)
            }
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func loadComments(aid: Int, force: Bool = false) async {
        if !force && isLoadingComments { return }
        isLoadingComments = true
        commentError = nil
        do {
            let data = try await CommentService().videoComments(aid: aid, page: 1, sort: commentSort)
            comments = data.replies
            commentPage = 1
            hasMoreComments = !data.replies.isEmpty
            commentTotal = data.page?.acount ?? data.page?.count
        } catch {
            commentError = error.localizedDescription
        }
        isLoadingComments = false
    }

    private func loadMoreComments(aid: Int) async {
        guard !isLoadingComments, hasMoreComments else { return }
        isLoadingComments = true
        do {
            let data = try await CommentService().videoComments(aid: aid, page: commentPage + 1, sort: commentSort)
            let fresh = comments.appendUnique(data.replies)
            commentPage += 1
            hasMoreComments = !fresh.isEmpty
        } catch {
            commentError = error.localizedDescription
        }
        isLoadingComments = false
    }

    /// 分离/吸附：分离后成为普通可移动缩放窗口，再点一次把画面收回页面内。
    private func toggleDetach() {
        guard player.state == .ready, player.player != nil else { return }
        if playbackWindow.isDetached {
            closePlaybackWindow()
        } else if !playbackWindow.isOpen {
            presentPlaybackWindow()
        }
    }

    /// 创建分离窗口并把同一个播放组件搬进去（窗口正好盖住页面里的画面位置）。
    ///
    /// 只有 macOS 会真的走到这里：「分离窗口」在 iOS 没有对应概念
    /// （`PlayerWindowController.present` 是空实现，调用点也全在 `#if os(macOS)` 里），
    /// 所以拿不到播放区位置时的兜底 frame 只按主窗口算，iOS 侧不需要第二份分支。
    private func presentPlaybackWindow() {
        bindSystemPlayer()
        var frame = playerArea.frame
        if frame.width < 40 || frame.height < 40 {
            // 拿不到播放区位置（还没布局完 / 窗口刚建）就退回主窗口整块
            #if os(macOS)
            frame = AppDelegate.mainWindow()?.frame
                ?? CGRect(x: 240, y: 240, width: 640, height: 360)
            #else
            frame = CGRect(x: 240, y: 240, width: 640, height: 360)
            #endif
        }
        let controller = playbackWindow
        controller.onCloseRequested = { [weak controller] in
            controller?.onCloseRequested = nil
            controller?.close()
        }
        controller.present(frame: frame,
                           title: "视频播放",
                           content: AnyView(surface()))
    }

    /// 关闭播放窗口：画面自动回到页面内继续播放。
    private func closePlaybackWindow() {
        playbackWindow.onCloseRequested = nil
        playbackWindow.close()
    }

    /// 被新页面盖住 / 切走标签：像「自动暂停」一样停下来。
    ///
    /// 只暂停、不拆播放器——进度和缓冲都留在原地，回来接着放，也省掉重新拉流。
    /// 暂停的 `AVPlayer` 不解码、不下载，占用可以忽略。
    private func pausePlayback() {
        PlaybackMenuState.shared.unbind()
        closePlaybackWindow()
        danmaku.reset()
        player.pauseForNavigation()
    }

    /// 回到本页：画面停在离开时的位置（**保持暂停**，不自动续播），把弹幕补回来。
    private func restoreAfterReturn() {
        // 页面被销毁重建时 `detail` 是空的，`load()` 会自己把弹幕拉回来；
        // 页面仍然活着时 `load()` 走早退分支，弹幕得在这里补。
        guard detail != nil else { return }
        Task { await loadDanmaku(cid: activePageCid) }
    }

    /// 把页面上的三个开关挂到顶部“播放”菜单：菜单点与页面点完全等价。
    private func bindPlaybackMenu() {
        PlaybackMenuState.shared.bind(
            danmakuEnabled: danmakuEnabled,
            isDetached: playbackWindow.isDetached,
            toggleDanmaku: { danmakuEnabled.toggle() },
            toggleDetach: { toggleDetach() }
        )
    }

    /// 连播队列控制条（仅在当前视频属于连播队列时展示：支持切歌、切模式、退出队列）。
    private var queueBanner: some View {
        let currentIdx = (queue.index(of: bvid) ?? 0) + 1
        let prevBvid = queue.previousBvid(before: bvid)
        let nextBvid = queue.nextBvid(after: bvid)
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Label("连播 · \(queue.queueTitle)", systemImage: "music.note.list")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .lineLimit(1)
                Text("第 \(currentIdx) / \(queue.items.count) 个 · \(queue.loopMode.title)")
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            Button {
                queue.cycleLoopMode()
            } label: {
                Image(systemName: queue.loopMode.symbol)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("切换循环模式")

            Button {
                if let prevBvid { router.openVideo(prevBvid) }
            } label: {
                Image(systemName: "backward.end.fill")
                    .font(.subheadline)
                    .foregroundStyle(prevBvid != nil ? Color.primary : Color.secondary.opacity(0.35))
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.plain)
            .disabled(prevBvid == nil)
            .accessibilityLabel("上一个视频")

            Button {
                if let nextBvid { router.openVideo(nextBvid) }
            } label: {
                Image(systemName: "forward.end.fill")
                    .font(.subheadline)
                    .foregroundStyle(nextBvid != nil ? Color.primary : Color.secondary.opacity(0.35))
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.plain)
            .disabled(nextBvid == nil)
            .accessibilityLabel("下一个视频")

            Button {
                queue.clear()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("退出连播队列")
        }
    }

    /// 视频章节横向快捷跳转条（仅当视频包含章节节点时显示）。
    private var chaptersSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("视频章节（共 \(chapters.count) 节）", systemImage: "list.bullet.rectangle")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 8) {
                    ForEach(chapters) { chapter in
                        Button {
                            player.seek(to: chapter.from)
                        } label: {
                            HStack(spacing: 6) {
                                Text(Formatters.duration(Int(chapter.from)))
                                    .font(.caption2.weight(.semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(Color.accentColor)
                                Text(chapter.title)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Color.primary.opacity(0.06),
                                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    /// 播放组件：同一份视图既放在页内，也放进按需窗口；画面区不带任何悬浮按钮。
    private func surface() -> VideoPlayerSurface {
        let posterPic = detail?.view.pic ?? VideoPreviewRegistry.lookup(bvid)?.pic ?? ""
        return VideoPlayerSurface(
            playerController: player,
            engine: danmaku,
            danmakuSettings: danmakuSettings,
            subtitles: subtitles,
            currentSubtitleId: currentSubtitleId,
            subtitleCues: subtitleCues,
            chapters: chapters,
            danmakuHeatmap: danmakuHeatmap,
            posterURL: Formatters.https(posterPic),
            onSelectSubtitle: { track in
                Task { await selectSubtitle(track) }
            }
        )
    }

    /// 当前弹幕设置（与设置页共用同一批 `@AppStorage` 键，改完立刻推给渲染层）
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

    /// 播放窗口建起时把当前视频注册为系统“正在播放”，媒体键（F7/F8/F9）
    /// 与控制中心进度条才会路由到这个播放器。
    private func bindSystemPlayer() {
        guard let view = detail?.view else { return }
        SystemMediaCenter.shared.bind(
            player: player,
            title: view.title,
            artist: view.owner.name,
            artworkURL: Formatters.https(view.pic)
        )
    }

    private func loadDanmaku(cid: Int) async {
        do {
            let items = try await DanmakuService.fetch(cid: cid)
            guard activePageCid == cid, !Task.isCancelled else { return }
            danmaku.load(items)
            let pageDuration = detail?.view.pages?.first { $0.cid == cid }?.duration
                ?? detail?.view.duration
                ?? 0
            if pageDuration > 1 {
                let dur = Double(pageDuration)
                let wave = await Task.detached(priority: .utility) {
                    DanmakuHeatmap.build(from: items, duration: dur)
                }.value
                if activePageCid == cid {
                    danmakuHeatmap = wave
                }
            }
        } catch {
            // 弹幕拉取失败不影响播放，静默忽略
        }
    }

    private func loadPlayerMeta(bvid: String, cid: Int) async {
        let meta = await VideoMetaService.fetchMeta(bvid: bvid, cid: cid)
        guard activePageCid == cid else { return }
        subtitles = meta.subtitles
        chapters = meta.chapters
    }

    private func selectSubtitle(_ track: VideoSubtitleTrack?) async {
        guard let track else {
            currentSubtitleId = nil
            subtitleCues = []
            return
        }
        currentSubtitleId = track.id
        let cues = await VideoMetaService.fetchCues(from: track.url)
        guard currentSubtitleId == track.id else { return }
        subtitleCues = cues
    }

    private func retryPlayer() async {
        guard let view = detail?.view else { return }
        // 用 activePageCid 而不是 view.cid：用户切过分 P 后两者不同，
        // 用 view.cid 会让「重试」跳回第一个分 P（与 load()/selectPart 不一致）。
        await player.retry(aid: view.aid, bvid: view.bvid, cid: activePageCid)
    }

    private func loadTags(aid: Int, bvid: String) async {
        do {
            tags = try await VideoService().tags(aid: aid, bvid: bvid)
        } catch {
            // 标签拉取失败不影响视频页，静默忽略
        }
    }

    /// 视频 TAG 实色小卡片；点击用标签内容进入搜索页。
    private func tagButton(_ tag: VideoTagData) -> some View {
        Button {
            router.path.append(AppRoute(search: tag.tagName))
        } label: {
            Text(tag.tagName)
                .font(.callout)
                .lineLimit(1)
                .foregroundStyle(.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.cardSolidBackground)
                        .overlay {
                            RoundedRectangle(cornerRadius: 10)
                                .strokeBorder(.primary.opacity(0.12), lineWidth: 1)
                        }
                }
        }
        .buttonStyle(.plain)
    }
}

/// 投币选择卡：点投币按钮后在按钮旁弹出的小面板。
///
/// 两个入口（1 枚 / 2 枚）的可用状态由**已投数**决定：
/// 0 → 两个都能点；1 → 只能再补 1 枚；2 → 两个都置灰，面板顶部直接写「已投满」。
/// 用 popover 而不是 Menu，是因为 Menu 在 macOS 上会把自定义 label 拍平（见调用处说明）。
struct CoinPickerCard: View {
    /// 自己已经投过的枚数（0…2）。
    let given: Int
    let onPick: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text("投币")
                    .font(.headline)
                Spacer(minLength: 8)
                Text(given >= 2 ? "已投满 2 枚" : "已投 \(given) 枚 · 最多 2 枚")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.top, 4)
            .padding(.bottom, 2)

            MenuActionRow(icon: "dollarsign.circle", title: "投 1 枚硬币",
                          isEnabled: given < 2) { onPick(1) }
            MenuActionRow(icon: "dollarsign.circle.fill", title: "投 2 枚硬币",
                          isEnabled: given == 0) { onPick(2) }
        }
        .padding(8)
        .frame(width: 230)
    }
}

/// 悬浮小卡片中的一行操作，带系统菜单同款悬停高亮。
/// 下载卡片复用同一种行样式，所以这里是 internal 而不是 private。
struct MenuActionRow: View {
    let icon: String
    let title: String
    var isEnabled: Bool = true
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .frame(width: 18)
                Text(title)
                Spacer(minLength: 0)
            }
            .font(.callout)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(hovering && isEnabled ? Color.primary.opacity(0.08) : Color.clear)
            )
            .contentShape(Rectangle())
            // 置灰行仍保留 44pt 高度与完整文案，只是不可点：比整行消失更容易理解
            .opacity(isEnabled ? 1 : 0.4)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .accessibilityLabel(title)
        .onHover { hovering = $0 }
    }
}


/// 独立的 60fps 长按三连蓄力按钮：蓄力进度状态完全隔离在本叶视图内，
/// 彻底消除长按期间每 16ms 刷新整棵 `VideoDetailView` 视图树的性能损耗。
private struct LikeChargeButton: View {
    let liked: Bool
    let likeCount: Int
    let onTap: () -> Void
    let onTriple: () -> Void

    @State private var pressActive = false
    @State private var progress: Double = 0
    @State private var chargeTask: Task<Void, Never>?
    @State private var chargedPulse = false

    private static let chargeConfirmDelay: TimeInterval = 0.22

    var body: some View {
        VStack(spacing: 3) {
            Image(systemName: liked ? "hand.thumbsup.fill" : "hand.thumbsup")
            Text(Formatters.count(likeCount))
                .font(.caption2)
        }
        .foregroundStyle(liked ? Color.pink : Color.primary)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
        .onTapGesture {
            onTap()
        }
        .onLongPressGesture(
            minimumDuration: 0.6,
            perform: {
                onTriple()
                pulseCharged()
            },
            onPressingChanged: { pressing in
                if pressing {
                    beginCharge()
                } else {
                    withAnimation(.easeOut(duration: 0.18)) {
                        endCharge()
                    }
                }
            }
        )
        #if os(iOS)
        .sensoryFeedback(.impact(weight: .light), trigger: liked)
        .sensoryFeedback(.success, trigger: chargedPulse)
        #endif
        .onHover { hovering in
            AppPlatform.setPointingHandCursor(hovering)
        }
        .hoverScale(scale: 1.06)
        .help("点赞 · 长按一键三连")
        .accessibilityLabel(liked ? "取消点赞" : "点赞")
        .overlay(alignment: .top) {
            if pressActive {
                chargeHUD
                    .offset(y: -46)
                    .allowsHitTesting(false)
            }
        }
        .onDisappear {
            chargeTask?.cancel()
            chargeTask = nil
        }
    }

    private func beginCharge() {
        chargeTask?.cancel()
        pressActive = false
        progress = 0
        chargedPulse = false
        chargeTask = Task { @MainActor in
            await Task.biliSleep(seconds: Self.chargeConfirmDelay)
            guard !Task.isCancelled else { return }
            pressActive = true
            let chargeDuration = max(0.6 - Self.chargeConfirmDelay, 0.1)
            let start = Date()
            while !Task.isCancelled {
                let p = min(Date().timeIntervalSince(start) / chargeDuration, 1)
                progress = p
                if p >= 1 { break }
                await Task.biliSleep(seconds: 0.016)
            }
        }
    }

    private func endCharge() {
        chargeTask?.cancel()
        chargeTask = nil
        pressActive = false
        progress = 0
        chargedPulse = false
    }

    private func pulseCharged() {
        guard pressActive else { return }
        withAnimation(.spring(response: 0.3, dampingFraction: 0.55)) {
            chargedPulse = true
        }
        Task { @MainActor in
            await Task.biliSleep(seconds: 0.38)
            guard !Task.isCancelled else { return }
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                chargedPulse = false
            }
        }
    }

    private var chargeHUD: some View {
        HStack(spacing: 6) {
            chargeIcon("hand.thumbsup.fill", .pink, order: 0)
            chargeIcon("dollarsign.circle.fill", .orange, order: 1)
            chargeIcon("bookmark.fill", .blue, order: 2)
            Text("长按三连")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .font(.system(size: 13, weight: .semibold))
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Capsule().fill(.regularMaterial))
        .overlay(Capsule().stroke(.primary.opacity(0.12), lineWidth: 1))
        .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
        .scaleEffect(chargedPulse ? 1.15 : 1)
        .animation(.spring(response: 0.3, dampingFraction: 0.6), value: chargedPulse)
        .transition(.scale(scale: 0.7).combined(with: .opacity))
    }

    private func chargeIcon(_ name: String, _ color: Color, order: Int) -> some View {
        let threshold = Double(order + 1) / 3
        let lit = progress >= threshold
        return Image(systemName: name)
            .foregroundStyle(color.opacity(lit ? 1 : 0.35))
            .scaleEffect(lit ? 1 : 0.6)
            .opacity(progress > 0 ? 1 : 0)
            .animation(.spring(response: 0.28, dampingFraction: 0.6), value: lit)
            .animation(.easeOut(duration: 0.15), value: progress > 0)
    }
}


/// 原生弹幕发送面板：支持自定义文本、位置（滚动/顶部/底部）与 6 种经典弹幕色，
/// 发送成功后自动回调注入当前弹幕轨道立即飞出。
private struct DanmakuComposerSheet: View {
    let aid: Int
    let cid: Int
    let progressSeconds: Double
    let onSent: (DanmakuItem) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var mode = 1 // 1=滚动, 5=顶部, 4=底部
    @State private var colorHex: UInt32 = 0xFFFFFF
    @State private var isSending = false
    @State private var errorMessage: String?

    private static let palette: [(name: String, hex: UInt32, color: Color)] = [
        ("纯白", 0xFFFFFF, .white),
        ("哔哩粉", 0xFB7299, Color(red: 0.98, green: 0.45, blue: 0.60)),
        ("天蓝", 0x23ADE5, Color(red: 0.14, green: 0.68, blue: 0.90)),
        ("明黄", 0xFFD700, .yellow),
        ("翠绿", 0x4CD964, .green),
        ("烈红", 0xFF3B30, .red),
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section("弹幕内容") {
                    TextField("发一条友善的弹幕…", text: $text)
                        .onSubmit { Task { await send() } }
                }

                Section("位置") {
                    Picker("弹幕位置", selection: $mode) {
                        Text("滚动").tag(1)
                        Text("顶部").tag(5)
                        Text("底部").tag(4)
                    }
                    .pickerStyle(.segmented)
                }

                Section("颜色") {
                    HStack(spacing: 14) {
                        ForEach(Self.palette, id: \.hex) { swatch in
                            Button {
                                colorHex = swatch.hex
                            } label: {
                                Circle()
                                    .fill(swatch.color)
                                    .frame(width: 28, height: 28)
                                    .overlay {
                                        Circle()
                                            .strokeBorder(colorHex == swatch.hex ? Color.accentColor : Color.primary.opacity(0.22),
                                                          lineWidth: colorHex == swatch.hex ? 2.5 : 1)
                                    }
                                    .frame(minWidth: 36, minHeight: 36)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(swatch.name)
                        }
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("发弹幕 · \(Formatters.duration(Int(max(progressSeconds, 0))))")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .sensoryFeedback(.selection, trigger: colorHex)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("发送") {
                        Task { await send() }
                    }
                    .fontWeight(.semibold)
                    .disabled(isSending || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.medium])
        #else
        .frame(minWidth: 380, minHeight: 280)
        #endif
    }

    private func send() async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isSending else { return }
        isSending = true
        errorMessage = nil
        let seconds = max(progressSeconds.isFinite ? progressSeconds : 0, 0)
        do {
            try await DanmakuService.send(aid: aid,
                                          cid: cid,
                                          progressMs: Int(seconds * 1000),
                                          message: trimmed,
                                          color: colorHex,
                                          mode: mode)
            let local = DanmakuItem(id: Int.random(in: 1_000_000...9_999_999),
                                    time: seconds,
                                    mode: mode,
                                    fontSize: 25,
                                    color: colorHex,
                                    text: trimmed)
            #if os(iOS)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            #endif
            onSent(local)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
        isSending = false
    }
}
