import SwiftUI

struct DynamicFeedView: View {
    /// 所在标签是否可见（见 `\.isTabVisible`）：隐藏页不声明工具栏条目，
    /// 否则 keep-alive 下会合并进当前窗口（多出刷新 / 编辑按钮）。
    @Environment(\.isTabVisible) private var isTabVisible
    @EnvironmentObject private var session: SessionStore
    @AppStorage("videoDisplayMode") private var displayMode = VideoDisplayMode.card
    @AppStorage(DynamicFeedGridMetrics.customColumnsKey) private var customColumns = 0
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase

    private enum FeedFilter: Int, CaseIterable, Identifiable {
        case all = 0
        case video = 1
        case post = 2

        var id: Int { rawValue }
        var title: String {
            switch self {
            case .all: return "全部"
            case .video: return "视频"
            case .post: return "图文"
            }
        }
    }

    @State private var filter: FeedFilter = .all
    @State private var portalUps: [DynamicPortalUp] = []
    @State private var selectedUpMid: Int?
    @State private var containerWidth: CGFloat = 0
    @State private var pendingWidth: CGFloat?
    @State private var frozenColumnCount: Int?
    @State private var items: [DynamicItem] = []
    @State private var offset: String?
    @State private var hasMore = true
    @State private var isLoading = false
    @State private var isLoadingMore = false
    /// 上一次翻页是否失败（失败时底部显示可点重试行）
    @State private var loadMoreFailed = false
    /// 请求代次：每次重新加载自增，用来丢弃过期请求的结果
    @State private var loadToken = 0
    @State private var errorMessage: String?
    @State private var refreshNotice: RefreshNotice?
    @State private var hasLoaded = false
    @State private var showComposer = false
    @State private var pendingDeleteItem: DynamicItem?
    /// 上一次 `prepare()` 时的登录状态：用来区分「登录态变了要重拉」和
    /// 「标签切回来 task 又跑了一遍」，后者绝不能重新请求。
    @State private var preparedLoginState: Bool?
    @State private var scrollResetToken = 0

    private var filteredItems: [DynamicItem] {
        switch filter {
        case .all:
            return items
        case .video:
            return items.filter { $0.modules.moduleDynamic?.major?.type == "MAJOR_TYPE_ARCHIVE" }
        case .post:
            return items.filter { item in
                let major = item.modules.moduleDynamic?.major
                return major?.type != "MAJOR_TYPE_ARCHIVE" && major?.resolvedLive == nil
            }
        }
    }

    private var horizontalPaddingTotal: CGFloat {
        #if os(iOS)
        return customColumns == 1 ? 28 : 32
        #else
        return 36
        #endif
    }

    /// 自适应多列瀑布流列数：支持双指捏合/触控板缩放自定义列数，切后台过渡期间锁定列数避免重建回顶。
    private var computedColumnCount: Int {
        let isCompact = horizontalSizeClass == .compact
        let contentWidth = max(0, containerWidth - horizontalPaddingTotal)
        let maxCols = DynamicFeedGridMetrics.maxColumns(for: contentWidth, isCompactSizeClass: isCompact)
        if customColumns > 0 {
            return min(max(customColumns, DynamicFeedGridMetrics.minColumns), maxCols)
        }
        return DynamicFeedGridMetrics.defaultColumns(for: contentWidth, isCompactSizeClass: isCompact)
    }

    private var columnCount: Int {
        frozenColumnCount ?? computedColumnCount
    }

    /// 当单列估算宽度低于 220pt（如 iPhone 竖屏双列模式）时启用紧凑卡片排版。
    private var usesCompactCards: Bool {
        guard columnCount > 1 else { return false }
        let contentWidth = max(0, containerWidth - horizontalPaddingTotal)
        if contentWidth <= 0 {
            return horizontalSizeClass == .compact
        }
        let approxWidth = (contentWidth - 12 * CGFloat(columnCount - 1)) / CGFloat(columnCount)
        return approxWidth < 220
    }

