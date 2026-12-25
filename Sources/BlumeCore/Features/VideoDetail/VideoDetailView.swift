#if os(macOS)
import AppKit
#endif
import AVFoundation
import SwiftUI

struct VideoDetailView: View {
    let bvid: String

    @EnvironmentObject var session: SessionStore
    @EnvironmentObject var router: AppRouter
    /// 本页所在的标签页是否可见：隐藏标签不响应全局 path 变化、切走暂暂停、切回恢复。
    /// 用每栈一份的 `TabVisibility`（EnvironmentObject）而不是自定义环境值——
    /// 实测环境值变化不会触发 push 页的 onChange，这个通道则一直可靠。
    @EnvironmentObject var tabVisibility: TabVisibility
    /// 宽度类：用来区分 iPad（regular）与 iPhone / 窄 iPad（compact）。
    /// 只在 iOS 的两栏布局里读；macOS 不参与，行为不变。
    @Environment(\.horizontalSizeClass) var horizontalSizeClass
    /// 高度类：iPhone 横屏为 compact。用来切横屏的播放页布局。
    @Environment(\.verticalSizeClass) var verticalSizeClass
    /// 「减弱动态效果」开启时不做版式交叉淡化，直接换（与 `HoverScaleModifier` 同一约定）。
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    /// iPhone 横屏（垂直方向紧凑）：此时可用高度不足以同时容纳 16:9 画面与信息区。
    ///
    /// **全屏期间刻意不算紧凑**：单栏（`adaptiveContent`）与横屏（`compactContent`）是
    /// 两棵结构完全不同的视图树，转横屏一翻这一档，SwiftUI 就会把播放组件整个拆掉重建
    /// —— 自建全屏的画面正挂在那个控制器上，控制器一死，全屏容器就成了没人 dismiss 的
    /// 孤儿（表现为「退出全屏后一片黑」）。等全屏退出、状态解除，再让它正常换档。
    var isCompactHeight: Bool {
        verticalSizeClass == .compact && !PlayerPresentationState.shared.isFullscreen
    }
    /// 全局唯一的播放器：页面被导航栈销毁重建时，播放位置不跟着丢（见 `PlayerController.shared`）。
    @ObservedObject var player = PlayerController.shared
    @ObservedObject var queue = PlaybackQueueStore.shared
    @ObservedObject var menuState = PlaybackMenuState.shared
    @State var danmaku = DanmakuEngine()
    /// 按需创建的播放窗口：默认不存在，画面就播在页面里
    @StateObject var playbackWindow = PlayerWindowController()
    /// 页面里播放区域的屏幕位置：创建播放窗口时用它把窗口精确覆盖到画面处
    @State var playerArea = PlayerAreaFrameBox()
    /// 当前选中的分P cid（nil = 播放详情默认分P，即第一个分P）
    @State var selectedPageCid: Int?
    /// 当前落在哪一档版式（单栏 / 两栏）。判据本身由尺寸算出，这个状态只用来记档位：
    /// 好留出回差（见 `shouldUseWideLayout`），也是换档动画的事务来源——
    /// 版式只有在 `withAnimation` 里被它改掉，才能真的插值着过去。
    @State var isWideLayout = false
    /// 尺寸是否已经量过第一轮。第一轮只定档、不带画（否则开着宽窗口进播放页会先
    /// 按单栏画一帧再跳成两栏）。
    @State var hasMeasuredLayout = false
    @AppStorage("danmakuEnabled") var danmakuEnabled = true
    @AppStorage("danmakuOpacity") var danmakuOpacity = DanmakuSettings.default.opacity
    @AppStorage("danmakuFontScale") var danmakuFontScale = DanmakuSettings.default.fontScale
    @AppStorage("danmakuFullscreenScale") var danmakuFullscreenScale = DanmakuSettings.default.fullscreenScale
    @AppStorage("danmakuDisplayArea") var danmakuDisplayArea = DanmakuSettings.default.displayArea.rawValue
    @AppStorage("danmakuShowsFloating") var danmakuShowsFloating = DanmakuSettings.default.showsFloating
    @AppStorage("danmakuShowsTop") var danmakuShowsTop = DanmakuSettings.default.showsTop
    @AppStorage("danmakuShowsBottom") var danmakuShowsBottom = DanmakuSettings.default.showsBottom
    @AppStorage("danmakuAllowsOverlap") var danmakuAllowsOverlap = DanmakuSettings.default.allowsOverlap
    @AppStorage("autoPlayNextPart") var autoPlayNextPart = true
    @State var liked = false
    /// 自己给这个视频投过的硬币数（0…2）。与 `coinCount`（全站总数）分开记：
    /// 投过 1 枚之后仍要允许补第 2 枚，用单一 `coined` 布尔会把按钮直接锁死。
    @State var myCoins = 0
    @State var showCoinPicker = false
    /// 投币请求在途：挡住连点造成的重复投币（服务端会回 34005，但不该发第二次）。
    @State var coinBusy = false
    @State var likeBusy = false
    @State var favBusy = false
    @State var watchLaterBusy = false
    @State var followBusy = false
    @State var faved = false
    @State var watchLaterAdded = false
    @State var favoriteFolders: [FavFolder] = []
    @State var showFavoritePicker = false
    @State var isFollowing = false
    @State var relationLoaded = false
    @State var likeCount = 0
    @State var coinCount = 0
    @State var favCount = 0
    @State var actionError: String?
    @State var showLogin = false
    @State var detail: VideoDetailData?
    /// 详情请求在途标志：三个触发源（`.task` / 回到本页 / 标签切回）撞车时靠它只发一次。
    @State var isDetailLoadInFlight = false
    @State var errorMessage: String?
    @State var comments: [CommentItem] = []
    @State var commentPage = 0
    @State var isLoadingComments = false
    @State var hasMoreComments = true
    @State var commentError: String?
    @State var commentTotal: Int?
    @State var commentSort: CommentService.Sort = .hot
    @State var commentDraft = ""
    @State var replyTarget: CommentItem?
    @State var isPostingComment = false
    @State var tags: [VideoTagData] = []
    @State var subtitles: [VideoSubtitleTrack] = []
    @State var currentSubtitleId: String?
    @State var subtitleCues: [VideoSubtitleCue] = []
    @State var chapters: [VideoChapter] = []
    @State var danmakuHeatmap: [CGFloat] = []
    @State var isDescExpanded = false
    @State var showUnfollowConfirm = false
    @State var showDanmakuComposer = false

