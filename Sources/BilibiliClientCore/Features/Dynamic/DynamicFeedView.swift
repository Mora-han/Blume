import SwiftUI

struct DynamicFeedView: View {
    /// 所在标签是否可见（见 `\.isTabVisible`）：隐藏页不声明工具栏条目，
    /// 否则 keep-alive 下会合并进当前窗口（多出刷新 / 编辑按钮）。
    @Environment(\.isTabVisible) private var isTabVisible
    @EnvironmentObject private var session: SessionStore
    @AppStorage("videoDisplayMode") private var displayMode = VideoDisplayMode.card
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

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

    /// 自适应多列瀑布流列数：充分利用 iPad / Mac 屏幕宽度，提升单屏可读内容密度。
    private var columnCount: Int {
        if horizontalSizeClass == .compact { return 1 }
        if containerWidth >= 1400 { return 4 }
        if containerWidth >= 1040 { return 3 }
        if containerWidth >= 680 { return 2 }
        return 1
    }

    var body: some View {
        feedContent
        #if os(macOS)
        .navigationTitle("动态")
        #else
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            #if os(iOS)
            // 与首页 /「我的」保持 100% 家族式顶栏：iPad 放在左上角与系统 Tab Bar 齐平，
            // iPhone 居中；隐藏外层共享底板避免与分段控件自带胶囊重影。
            ToolbarItem(placement: horizontalSizeClass == .regular ? .topBarLeading : .principal) {
                filterPicker
            }
            .sharedBackgroundVisibility(.hidden)
            if session.loggedIn {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showComposer = true
                    } label: {
                        Image(systemName: "square.and.pencil")
                    }
                    .accessibilityLabel("发布动态")
                }
            }
            #else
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
            #endif
        }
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
        .sensoryFeedback(.selection, trigger: filter)
        #endif
    }

    /// 动态内容列表（顶部关注 UP 主横向过滤条 + 自适应多列平衡瀑布流 + 下拉刷新与自动翻页）
    private var feedContent: some View {
        ScrollView {
            VStack(spacing: 12) {
                if session.loggedIn && !portalUps.isEmpty {
                    portalUpStrip
                }

                if isLoading && items.isEmpty {
                    DynamicFeedSkeleton(mode: displayMode)
                } else if filteredItems.isEmpty && !items.isEmpty {
                    ContentUnavailableView(
                        filter == .video ? "当前页暂无视频动态" : "当前页暂无图文动态",
                        systemImage: filter == .video ? "film" : "text.below.photo",
                        description: Text("下滑加载更多或切换回「全部」查看")
                    )
                    .padding(.vertical, 48)
                } else if columnCount > 1 {
                    let columns = distributeIntoColumns(filteredItems, count: columnCount)
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(0..<columnCount, id: \.self) { colIndex in
                            LazyVStack(spacing: 12) {
                                ForEach(columns[colIndex]) { item in
                                    DynamicCardView(
                                        item: item,
                                        onRequestDelete: canDelete(item) ? { pendingDeleteItem = item } : nil,
                                        onReposted: { refreshNotice = .info("已转发") }
                                    )
                                }
                            }
                            .frame(maxWidth: .infinity)
                        }
                    }
                } else {
                    LazyVStack(spacing: 12) {
                        ForEach(filteredItems) { item in
                            DynamicCardView(
                                item: item,
                                onRequestDelete: canDelete(item) ? { pendingDeleteItem = item } : nil,
                                onReposted: { refreshNotice = .info("已转发") }
                            )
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
        }
        #if os(iOS)
        .background(Color(uiColor: .systemGroupedBackground))
        #endif
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
            if abs(newWidth - containerWidth) > 2 {
                containerWidth = newWidth
            }
        }
        .feedRefreshable { await refresh() }
        .autoLoadMore { await loadMore() }
    }

    /// 预估高度平衡分列：把每条动态放进当前最矮的那一列，既消除网格空洞又保持列底齐整。
    private func distributeIntoColumns(_ list: [DynamicItem], count: Int) -> [[DynamicItem]] {
        guard count > 1 else { return [list] }
        var cols = Array(repeating: [DynamicItem](), count: count)
        var heights = Array(repeating: 0, count: count)
        for item in list {
            var shortest = 0
            for idx in 1..<count where heights[idx] < heights[shortest] {
                shortest = idx
            }
            cols[shortest].append(item)
            heights[shortest] += estimatedCardWeight(for: item)
        }
        return cols
    }

    private func estimatedCardWeight(for item: DynamicItem) -> Int {
        let major = item.modules.moduleDynamic?.major
        if major?.type == "MAJOR_TYPE_ARCHIVE" || major?.resolvedLive != nil {
            return 245
        }
        var weight = 82
        if let opusTitle = item.modules.moduleDynamic?.major?.opus?.title, !opusTitle.isEmpty {
            weight += 24
        }
        let descCount = item.modules.moduleDynamic?.desc?.text?.count
            ?? item.modules.moduleDynamic?.major?.opus?.summary?.text?.count
            ?? 0
        weight += min(descCount / 18, 6) * 18

        if let major = item.modules.moduleDynamic?.major {
            switch major.type {
            case "MAJOR_TYPE_DRAW":
                let count = major.draw?.items?.count ?? 0
                weight += count == 1 ? 180 : (count <= 3 ? 115 : 200)
            case "MAJOR_TYPE_OPUS":
                let count = major.opus?.pics?.count ?? 0
                if count > 0 {
                    weight += count == 1 ? 180 : (count <= 3 ? 115 : 200)
                }
            default:
                break
            }
        }
        if item.orig != nil {
            weight += 135
        }
        return weight
    }

    /// 动态页顶部横向关注的 UP 主头像过滤栏（点谁看谁的动态，带红点更新提示）。
    private var portalUpStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 12) {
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
        .sensoryFeedback(.selection, trigger: selectedUpMid)
        #else
        .contentCard(cornerRadius: 14)
        #endif
    }

    private func selectPortalUp(_ mid: Int?) {
        guard selectedUpMid != mid else { return }
        selectedUpMid = mid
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
            portalUps = await upsTask
            await feedTask
        } else {
            portalUps = []
            selectedUpMid = nil
            await load(force: true)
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

/// 动态卡片：
/// - 视频投稿动态：采用满幅 16:9 大封面 + 覆盖式播放/弹幕/时长指标 + 紧致标题简介 + 单行作者互动栏，
///   彻底消除小封面套娃造成的四周大面积留白；
/// - 图文 / 文字 / 转发动态：单行紧凑作者栏 + 图文标题 + 清晰正文 + 紧凑配图/引用块 + 轻量互动栏。
struct DynamicCardView: View {
    let item: DynamicItem
    var onRequestDelete: (() -> Void)?
    var onReposted: (() -> Void)?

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
            HStack(spacing: 8) {
                compactAuthorLink(avatarSize: 22)
                Spacer(minLength: 4)
                DynamicLikeButton(dynamicID: item.idStr,
                                  initialLiked: stat?.like?.status ?? false,
                                  initialCount: stat?.like?.count ?? 0)
                if let commentCount = stat?.comment?.count, commentCount > 0 {
                    Label(Formatters.count(commentCount), systemImage: "bubble.right")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 2)
            .padding(.bottom, 10)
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

            HStack(spacing: 8) {
                compactAuthorLink(avatarSize: 22)
                Spacer(minLength: 4)
                DynamicLikeButton(dynamicID: item.idStr,
                                  initialLiked: stat?.like?.status ?? false,
                                  initialCount: stat?.like?.count ?? 0)
                if let commentCount = stat?.comment?.count, commentCount > 0 {
                    Label(Formatters.count(commentCount), systemImage: "bubble.right")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 2)
            .padding(.bottom, 10)
        }
    }

    // MARK: - 形态二：图文 / 文字 / 转发动态卡片（紧凑高可读性）

    private var generalPostCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                compactAuthorLink(avatarSize: 26)
                Spacer(minLength: 4)
                if let kindBadge {
                    Text(kindBadge)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.06), in: Capsule(style: .continuous))
                }
            }

            BiliLink(value: DynamicRoute(id: item.idStr)) {
                VStack(alignment: .leading, spacing: 8) {
                    if let title = opusTitle, !title.isEmpty {
                        Text(title)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }

                    if let text = dynamicText, !text.isEmpty {
                        RichText(text: text,
                                 font: .callout,
                                 lineSpacing: 2.5,
                                 selectable: false,
                                 emotes: item.modules.moduleDynamic?.inlineEmotes ?? [:])
                            .lineLimit(6)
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
        .padding(12)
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

            if let time = item.modules.moduleAuthor?.pubTime, !time.isEmpty {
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
        HStack(spacing: 16) {
            DynamicLikeButton(dynamicID: item.idStr,
                              initialLiked: stat?.like?.status ?? false,
                              initialCount: stat?.like?.count ?? 0)
            Label(Formatters.count(stat?.comment?.count ?? 0), systemImage: "bubble.right")
            DynamicRepostButton(target: repostTarget,
                                initialCount: stat?.forward?.count ?? 0,
                                onReposted: onReposted)
            Spacer()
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
            BiliLink(value: DynamicRoute(id: item.idStr)) {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("查看动态详情")
        }
        .font(.caption)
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
            let visible = Array(validURLs.prefix(maxPreviewCount))
            let overflow = validURLs.count - visible.count
            let columns = Array(repeating: GridItem(.flexible(), spacing: spacing), count: 3)
            LazyVGrid(columns: columns, spacing: spacing) {
                ForEach(Array(visible.enumerated()), id: \.offset) { index, url in
                    ZStack {
                        DynamicImageTile(url: url, cornerRadius: cornerRadius, aspectRatio: 1)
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
                    .contentTransition(.symbolEffect(.replace))
                Text(Formatters.count(count))
                    .contentTransition(.numericText())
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
        .sensoryFeedback(.impact(weight: .light), trigger: liked)
        #endif
        .onChange(of: initialLiked) { _, newValue in
            if !isBusy { liked = newValue }
        }
        .onChange(of: initialCount) { _, newValue in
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