    var body: some View {
        feedContent
        #if os(macOS)
        .navigationTitle("动态")
        #else
        .navigationBarTitleDisplayMode(.inline)
        #endif
        #if os(iOS)
        .modifier(BiliTopBarContent {
            ToolbarItem(placement: horizontalSizeClass == .regular ? .biliLeading : .principal) {
                filterPicker
            }
            ToolbarItem(placement: .biliTrailing) {
                if session.loggedIn {
                    Button {
                        showComposer = true
                    } label: {
                        Image(systemName: "square.and.pencil")
                    }
                    .accessibilityLabel("发布动态")
                }
            }
        })
        #else
        .toolbar {
            if isTabVisible {
                ToolbarItem(placement: .principal) {
                    filterPicker
                        .frame(maxWidth: 240)
                }
                if session.loggedIn {
                    ToolbarItem {
                        Button {
                            showComposer = true
                        } label: {
                            Image(systemName: "square.and.pencil")
                        }
                        .help("发布动态")
                    }
                }
                ToolbarItem {
                    Button {
                        Task { await refresh() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("刷新")
                }
            }
        }
        #endif
        .overlay {
            if !isLoading, let errorMessage, items.isEmpty {
                LoadErrorView(message: errorMessage) {
                    await load(force: true)
                }
            }
        }
        .refreshNoticeOverlay($refreshNotice)
        .sheet(isPresented: $showComposer) {
            DynamicComposerSheet {
                refreshNotice = .info("动态已发布")
                Task { await refresh() }
            }
        }
        .confirmationDialog(
            "确定删除这条动态？",
            isPresented: Binding(
                get: { pendingDeleteItem != nil },
                set: { if !$0 { pendingDeleteItem = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("删除动态", role: .destructive) {
                if let target = pendingDeleteItem {
                    Task { await deleteDynamic(target) }
                }
            }
            Button("取消", role: .cancel) {}
        }
        // 登录状态变化要重新拉一次动态流（未登录与登录看到的关注动态不同）：
        // 扫码登录走的是 sheet，不会让本页 disappear，裸 `.task` 不会重跑。
        // 反方向同样要守住：已登录时旧守卫（`!hasLoaded || session.loggedIn`）恒真，
        // 标签切回来 task 一重跑就把动态流重刷了一遍 —— 用登录状态比对挡掉，
        // 没手动刷新就一直保留现有内容。
        .task(id: session.loggedIn) {
            if hasLoaded, preparedLoginState == session.loggedIn { return }
            await prepare()
            preparedLoginState = session.loggedIn
        }
    }

    private var filterPicker: some View {
        Picker("动态筛选", selection: $filter) {
            ForEach(FeedFilter.allCases) { tab in
                Text(tab.title).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        #if os(iOS)
        .biliSensoryFeedback(.selection, trigger: filter)
        #endif
    }

    /// 动态内容列表（顶部关注 UP 主横向过滤条 + 自适应多列平衡瀑布流 + 下拉刷新与自动翻页）
    private var feedContent: some View {
        BiliRefreshableScrollView {
            await refresh()
        } content: {
            VStack(spacing: 12) {
                if session.loggedIn && !portalUps.isEmpty {
                    portalUpStrip
                }

                if isLoading && items.isEmpty {
                    DynamicFeedSkeleton(mode: displayMode)
                } else if filteredItems.isEmpty && !items.isEmpty {
                    BiliContentUnavailable(
                        title: filter == .video ? "当前页暂无视频动态" : "当前页暂无图文动态",
                        systemImage: filter == .video ? "film" : "text.below.photo",
                        message: "下滑加载更多或切换回「全部」查看",
                        actionTitle: nil,
                        action: nil
                    )
                    .padding(.vertical, 48)
                } else if columnCount > 1 {
                    let cols = columnCount
                    Group {
                        if #available(iOS 16.0, macOS 13.0, *) {
                            DynamicMasonryLayout(
                                columnCount: cols,
                                spacing: 12,
                                firstItemID: filteredItems.first?.idStr ?? ""
                            ) {
                                ForEach(filteredItems) { item in
                                    DynamicCardView(
                                        item: item,
                                        onRequestDelete: canDelete(item) ? { pendingDeleteItem = item } : nil,
                                        onReposted: { refreshNotice = .info("已转发") }
                                    )
                                    .equatable()
                                }
                            }
                        } else {
                            // iOS 15 降级为原生 LazyVGrid 多列网格
                            LazyVGrid(
                                columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: cols),
                                alignment: .leading,
                                spacing: 12
                            ) {
                                ForEach(filteredItems) { item in
                                    DynamicCardView(
                                        item: item,
                                        onRequestDelete: canDelete(item) ? { pendingDeleteItem = item } : nil,
                                        onReposted: { refreshNotice = .info("已转发") }
                                    )
                                    .equatable()
                                }
                            }
                        }
                    }
                    .id("\(filter.rawValue)-\(selectedUpMid ?? 0)")
                    .frame(maxWidth: .infinity)
                    .environment(\.dynamicCardCompact, usesCompactCards)
                } else {
                    LazyVStack(spacing: 12) {
                        ForEach(filteredItems) { item in
                            DynamicCardView(
                                item: item,
                                onRequestDelete: canDelete(item) ? { pendingDeleteItem = item } : nil,
                                onReposted: { refreshNotice = .info("已转发") }
                            )
                            .equatable()
                        }
                    }
                    .frame(maxWidth: 640)
                    .frame(maxWidth: .infinity)
                }

                if !items.isEmpty {
                    LoadMoreFooter(isBusy: isLoadingMore, hasMore: hasMore, failed: loadMoreFailed) {
                        await loadMore()
                    }
                }
            }
            .frame(maxWidth: 1560)
            .frame(maxWidth: .infinity)
            #if os(iOS)
            .padding(.horizontal, columnCount > 1 ? 16 : 14)
            .padding(.vertical, 10)
            #else
            .padding(18)
            #endif
            .nativeScrollAnchor(key: "dynamic.\(filter.rawValue).\(selectedUpMid ?? 0)",
                                isContentReady: !items.isEmpty,
                                resetToken: scrollResetToken)
        }
        #if os(iOS)
        .background(Color(uiColor: .systemGroupedBackground))
        #endif
        .biliOnGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
            guard newWidth >= 100 else { return }
            #if os(iOS)
            // 首次有效宽度立即应用；非活跃期（旋转/分屏过渡）暂存并在回前台时补应用，避免永久丢失
            if containerWidth < 100 || scenePhase == .active {
                if abs(newWidth - containerWidth) > 2 {
                    containerWidth = newWidth
                }
                pendingWidth = nil
            } else {
                pendingWidth = newWidth
            }
            #else
            // macOS 失焦窗口仍可正常缩放，不冻结宽度
            if abs(newWidth - containerWidth) > 2 {
                containerWidth = newWidth
            }
            #endif
        }
        .biliOnChange(of: scenePhase) { _, phase in
            #if os(iOS)
            if phase == .active {
                frozenColumnCount = nil
                if let pending = pendingWidth, abs(pending - containerWidth) > 2 {
                    containerWidth = pending
                }
                pendingWidth = nil
            } else if phase == .background && frozenColumnCount == nil {
                frozenColumnCount = computedColumnCount
            }
            #endif
        }
        .autoLoadMore { await loadMore() }
    }

    /// 动态页顶部横向关注的 UP 主头像过滤栏（点谁看谁的动态，带红点更新提示）。
    private var portalUpStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                Button {
                    selectPortalUp(nil)
                } label: {
                    VStack(spacing: 5) {
                        ZStack {
                            Circle()
                                .fill(selectedUpMid == nil ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.06))
                                .frame(width: 44, height: 44)
                            Image(systemName: "square.grid.2x2")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(selectedUpMid == nil ? Color.accentColor : Color.secondary)
                        }
                        .overlay {
                            if selectedUpMid == nil {
                                Circle().strokeBorder(Color.accentColor, lineWidth: 2)
                            }
                        }
                        Text("全部")
                            .font(.caption2.weight(selectedUpMid == nil ? .semibold : .regular))
                            .foregroundStyle(selectedUpMid == nil ? Color.accentColor : Color.secondary)
                            .lineLimit(1)
                    }
                    .frame(width: 54)
                }
                .buttonStyle(.plain)

                ForEach(portalUps) { up in
                    let isSelected = selectedUpMid == up.mid
                    Button {
                        selectPortalUp(isSelected ? nil : up.mid)
                    } label: {
                        VStack(spacing: 5) {
                            RemoteImage(url: Formatters.https(up.face), variant: .avatar)
                                .frame(width: 44, height: 44)
                                .clipShape(Circle())
                                .overlay {
                                    if isSelected {
                                        Circle().strokeBorder(Color.accentColor, lineWidth: 2)
                                    }
                                }
                                .overlay(alignment: .topTrailing) {
                                    if up.hasUpdate == true && !isSelected {
                                        Circle()
                                            .fill(Color.pink)
                                            .frame(width: 9, height: 9)
                                            .overlay(Circle().stroke(.background, lineWidth: 1.5))
                                    }
                                }
                            Text(up.uname)
                                .font(.caption2.weight(isSelected ? .semibold : .regular))
                                .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                                .lineLimit(1)
                        }
                        .frame(width: 54)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        #if os(iOS)
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .biliSensoryFeedback(.selection, trigger: selectedUpMid)
        #else
        .contentCard(cornerRadius: 14)
        #endif
    }

    private func selectPortalUp(_ mid: Int?) {
        guard selectedUpMid != mid else { return }
        selectedUpMid = mid
        scrollResetToken &+= 1
        Task { await load(force: true) }
    }

    private func prepare() async {
        // 登录后补一次用户资料：动态卡片本身不依赖它，但「我的」页与顶栏头像要用。
        if session.loggedIn, session.user == nil {
            await session.refreshUser()
        }
        if session.loggedIn {
            async let upsTask = DynamicService().portalUpList()
            async let feedTask: Void = load(force: true)
            let ups = await upsTask
            if !Task.isCancelled && session.loggedIn {
                portalUps = ups
            }
            await feedTask
        } else {
            portalUps = []
            selectedUpMid = nil
            // 未登录不发必然返回 -101 的 /feed/all 请求
            items = []
            offset = nil
            hasMore = false
            isLoading = false
            errorMessage = nil
        }
    }

    /// 下拉/按钮刷新：打断过期在途请求，同步刷新关注 UP 红点条与动态流；
    /// 已有内容时保留列表不闪骨架，失败时弹出顶部轻提示而非静默吞错。
    private func refresh() async {
        hasLoaded = true
        loadToken &+= 1
        let token = loadToken
        let hostMid = selectedUpMid
        let loggedIn = session.loggedIn
        let hadItems = !items.isEmpty
        errorMessage = nil
        isLoading = !hadItems
        isLoadingMore = false
        loadMoreFailed = false

        let upsTask: Task<[DynamicPortalUp]?, Never>? = loggedIn
            ? Task { await DynamicService().portalUpList() }
            : nil

        do {
            let data = try await DynamicService().feed(hostMid: hostMid)
            if let ups = await upsTask?.value, token == loadToken, !ups.isEmpty {
                portalUps = ups
            }
            guard token == loadToken else { return }
            if !data.items.isEmpty || !hadItems {
                items = data.items
                BiliImages.prefetchDynamic(data.items)
                offset = data.offset
                hasMore = data.hasMore ?? false
                scrollResetToken &+= 1
                if !data.items.isEmpty {
                    RefreshHaptics.succeeded()
                }
            } else {
                refreshNotice = .info("暂时没有新动态")
            }
        } catch {
            upsTask?.cancel()
            guard token == loadToken else { return }
            errorMessage = error.localizedDescription
            if hadItems {
                refreshNotice = .failed(error)
            }
        }
        if token == loadToken {
            isLoading = false
        }
    }

    private func load(force: Bool = false) async {
        guard force || !isLoading else { return }
        // 「已尝试过」即置位（失败也算）：与其余信息流页同一套语义
        hasLoaded = true
        isLoading = true
        isLoadingMore = false
        loadMoreFailed = false
        errorMessage = nil
        loadToken &+= 1
        let token = loadToken
        let hostMid = selectedUpMid
        do {
            let data = try await DynamicService().feed(hostMid: hostMid)
            // 请求期间又发起了一轮加载：这份结果已经过期，直接丢弃
            guard token == loadToken else { return }
            items = data.items
            BiliImages.prefetchDynamic(data.items)
            offset = data.offset
            hasMore = data.hasMore ?? false
        } catch {
            guard token == loadToken else { return }
            errorMessage = error.localizedDescription
        }
        if token == loadToken {
            isLoading = false
        }
    }

    private func loadMore() async {
        guard !isLoadingMore, let offset, hasMore, !items.isEmpty else { return }
        isLoadingMore = true
        loadMoreFailed = false
        let token = loadToken
        let hostMid = selectedUpMid
        do {
            let data = try await DynamicService().feed(offset: offset, hostMid: hostMid)
            guard token == loadToken else { return }
            let fresh = items.appendUnique(data.items)
            BiliImages.prefetchDynamic(fresh)
            self.offset = data.offset
            hasMore = (data.hasMore ?? false) && !fresh.isEmpty
        } catch {
            if token == loadToken { loadMoreFailed = true }
        }
        if token == loadToken {
            isLoadingMore = false
        }
    }

    private func canDelete(_ item: DynamicItem) -> Bool {
        guard session.loggedIn, let myMid = session.user?.mid, myMid > 0 else { return false }
        return item.modules.moduleAuthor?.mid == myMid
    }

    private func deleteDynamic(_ item: DynamicItem) async {
        do {
            try await DynamicService().delete(dynamicID: item.idStr)
            withAnimation(.snappy(duration: 0.22)) {
                items.removeAll { $0.idStr == item.idStr }
            }
            RefreshHaptics.succeeded()
            refreshNotice = .info("已删除动态")
        } catch {
            refreshNotice = .failed(error)
        }
    }
}

private struct DynamicCardCompactKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var dynamicCardCompact: Bool {
        get { self[DynamicCardCompactKey.self] }
        set { self[DynamicCardCompactKey.self] = newValue }
    }
}

/// 动态卡片：
/// - 视频投稿动态：采用满幅 16:9 大封面 + 覆盖式播放/弹幕/时长指标 + 紧致标题简介 + 单行作者互动栏，
///   彻底消除小封面套娃造成的四周大面积留白；
/// - 图文 / 文字 / 转发动态：单行紧凑作者栏 + 图文标题 + 清晰正文 + 紧凑配图/引用块 + 轻量互动栏。
struct DynamicCardView: View, Equatable {
    let item: DynamicItem
    var onRequestDelete: (() -> Void)?
    var onReposted: (() -> Void)?
    @Environment(\.dynamicCardCompact) private var compact

    static func == (lhs: DynamicCardView, rhs: DynamicCardView) -> Bool {
        let lm = lhs.item.modules
        let rm = rhs.item.modules
        return lhs.item.idStr == rhs.item.idStr
            && lm.moduleAuthor?.mid == rm.moduleAuthor?.mid
            && lm.moduleAuthor?.name == rm.moduleAuthor?.name
            && lm.moduleAuthor?.face == rm.moduleAuthor?.face
            && lm.moduleAuthor?.pubTime == rm.moduleAuthor?.pubTime
            && lm.moduleDynamic?.desc?.text == rm.moduleDynamic?.desc?.text
            && lm.moduleDynamic?.major?.type == rm.moduleDynamic?.major?.type
            && lm.moduleDynamic?.major?.archive?.title == rm.moduleDynamic?.major?.archive?.title
            && lm.moduleDynamic?.major?.archive?.stat?.play == rm.moduleDynamic?.major?.archive?.stat?.play
            && lm.moduleDynamic?.major?.archive?.stat?.danmaku == rm.moduleDynamic?.major?.archive?.stat?.danmaku
            && lm.moduleDynamic?.major?.resolvedLive?.isLiving == rm.moduleDynamic?.major?.resolvedLive?.isLiving
            && lm.moduleDynamic?.major?.resolvedLive?.badgeText == rm.moduleDynamic?.major?.resolvedLive?.badgeText
            && lm.moduleDynamic?.major?.resolvedLive?.watchedText == rm.moduleDynamic?.major?.resolvedLive?.watchedText
            && lhs.item.orig?.idStr == rhs.item.orig?.idStr
            && lm.moduleStat?.like?.status == rm.moduleStat?.like?.status
            && lm.moduleStat?.like?.count == rm.moduleStat?.like?.count
            && lm.moduleStat?.comment?.count == rm.moduleStat?.comment?.count
            && lm.moduleStat?.forward?.count == rm.moduleStat?.forward?.count
            && (lhs.onRequestDelete != nil) == (rhs.onRequestDelete != nil)
    }

    var body: some View {
        Group {
            if let archive = videoArchive {
                videoPostCard(archive)
            } else if let live = resolvedLive {
                livePostCard(live)
            } else {
                generalPostCard
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        #if os(iOS)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        #else
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .contentCard(cornerRadius: 14)
        #endif
    }

    private var videoArchive: DynamicItem.ModuleDynamic.Major.Archive? {
        guard item.modules.moduleDynamic?.major?.type == "MAJOR_TYPE_ARCHIVE" else { return nil }
        return item.modules.moduleDynamic?.major?.archive
    }

    private var resolvedLive: DynamicItem.ModuleDynamic.Major.ResolvedLive? {
        item.modules.moduleDynamic?.major?.resolvedLive
    }

    // MARK: - 形态一：满幅 16:9 视频投稿卡片（高密度、零简介冗余）

    private func videoPostCard(_ archive: DynamicItem.ModuleDynamic.Major.Archive) -> some View {
        let bvid = archive.bvid ?? ""
        let aid = archive.aid.flatMap(Int.init)
        if !bvid.isEmpty, let cover = archive.cover, !cover.isEmpty {
            VideoPreviewRegistry.register(bvid: bvid,
                                          pic: cover,
                                          title: archive.title ?? "",
                                          ownerName: item.modules.moduleAuthor?.name ?? "")
        }

        return VStack(alignment: .leading, spacing: 0) {
            if !bvid.isEmpty {
                BiliLink(value: bvid) {
                    videoCoverAndMeta(archive)
                }
                .buttonStyle(.plain)
                .videoHeroSource(bvid)
                .videoContextMenu(bvid: bvid,
                                  aid: aid,
                                  title: archive.title,
                                  upMid: item.modules.moduleAuthor?.mid,
                                  upName: item.modules.moduleAuthor?.name)
            } else {
                videoCoverAndMeta(archive)
            }

            // 底部单行紧凑「作者 + 时间 + 互动」收尾栏，省出整行垂直空间
            HStack(spacing: compact ? 5 : 8) {
                compactAuthorLink(avatarSize: compact ? 18 : 22)
                Spacer(minLength: 4)
                DynamicLikeButton(dynamicID: item.idStr,
                                  initialLiked: stat?.like?.status ?? false,
                                  initialCount: stat?.like?.count ?? 0)
                if !compact, let commentCount = stat?.comment?.count, commentCount > 0 {
                    Label(Formatters.count(commentCount), systemImage: "bubble.right")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, compact ? 9 : 12)
            .padding(.top, 2)
            .padding(.bottom, compact ? 8 : 10)
        }
    }

    private func videoCoverAndMeta(_ archive: DynamicItem.ModuleDynamic.Major.Archive) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // 满幅 16:9 封面：底部柔和暗角叠加播放量、弹幕数与时长
            ZStack(alignment: .bottom) {
                Color.clear
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .overlay {
                        RemoteImage(url: Formatters.https(archive.cover ?? ""), variant: .card)
                    }
                    .clipped()

                LinearGradient(colors: [.clear, .black.opacity(0.68)],
                               startPoint: .top,
                               endPoint: .bottom)
                    .frame(height: 40)
                    .allowsHitTesting(false)

                HStack(spacing: 10) {
                    if let play = archive.stat?.play, !play.isEmpty {
                        HStack(spacing: 3) {
                            Image(systemName: "play.fill")
                                .font(.system(size: 9))
                            Text(play)
                        }
                    }
                    if let danmaku = archive.stat?.danmaku, !danmaku.isEmpty {
                        HStack(spacing: 3) {
                            Image(systemName: "text.bubble")
                                .font(.system(size: 9))
                            Text(danmaku)
                        }
                    }
                    Spacer(minLength: 4)
                    if let duration = archive.durationText, !duration.isEmpty {
                        Text(duration)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                }
                .font(.caption2.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.white)
                .padding(.horizontal, 9)
                .padding(.bottom, 7)
                .allowsHitTesting(false)
            }
            .overlay(alignment: .topLeading) {
                if let badge = archive.badge?.text, !badge.isEmpty, badge != "投稿视频" {
                    Text(badge)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.92),
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .padding(8)
                }
            }

            Text(archive.title ?? "无标题视频")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .padding(.horizontal, 12)
                .padding(.top, 9)
                .padding(.bottom, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
    }

    // MARK: - 形态二：满幅 16:9 直播动态卡片（适配 LIVE_RCMD / LIVE，点击直进直播间）

    private func livePostCard(_ live: DynamicItem.ModuleDynamic.Major.ResolvedLive) -> some View {
        let route = LiveRoute(
            roomId: live.roomId,
            uname: item.modules.moduleAuthor?.name,
            face: item.modules.moduleAuthor?.face,
            title: live.title,
            cover: live.cover
        )
        return VStack(alignment: .leading, spacing: 0) {
            BiliLink(value: route) {
                VStack(alignment: .leading, spacing: 0) {
                    ZStack(alignment: .bottom) {
                        Color.clear
                            .aspectRatio(16 / 9, contentMode: .fit)
                            .overlay {
                                RemoteImage(url: Formatters.https(live.cover), variant: .card)
                            }
                            .clipped()

                        LinearGradient(colors: [.clear, .black.opacity(0.68)],
                                       startPoint: .top,
                                       endPoint: .bottom)
                            .frame(height: 40)
                            .allowsHitTesting(false)

                        HStack(spacing: 8) {
                            if let area = live.areaName, !area.isEmpty {
                                Text(area)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            if let watched = live.watchedText, !watched.isEmpty {
                                HStack(spacing: 3) {
                                    Image(systemName: "eye.fill")
                                        .font(.system(size: 9))
                                    Text(watched)
                                }
                                .fixedSize()
                            }
                        }
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.bottom, 7)
                        .allowsHitTesting(false)
                    }
                    .overlay(alignment: .topLeading) {
                        HStack(spacing: 4) {
                            if live.isLiving {
                                Circle()
                                    .fill(.white)
                                    .frame(width: 5, height: 5)
                            }
                            Text(live.badgeText)
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(live.isLiving ? Color.red.opacity(0.90) : Color.black.opacity(0.60),
                                    in: Capsule(style: .continuous))
                        .padding(8)
                    }

                    Text(live.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .padding(.horizontal, 12)
                        .padding(.top, 9)
                        .padding(.bottom, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            HStack(spacing: compact ? 5 : 8) {
                compactAuthorLink(avatarSize: compact ? 18 : 22)
                Spacer(minLength: 4)
                DynamicLikeButton(dynamicID: item.idStr,
                                  initialLiked: stat?.like?.status ?? false,
                                  initialCount: stat?.like?.count ?? 0)
                if !compact, let commentCount = stat?.comment?.count, commentCount > 0 {
                    Label(Formatters.count(commentCount), systemImage: "bubble.right")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, compact ? 9 : 12)
            .padding(.top, 2)
            .padding(.bottom, compact ? 8 : 10)
        }
    }

    // MARK: - 形态二：图文 / 文字 / 转发动态卡片（紧凑高可读性）

    private var generalPostCard: some View {
        VStack(alignment: .leading, spacing: compact ? 6 : 8) {
            HStack(spacing: compact ? 6 : 8) {
                compactAuthorLink(avatarSize: compact ? 22 : 26)
                Spacer(minLength: 4)
                if !compact, let kindBadge {
                    Text(kindBadge)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.06), in: Capsule(style: .continuous))
                }
            }

            BiliLink(value: DynamicRoute(id: item.idStr)) {
                VStack(alignment: .leading, spacing: compact ? 6 : 8) {
                    if let title = opusTitle, !title.isEmpty {
                        Text(title)
                            .font((compact ? Font.footnote : Font.subheadline).weight(.bold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }

                    if let text = dynamicText, !text.isEmpty {
                        RichText(text: text,
                                 font: compact ? .footnote : .callout,
                                 lineSpacing: compact ? 1.5 : 2.5,
                                 selectable: false,
                                 emotes: item.modules.moduleDynamic?.inlineEmotes ?? [:])
                            .lineLimit(compact ? 4 : 6)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    majorMediaContent

                    if let orig = item.orig {
                        DynamicQuoteView(origin: orig)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            footer
                .padding(.top, 2)
        }
        .padding(compact ? 9 : 12)
    }

    private var kindBadge: String? {
        if item.orig != nil { return "转发" }
        if let major = item.modules.moduleDynamic?.major,
           major.type == "MAJOR_TYPE_DRAW" || major.type == "MAJOR_TYPE_OPUS" {
            return "图文"
        }
        return "动态"
    }

    private var opusTitle: String? {
        item.modules.moduleDynamic?.major?.opus?.title
    }

    private func compactAuthorLink(avatarSize: CGFloat) -> some View {
        let content = HStack(spacing: 6) {
            RemoteImage(url: Formatters.https(item.modules.moduleAuthor?.face ?? ""), variant: .avatar)
                .frame(width: avatarSize, height: avatarSize)
                .clipShape(Circle())

            Text(item.modules.moduleAuthor?.name ?? "未知用户")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)

            if !compact, let time = item.modules.moduleAuthor?.pubTime, !time.isEmpty {
                Text("· \(time)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        return Group {
            if let mid = item.modules.moduleAuthor?.mid {
                BiliLink(value: UpRoute(mid: mid)) { content }
                    .buttonStyle(.plain)
            } else {
                content
            }
        }
    }

    /// 卡片主文字：图文动态优先取 desc，其次摘要；其余取动态正文。
    private var dynamicText: String? {
        if let text = item.modules.moduleDynamic?.desc?.text, !text.isEmpty {
            return text
        }
        if item.modules.moduleDynamic?.major?.type == "MAJOR_TYPE_OPUS" {
            return item.modules.moduleDynamic?.major?.opus?.summary?.text
        }
        return nil
    }

    @ViewBuilder
    private var majorMediaContent: some View {
        if let major = item.modules.moduleDynamic?.major {
            switch major.type {
            case "MAJOR_TYPE_DRAW":
                if let draw = major.draw {
                    DynamicImageGridView(urls: draw.imageURLs)
                }
            case "MAJOR_TYPE_OPUS":
                if let opus = major.opus, !opus.picsURLs.isEmpty {
                    DynamicImageGridView(urls: opus.picsURLs)
                }
            default:
                EmptyView()
            }
        }
    }

    private var repostTarget: DynamicRepostTarget {
        let preview = dynamicText
            ?? item.modules.moduleDynamic?.major?.archive?.title
            ?? item.modules.moduleDynamic?.major?.resolvedLive?.title
            ?? ""
        return DynamicRepostTarget(
            id: item.idStr,
            authorName: item.modules.moduleAuthor?.name ?? "未知用户",
            authorAvatar: item.modules.moduleAuthor?.face,
            previewText: preview
        )
    }

    private var footer: some View {
        HStack(spacing: compact ? 10 : 16) {
            DynamicLikeButton(dynamicID: item.idStr,
                              initialLiked: stat?.like?.status ?? false,
                              initialCount: stat?.like?.count ?? 0)
            Label(Formatters.count(stat?.comment?.count ?? 0), systemImage: "bubble.right")
            if !compact {
                DynamicRepostButton(target: repostTarget,
                                    initialCount: stat?.forward?.count ?? 0,
                                    onReposted: onReposted)
            }
            Spacer(minLength: 2)
            if let onRequestDelete {
                Menu {
                    Button(role: .destructive) {
                        onRequestDelete()
                    } label: {
                        Label("删除动态", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .accessibilityLabel("更多操作")
            }
            if !compact {
                BiliLink(value: DynamicRoute(id: item.idStr)) {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("查看动态详情")
            }
        }
        .font(compact ? .caption2 : .caption)
        .monospacedDigit()
        .foregroundStyle(.secondary)
    }

    private var stat: DynamicItem.ModuleStat? {
        item.modules.moduleStat
    }
}

/// 转发动态中的引用内容块：采用苹果原生 Mail/Notes 风格的左侧竖条引用容器。
struct DynamicQuoteView: View {
    let origin: DynamicOrigin
    var opensOrigin = false

    var body: some View {
        let box = quoteBox
        if opensOrigin, let oid = origin.idStr, !oid.isEmpty {
            BiliLink(value: DynamicRoute(id: oid)) {
                box
            }
            .buttonStyle(.plain)
            .help("查看原动态")
        } else {
            box
        }
    }

    private var quoteBox: some View {
        HStack(alignment: .top, spacing: 8) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(Color.accentColor.opacity(0.45))
                .frame(width: 3)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    RemoteImage(url: Formatters.https(origin.modules?.moduleAuthor?.face ?? ""), variant: .avatar)
                        .frame(width: 18, height: 18)
                        .clipShape(Circle())
                    Text(origin.modules?.moduleAuthor?.name ?? "未知用户")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }

                if let text = quotedText, !text.isEmpty {
                    RichText(text: text,
                             font: .footnote,
                             lineSpacing: 2,
                             selectable: false,
                             emotes: origin.modules?.moduleDynamic?.inlineEmotes ?? [:])
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)
                }

                quotedContent
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
    }

    private var quotedText: String? {
        if let text = origin.modules?.moduleDynamic?.desc?.text, !text.isEmpty {
            return text
        }
        if origin.modules?.moduleDynamic?.major?.type == "MAJOR_TYPE_OPUS" {
            return origin.modules?.moduleDynamic?.major?.opus?.summary?.text
        }
        return nil
    }

    @ViewBuilder
    private var quotedContent: some View {
        let major = origin.modules?.moduleDynamic?.major
        if let archive = major?.archive {
            DynamicArchiveRow(archive: archive, linked: false)
        } else if let live = major?.resolvedLive {
            DynamicLiveRow(live: live,
                           uname: origin.modules?.moduleAuthor?.name,
                           face: origin.modules?.moduleAuthor?.face,
                           linked: false)
        } else if let draw = major?.draw {
            DynamicImageGridView(urls: draw.imageURLs, maxWidth: 240, maxPreviewCount: 3)
        } else if let opus = major?.opus {
            DynamicImageGridView(urls: opus.picsURLs, maxWidth: 240, maxPreviewCount: 3)
        }
    }
}

/// 紧凑直播引用行（用于转发直播动态内部与动态详情页）。
struct DynamicLiveRow: View {
    let live: DynamicItem.ModuleDynamic.Major.ResolvedLive
    var uname: String?
    var face: String?
    var linked = true

    var body: some View {
        if linked {
            BiliLink(value: LiveRoute(roomId: live.roomId, uname: uname, face: face, title: live.title)) {
                rowContent
            }
            .buttonStyle(.plain)
        } else {
            rowContent
        }
    }

    private var rowContent: some View {
        HStack(spacing: 9) {
            ZStack(alignment: .topLeading) {
                RemoteImage(url: Formatters.https(live.cover), variant: .card)
                    .frame(width: 124, height: 70)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                Text(live.badgeText)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(live.isLiving ? Color.red.opacity(0.90) : Color.black.opacity(0.65),
                                in: Capsule(style: .continuous))
                    .padding(4)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(live.title)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                HStack(spacing: 6) {
                    if let area = live.areaName, !area.isEmpty {
                        Text(area)
                            .lineLimit(1)
                    }
                    if let watched = live.watchedText, !watched.isEmpty {
                        Text("· \(watched)")
                            .lineLimit(1)
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(7)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// 紧凑视频引用行（用于转发动态内部与动态详情页）：16:9 封面带时长，右侧展示标题与播放/弹幕数据。
struct DynamicArchiveRow: View {
    let archive: DynamicItem.ModuleDynamic.Major.Archive
    var linked = true

    var body: some View {
        if linked, let bvid = archive.bvid, !bvid.isEmpty {
            BiliLink(value: bvid) {
                rowContent
            }
            .buttonStyle(.plain)
            .videoHeroSource(bvid)
        } else {
            rowContent
        }
    }

    private var rowContent: some View {
        HStack(spacing: 9) {
            ZStack(alignment: .bottomTrailing) {
                RemoteImage(url: Formatters.https(archive.cover ?? ""), variant: .card)
                    .frame(width: 124, height: 70)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                if let duration = archive.durationText, !duration.isEmpty {
                    Text(duration)
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1.5)
                        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .foregroundStyle(.white)
                        .padding(4)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(archive.title ?? "")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                if let play = archive.stat?.play, !play.isEmpty {
                    HStack(spacing: 8) {
                        HStack(spacing: 2) {
                            Image(systemName: "play.fill")
                                .font(.system(size: 8))
                            Text(play)
                        }
                        if let dm = archive.stat?.danmaku, !dm.isEmpty {
                            HStack(spacing: 2) {
                                Image(systemName: "text.bubble")
                                    .font(.system(size: 8))
                                Text(dm)
                            }
                        }
                    }
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(7)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// 统一的动态图片网格（兼容带图 draw 与图文 opus.pics）：
/// 单图 16:9 限高横幅防霸屏，双图 4:3 并排，三图及以上 3 列紧贴网格且超 6 张显示 `+N` 角标。
struct DynamicImageGridView: View {
    let urls: [URL?]
    var maxWidth: CGFloat = .infinity
    var spacing: CGFloat = 4
    var cornerRadius: CGFloat = 10
    var maxPreviewCount: Int = 6

    private var validURLs: [URL] {
        urls.compactMap { $0 }
    }

    var body: some View {
        if validURLs.count == 1, let single = validURLs.first {
            DynamicImageTile(url: single, cornerRadius: cornerRadius, aspectRatio: 16 / 9)
                .frame(maxWidth: maxWidth, maxHeight: 220, alignment: .leading)
        } else if validURLs.count == 2 {
            HStack(spacing: spacing) {
                ForEach(Array(validURLs.enumerated()), id: \.offset) { _, url in
                    DynamicImageTile(url: url, cornerRadius: cornerRadius, aspectRatio: 4 / 3)
                }
            }
            .frame(maxWidth: maxWidth, alignment: .leading)
        } else if !validURLs.isEmpty {
            // 最多 6 张图（2 行 × 3 列）：改用确定性非 lazy 网格，彻底消除 LazyVStack 内嵌套 LazyVGrid
            // 导致的 iOS 滚动锚点丢失与高度估算回弹。
            let visible = Array(validURLs.prefix(maxPreviewCount))
            let overflow = validURLs.count - visible.count
            let rowCount = Int(ceil(Double(visible.count) / 3.0))
            VStack(spacing: spacing) {
                ForEach(0..<rowCount, id: \.self) { row in
                    HStack(spacing: spacing) {
                        ForEach(0..<3, id: \.self) { col in
                            let index = row * 3 + col
                            if index < visible.count {
                                ZStack {
                                    DynamicImageTile(url: visible[index], cornerRadius: cornerRadius, aspectRatio: 1)
                                    if overflow > 0 && index == visible.count - 1 {
                                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                            .fill(.black.opacity(0.48))
                                            .overlay {
                                                Text("+\(overflow)")
                                                    .font(.title3.weight(.bold))
                                                    .monospacedDigit()
                                                    .foregroundStyle(.white)
                                            }
                                    }
                                }
                            } else {
                                Color.clear
                                    .aspectRatio(1, contentMode: .fit)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: maxWidth, alignment: .leading)
        }
    }
}

/// 动态图片块：按指定比例裁剪铺满，不给原图尺寸参与布局的机会，避免错位。
struct DynamicImageTile: View {
    let url: URL
    var cornerRadius: CGFloat = 10
    var aspectRatio: CGFloat = 1

    var body: some View {
        Color.clear
            .aspectRatio(aspectRatio, contentMode: .fit)
            .overlay {
                RemoteImage(url: url, variant: .keepAspect)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

/// 动态点赞按钮：检查登录态、乐观更新与精确回滚、同步服务端刷新值并带微动画和触感。
struct DynamicLikeButton: View {
    let dynamicID: String
    let initialLiked: Bool
    let initialCount: Int

    @EnvironmentObject private var session: SessionStore
    @State private var liked: Bool
    @State private var count: Int
    @State private var isBusy = false
    @State private var showLogin = false

    init(dynamicID: String, initialLiked: Bool, initialCount: Int) {
        self.dynamicID = dynamicID
        self.initialLiked = initialLiked
        self.initialCount = initialCount
        _liked = State(initialValue: initialLiked)
        _count = State(initialValue: initialCount)
    }

    var body: some View {
        Button {
            toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: liked ? "heart.fill" : "heart")
                    .biliSymbolReplaceTransition()
                Text(Formatters.count(count))
                    .biliNumericTextTransition()
            }
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(liked ? Color.red : Color.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
        .help(liked ? "取消点赞" : "点赞")
        .accessibilityLabel(liked ? "取消点赞" : "点赞")
        #if os(iOS)
        .biliSensoryFeedback(.impactLight, trigger: liked)
        #endif
        .biliOnChange(of: initialLiked) { _, newValue in
            if !isBusy { liked = newValue }
        }
        .biliOnChange(of: initialCount) { _, newValue in
            if !isBusy { count = newValue }
        }
        .sheet(isPresented: $showLogin) { LoginView() }
    }

    private func toggle() {
        guard session.loggedIn else {
            showLogin = true
            return
        }
        guard !isBusy else { return }
        isBusy = true
        let oldLiked = liked
        let oldCount = count
        let target = !oldLiked
        withAnimation(.snappy(duration: 0.2)) {
            liked = target
            count = max(0, oldCount + (target ? 1 : -1))
        }
        Task {
            defer { isBusy = false }
            do {
                try await DynamicService().like(dynamicID: dynamicID, liked: target)
            } catch {
                withAnimation(.snappy(duration: 0.2)) {
                    liked = oldLiked
                    count = oldCount
                }
            }
        }
    }
}

extension DynamicItem.ModuleDynamic.Major.Draw {
    var imageURLs: [URL?] {
        (items ?? []).map { Formatters.https($0.src ?? "") }
    }
}

extension DynamicItem.ModuleDynamic.Major.Opus {
    var picsURLs: [URL?] {
        (pics ?? []).map { Formatters.https($0.url ?? $0.src ?? "") }
    }
}

/// 单一连续瀑布流布局（无分块断层、无嵌套/并行 LazyVStack）：
/// 直接按每张卡片的真实测量高度贪心排入当前最短列，带布局缓存避免重复测量，
/// 既实现全列表零空洞紧凑排列，又保障原生 `UIScrollView` 稳定滚动锚点与丝滑列数缩放动画。
@available(iOS 16.0, macOS 13.0, *)
private struct DynamicMasonryLayout: Layout {
    let columnCount: Int
    var spacing: CGFloat = 12
    var firstItemID: String = ""

    struct LayoutCache {
        var width: CGFloat = -1
        var columns: Int = 0
        var count: Int = 0
        var firstItemID: String = ""
        var colWidth: CGFloat = 0
        var colHeights: [CGFloat] = []
        var heights: [CGFloat] = []
        var origins: [CGPoint] = []
        var totalHeight: CGFloat = 0
    }

    func makeCache(subviews: Subviews) -> LayoutCache {
        LayoutCache()
    }

    func updateCache(_ cache: inout LayoutCache, subviews: Subviews) {
        // 仅在卡片数量减少或首条变化（刷新/筛选）时清空缓存；翻页追加时保留已有高度缓存，将重排降至 O(delta)。
        if subviews.count < cache.count || cache.firstItemID != firstItemID {
            cache.width = -1
        }
    }

    private func computeIfNeeded(totalWidth: CGFloat, subviews: Subviews, cache: inout LayoutCache) {
        let count = max(1, columnCount)
        let sameGeometry = abs(cache.width - totalWidth) <= 0.5
            && cache.columns == count
            && cache.colHeights.count == count
            && cache.firstItemID == firstItemID

        if sameGeometry, cache.count == subviews.count, cache.heights.count == subviews.count {
            return
        }

        let colWidth = max(1, (totalWidth - spacing * CGFloat(count - 1)) / CGFloat(count))
        let canAppend = sameGeometry && subviews.count > cache.count && cache.heights.count == cache.count
        var colHeights = canAppend ? cache.colHeights : Array(repeating: CGFloat(0), count: count)
        var heights = canAppend ? cache.heights : []
        var origins = canAppend ? cache.origins : []
        let startIndex = canAppend ? cache.count : 0

        heights.reserveCapacity(subviews.count)
        origins.reserveCapacity(subviews.count)

        let childProposal = ProposedViewSize(width: colWidth, height: nil)
        for index in startIndex..<subviews.count {
            let size = subviews[index].sizeThatFits(childProposal)
            var shortest = 0
            for idx in 1..<count where colHeights[idx] < colHeights[shortest] {
                shortest = idx
            }
            let x = CGFloat(shortest) * (colWidth + spacing)
            let y = colHeights[shortest] > 0 ? colHeights[shortest] + spacing : 0
            heights.append(size.height)
            origins.append(CGPoint(x: x, y: y))
            colHeights[shortest] = y + size.height
        }

        cache.width = totalWidth
        cache.columns = count
        cache.count = subviews.count
        cache.firstItemID = firstItemID
        cache.colWidth = colWidth
        cache.colHeights = colHeights
        cache.heights = heights
        cache.origins = origins
        cache.totalHeight = colHeights.max() ?? 0
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout LayoutCache) -> CGSize {
        let totalWidth = proposal.width ?? 0
        guard totalWidth > 0, !subviews.isEmpty else { return .zero }
        computeIfNeeded(totalWidth: totalWidth, subviews: subviews, cache: &cache)
        return CGSize(width: totalWidth, height: cache.totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout LayoutCache) {
        guard bounds.width > 0, !subviews.isEmpty else { return }
        computeIfNeeded(totalWidth: bounds.width, subviews: subviews, cache: &cache)
        for (index, subview) in subviews.enumerated() where index < cache.origins.count {
            let origin = cache.origins[index]
            let height = cache.heights[index]
            subview.place(
                at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
                proposal: ProposedViewSize(width: cache.colWidth, height: height)
            )
        }
    }
}