    enum SidePanelTab: Int, CaseIterable, Identifiable {
        case comments = 0
        case related = 1
        var id: Int { rawValue }
    }
    @State var sidePanelTab: SidePanelTab = .comments
    /// iPad / 宽屏两栏模式下，点击 UP 主头像在右侧评论区原位展开的 UP 主页 mid（nil = 显示默认评论/相关推荐）
    @State var inspectorUpMid: Int?
    /// 侧栏展开 UP 主页时的标题缓存（主页接口返回前即可即时展示昵称）
    @State var inspectorUpName: String?

    /// 用户自定义右栏宽度比例（0 = 使用默认黄金比例，跨视频持久化记住）
    @AppStorage("videoDetailRightColumnRatio") var savedRightColumnRatio: Double = 0
    /// 拖动分栏边界期间的实时右栏宽度（非 nil 时绕过动画直接 1:1 跟手）
    @State var liveRightColumnWidth: CGFloat?
    /// 本次拖动手势起点时的右栏宽度
    @State var dragStartRightWidth: CGFloat?
    /// 是否正在拖动中间分栏抓手
    @State var isDraggingSplitDivider = false
    /// 拖动触碰最小/最大边界时的触感触发计数
    @State var splitBoundHitCount = 0
    @State var wasAtSplitBound = false
    #if os(macOS)
    @State var isHoveringSplitDivider = false
    @State var didPushSplitCursor = false
    #endif

    enum PortraitTab: Int, CaseIterable, Identifiable {
        case info = 0
        case comments = 1
        case related = 2
        var id: Int { rawValue }
    }
    @State var portraitTab: PortraitTab = .info

    /// 本页首次出现时导航栈的深度（记录后，栈变深=被新页面覆盖，变回=回到本页）
    @State var navBaseCount = 0
    /// 本 `VideoDetailView` 实例的唯一标识，用于单例播放器的所有权校验。
    @State var viewInstanceID = UUID()
    /// `tabVisibility.$isVisible` 的基线：订阅瞬间会回放当前值，第一次只立基线。
    @State var visibilityBaseline: Bool?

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
            player.attachView(owner: viewInstanceID)
            // 从子视频页（例如侧栏 UP 主页点开的新视频）返回时，确保原视频在单例播放器被占走或停止后能立即恢复
            if let data = detail,
               tabVisibility.isVisible,
               router.path.count == navBaseCount,
               (player.player == nil || player.state == .idle || !player.isLoaded(bvid: data.view.bvid, cid: activePageCid)) {
                Task { await load() }
            }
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
            let owner = viewInstanceID
            let departingBvid = detail?.view.bvid ?? bvid
            // 仅当单例播放器仍属于本页实例与本视频时才暂停/计划停止，避免子视频退场时误杀已切回的原视频
            player.pauseForNavigation(owner: owner, bvid: departingBvid)
            let base = navBaseCount
            player.scheduleStopAfterDeparture(owner: owner, bvid: departingBvid) { [tabVisibility, router] in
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

    func load() async {
        if let data = detail {
            player.attachView(owner: viewInstanceID)
            if player.player == nil || player.state == .idle || !player.isLoaded(bvid: data.view.bvid, cid: activePageCid) {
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
    func loadUserInteractionState(aid: Int, bvid: String, ownerMid: Int) async {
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
    static let twoColumnMinWidth: CGFloat = 820
    /// 已经两栏时往回退的宽度：比进档阈值低 40pt，形成回差（见 `shouldUseWideLayout`）。
    static let twoColumnExitWidth: CGFloat = 780
    /// macOS 进两栏的留白阈值：单栏画面两侧留白合计超过它（单侧 110pt，视觉上已是
    /// 明显的空带）就切两栏——画面右移到左栏铺满，评论吃掉右侧空白，正好消除留白。
    static let twoColumnEnterWhitespace: CGFloat = 220
    /// macOS 退出两栏的留白阈值：低 60pt 形成回差。窗口拖到临界点、鼠标带一两个点的
    /// 抖动时，判据在这里被「锁住」，不会来回切。
    static let twoColumnExitWhitespace: CGFloat = 160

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
    func content(_ view: VideoDetailData.VideoView?) -> some View {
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
    var layoutAnimation: Animation {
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
    func shouldUseWideLayout(size: CGSize, currentlyWide: Bool) -> Bool {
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
    func stackedWhitespace(size: CGSize) -> CGFloat {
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
    func compactContent(_ view: VideoDetailData.VideoView?) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                playerSection()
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
    var previewInfoBanner: some View {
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
    func playerBlock(maxHeight: CGFloat? = nil) -> some View {
        #if os(iOS)
        // iPad 两栏采用 20pt 连续圆角 + 悬浮投影，与右侧浮动评论面板形成同心圆角层次；
        // iPhone 竖屏保持全宽贴边（最大化小屏可视面积）。
        let cornerRadius: CGFloat = isWideLayout ? 20 : 0
        return playerSection(maxHeight: maxHeight)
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
        return playerSection(maxHeight: maxHeight)
            .frame(maxWidth: .infinity)
            .padding(.leading, 20)
            .padding(.trailing, isWideLayout ? 4 : 20)
            .padding(.top, 16)
            .fixedSize(horizontal: false, vertical: true)
        #endif
    }

    /// 评论栏默认黄金比例宽度：iPadOS 26 侧边检视器（38%，350–440pt），让左侧视频画面占 ~62% 主导视野。
    static func commentColumnWidth(for width: CGFloat) -> CGFloat {
        #if os(iOS)
        return min(max(width * 0.38, 350), 440)
        #else
        return min(max(width * 0.40, 340), 500)
        #endif
    }

    /// 右栏允许拖动的合法宽度区间：既保证右栏分段/评论/相关推荐完整可读，又保证左栏视频与工具栏不被挤爆。
    func commentColumnBounds(for totalWidth: CGFloat) -> ClosedRange<CGFloat> {
        let minRight: CGFloat = 280
        #if os(macOS)
        let handleWidth: CGFloat = 12
        let minLeft: CGFloat = 460
        #else
        let handleWidth: CGFloat = 18
        let minLeft: CGFloat = 420
        #endif
        let maxByLeft = max(minRight, totalWidth - minLeft - handleWidth)
        let maxByRatio = max(minRight, totalWidth * 0.56)
        return minRight...min(maxByLeft, maxByRatio)
    }

    /// 计算当前应呈现的右栏实际宽度：拖动中优先用实时值，其次用用户保存的比例，否则回退默认比例。
    func resolvedCommentColumnWidth(for totalWidth: CGFloat) -> CGFloat {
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
    func splitResizeHandle(totalWidth: CGFloat, currentRightWidth: CGFloat) -> some View {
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
    var effectiveAspectRatio: CGFloat {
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
    var isVerticalVideo: Bool {
        effectiveAspectRatio < 0.92
    }

    /// 非紧凑高度下的版式：
    /// - 宽屏 + 竖屏视频：启用专属「左满高竖屏无黑边播放器 + 右简介/评论/相关推荐」双栏影院排版；
    /// - 宽屏 + 横屏/方屏视频：左「自适应无黑边画面 + 信息」、右「可拖动宽度的评论/相关推荐」；
    /// - 窄屏：单栏纵向排布。
    @ViewBuilder
    func adaptiveContent(_ view: VideoDetailData.VideoView?,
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
    func verticalCinemaContent(_ view: VideoDetailData.VideoView?,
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

    func verticalRightPanel(_ view: VideoDetailData.VideoView?) -> some View {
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

    /// 常规横屏 / 方屏 / 超宽屏版式：单栏与两栏是**同一棵视图树**，显式分配 `leftWidth + handleWidth + commentWidth == size.width`，
    /// 彻底杜绝左栏子元素撑宽后把右侧评论区挤出屏幕边缘。
    func standardAdaptiveContent(_ view: VideoDetailData.VideoView?,
                                         size: CGSize,
                                         wide: Bool) -> some View {
        #if os(macOS)
        let handleWidth: CGFloat = wide ? 12 : 0
        #else
        let handleWidth: CGFloat = wide ? 18 : 0
        #endif
        let commentWidth = wide ? resolvedCommentColumnWidth(for: size.width) : 0
        let leftWidth = wide ? max(size.width - commentWidth - handleWidth, 0) : max(size.width, 0)
        let infoPadding: CGFloat = wide ? 20 : (horizontalSizeClass == .compact ? 16 : 24)
        return HStack(alignment: .top, spacing: 0) {
            // 左栏：画面固定在顶部，下面的视频信息紧贴视频底边同步随窗口/分栏缩放移动
            VStack(spacing: 0) {
                playerBlock(maxHeight: size.height > 1 ? size.height * 0.72 : nil)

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
                    .frame(height: 12)

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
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
                    .frame(maxWidth: .infinity, alignment: .leading)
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
            .frame(width: leftWidth)
            .clipped()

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
        #if os(macOS)
        // 拖动分栏时 1:1 跟手零延迟；松手、双击复位或窗口缩放时平滑过渡，告别瞬移
        .animation(isDraggingSplitDivider ? nil : .snappy(duration: 0.24), value: commentWidth)
        #endif
        #if os(iOS)
        .background(wide ? Color(uiColor: .systemGroupedBackground) : Color(uiColor: .systemBackground))
        #endif
    }
}
