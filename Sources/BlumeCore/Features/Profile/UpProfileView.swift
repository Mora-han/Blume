import SwiftUI

/// UP 主主页
struct UpProfileView: View {
    let mid: Int
    /// 是否以嵌入式检视器形态呈现在视频播放页右侧栏（iPad / 宽屏两栏）
    var isEmbeddedInInspector: Bool = false

    @EnvironmentObject private var session: SessionStore
    /// 所在标签是否可见（见 `\.isTabVisible`）：隐藏页不声明工具栏条目，
    /// 否则 keep-alive 下会合并进当前窗口（多出刷新按钮）。
    @Environment(\.isTabVisible) private var isTabVisible
    @AppStorage("videoDisplayMode") private var displayMode = VideoDisplayMode.card
    @State private var card: UpCardData.Card?
    @State private var order: UpOrder = .pubdate
    @State private var followerCount = 0
    @State private var videos: [SeriesArchive] = []
    @State private var page = 0
    @State private var hasMore = true
    @State private var isLoadingInfo = true
    @State private var isLoadingVideos = true
    @State private var isLoadingMore = false
    /// `load()`（info + videos 两连发）是否在途：单飞用它判断，
    /// **不能**借用 `isLoadingInfo` —— 它的初值是 true（用来首屏出骨架），
    /// v1.9.12 曾拿它当守卫，结果 `.task` 首次调用就被挡死，页面永远停在骨架屏。
    @State private var isLoadInFlight = false
    /// 「已尝试过」：进过页就置位（失败也不再自动重拉），下拉刷新与手动重试不受影响。
    @State private var hasLoaded = false
    /// 上一次翻页是否失败（失败时底部显示可点重试行）
    @State private var loadMoreFailed = false
    @State private var videoLoadToken = 0
    @State private var dynamicLoadToken = 0
    @State private var infoError: String?
    @State private var videoError: String?
    @State private var refreshNotice: RefreshNotice?
    @State private var isFollowing = false
    @State private var isTogglingFollow = false
    @State private var showUnfollowConfirm = false
    @State private var followError: String?
    @State private var showLogin = false

    private enum ProfileTab: Int, CaseIterable, Identifiable {
        case videos = 0
        case dynamics = 1
        var id: Int { rawValue }
    }
    @State private var selectedTab: ProfileTab = .videos
    @State private var dynamicItems: [DynamicItem] = []
    @State private var dynamicOffset: String?
    @State private var hasMoreDynamics = true
    @State private var isLoadingDynamics = false
    @State private var isLoadingMoreDynamics = false
    @State private var hasLoadedDynamics = false
    @State private var dynamicError: String?

    enum UpOrder: String, CaseIterable, Identifiable {
        case pubdate = "最新发布"
        case views = "最多播放"

        var id: String { rawValue }

        var apiValue: String {
            switch self {
            case .pubdate: return "pubdate"
            case .views: return "views"
            }
        }
    }

    private var usableVideos: [SeriesArchive] {
        videos.filter { !($0.bvid ?? "").isEmpty }
    }

    /// 本页 UP 主名字：卡片下方那一行显示的就是它。
    /// 投稿列表接口不带 UP 主名（那是本页主人），原先传空串 → 卡片统一显示
    /// 「未知UP主」，看起来像数据缺失。
    private var upName: String {
        card?.name ?? ""
    }

    var body: some View {
        Group {
            if isEmbeddedInInspector {
                profileScrollView
            } else {
                profileScrollView
                    #if os(macOS)
                    // 独立刷新按钮只留 macOS；iOS 用下拉刷新（见 RecommendView 同处说明）
                    .toolbar {
                        if isTabVisible {
                            ToolbarItem {
                                Button {
                                    Task { await refreshCurrentTab() }
                                } label: {
                                    Image(systemName: "arrow.clockwise")
                                }
                                .help("刷新")
                            }
                        }
                    }
                    #endif
                    .navigationTitle(card?.name ?? "UP主页")
                    // iOS 15 默认会按大标题排版，标题区吃掉近百 pt；压成 inline
                    .modifier(InlineNavTitle())
            }
        }
        .sheet(isPresented: $showLogin) {
            LoginView()
        }
        .alert("操作失败", isPresented: Binding(
            get: { followError != nil },
            set: { if !$0 { followError = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(followError ?? "")
        }
        .task {
            // 「已尝试过」即不再自动重拉：切走再回来不重新请求（下拉刷新仍可用）
            guard !hasLoaded else { return }
            await load()
        }
    }

    private var profileScrollView: some View {
        BiliRefreshableScrollView {
            await refreshCurrentTab()
        } content: {
            VStack(alignment: .leading, spacing: isEmbeddedInInspector ? 14 : 18) {
                headerArea

                Picker("UP主页分区", selection: $selectedTab) {
                    Text("投稿").tag(ProfileTab.videos)
                    Text("动态").tag(ProfileTab.dynamics)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: isEmbeddedInInspector ? .infinity : 280)
                #if os(iOS)
                .biliSensoryFeedback(.selection, trigger: selectedTab)
                #endif

                if selectedTab == .videos {
                    videoSection
                } else {
                    dynamicSection
                }
            }
            .modifier(ProfileContentWidthModifier(enabled: !isEmbeddedInInspector))
            #if os(iOS)
            .padding(.horizontal, isEmbeddedInInspector ? 14 : 16)
            .padding(.vertical, isEmbeddedInInspector ? 12 : 14)
            #else
            .padding(isEmbeddedInInspector ? 14 : 24)
            #endif
        }
        .autoLoadMore {
            if selectedTab == .videos {
                await loadMore()
            } else {
                await loadMoreDynamics()
            }
        }
        .refreshNoticeOverlay($refreshNotice)
        .biliOnChange(of: selectedTab) { _, tab in
            if tab == .dynamics && !hasLoadedDynamics {
                Task { await loadDynamics() }
            }
        }
    }

    @ViewBuilder
    private var headerArea: some View {
        if let card {
            header(card)
        } else if isLoadingInfo {
            ProfileHeaderSkeleton()
        } else if let infoError {
            LoadErrorView(message: infoError) {
                await loadInfo()
            }
            .frame(maxWidth: .infinity, minHeight: 100)
        }
    }

    @ViewBuilder
    private var videoSection: some View {
        if isLoadingVideos && usableVideos.isEmpty {
            VideoFeedSkeleton(mode: displayMode)
        } else if let videoError, usableVideos.isEmpty {
            LoadErrorView(message: videoError) {
                await loadVideos()
            }
        } else if usableVideos.isEmpty {
            EmptyStateView(title: "还没有投稿视频", systemImage: "video")
                .frame(maxWidth: .infinity, minHeight: 160)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("投稿视频")
                        .font(isEmbeddedInInspector ? .headline : .title3.bold())
                    Spacer()
                    Menu {
                        ForEach(UpOrder.allCases) { item in
                            Button {
                                guard order != item else { return }
                                order = item
                                Task { await loadVideos() }
                            } label: {
                                if item == order {
                                    Label(item.rawValue, systemImage: "checkmark")
                                } else {
                                    Text(item.rawValue)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(order.rawValue)
                                .font(.callout)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2)
                        }
                        .foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
                if isEmbeddedInInspector {
                    LazyVStack(spacing: 12) {
                        ForEach(usableVideos) { video in
                            BiliLink(value: video.bvid ?? "") {
                                MediaListRow(
                                    coverURL: video.pic ?? "",
                                    title: video.title ?? "未知标题",
                                    line2: upName,
                                    line3: "播放 \(Formatters.count(video.stat?.view ?? 0))",
                                    durationText: Formatters.duration(video.duration ?? 0)
                                )
                            }
                            .buttonStyle(.plain)
                            .videoContextMenu(bvid: video.bvid ?? "",
                                              aid: video.aid,
                                              title: video.title,
                                              upMid: mid,
                                              upName: upName)
                        }
                    }
                } else {
                    VideoFeedLayout(mode: displayMode) {
                        ForEach(usableVideos) { video in
                            BiliLink(value: video.bvid ?? "") {
                                VideoCardView(
                                    bvid: video.bvid ?? "",
                                    title: video.title ?? "未知标题",
                                    pic: video.pic ?? "",
                                    duration: video.duration ?? 0,
                                    ownerName: upName,
                                    viewCount: video.stat?.view ?? 0,
                                    badgeText: nil
                                )
                            }
                            .buttonStyle(.plain)
                            .videoHeroSource(video.bvid ?? "")
                            .videoContextMenu(bvid: video.bvid ?? "",
                                              aid: video.aid,
                                              title: video.title,
                                              upMid: mid,
                                              upName: upName)
                        }
                    } rowContent: {
                        ForEach(usableVideos) { video in
                            BiliLink(value: video.bvid ?? "") {
                                MediaListRow(
                                    coverURL: video.pic ?? "",
                                    title: video.title ?? "未知标题",
                                    line2: upName,
                                    line3: "播放 \(Formatters.count(video.stat?.view ?? 0))",
                                    durationText: Formatters.duration(video.duration ?? 0)
                                )
                            }
                            .buttonStyle(.plain)
                            .videoHeroSource(video.bvid ?? "")
                            .videoContextMenu(bvid: video.bvid ?? "",
                                              aid: video.aid,
                                              title: video.title,
                                              upMid: mid,
                                              upName: upName)
                        }
                    }
                }

                if !usableVideos.isEmpty {
                    LoadMoreFooter(isBusy: isLoadingMore, hasMore: hasMore, failed: loadMoreFailed) {
                        await loadMore()
                    }
                }
            }
        }
    }

    /// UP 主头部卡片。
    ///
    /// 布局要点（iPhone 宽度下的排版崩坏就是这么来的）：
    /// - 头像 + 信息 + 关注按钮那一行**只放名字/等级/签名**，三项统计另起一行、
    ///   横跨整张卡片。原先统计和名字挤在同一个 `HStack` 里，右边那个 `Spacer()`
    ///   会把剩余宽度全吃掉，信息列只剩 ~130pt：`Text` 被压到最小宽度后逐字换行，
    ///   于是「关注 / 粉丝 / 投稿」竖着排、UP 主名字一个字一行、认证胶囊也竖成长条。
    /// - 名字与认证胶囊都要 `lineLimit(1)` + `fixedSize`（按自身宽度排版）：
    ///   否则在窄宽度下它们仍会被压缩换行。
    private func header(_ card: UpCardData.Card) -> some View {
        let avatarSize: CGFloat = isEmbeddedInInspector ? 54 : 76
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: isEmbeddedInInspector ? .center : .top, spacing: isEmbeddedInInspector ? 12 : 16) {
                RemoteImage(url: Formatters.https(card.face ?? ""), variant: .avatar)
                    .frame(width: avatarSize, height: avatarSize)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(.white.opacity(0.15), lineWidth: 1))

                VStack(alignment: .leading, spacing: isEmbeddedInInspector ? 4 : 6) {
                    Text(card.name ?? "未知用户")
                        .font(isEmbeddedInInspector ? .title3.bold() : .title2.bold())
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)

                    if let level = card.levelInfo?.currentLevel {
                        Text("Lv.\(level)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                // 名字/等级/认证按自身宽度排版：不参与「被 Spacer 抢剩下的宽度」。
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)

                Spacer(minLength: 8)

                followButton
                    .controlSize(isEmbeddedInInspector ? .small : .regular)
                    .layoutPriority(2)
            }

            // 认证文案可以很长（"2025年度虚拟UP主、2024年度原创音乐奖UP主、2022百大UP主"）。
            // **必须放在整卡宽度这一层**：塞进右边那个被 `Spacer` + 关注按钮挤过的小列里，
            // 它只有 ~130pt 可用——换行会拉成竖条（修复前那样），单行则被截成
            // "2025年度虚…"。这里单行 + 缩字，宽度不够时整体缩小而不是省略。
            if let title = card.official?.title, !title.isEmpty {
                Text(title)
                    .font(.caption2)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.blue.opacity(0.15), in: Capsule())
                    .foregroundStyle(.blue)
            }

            if let sign = card.sign, !sign.isEmpty {
                Text(sign)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // 三项统计独占一行：每一项都不许换行，间距由 `Spacer` 均分。
            HStack(spacing: 0) {
                statItem("关注", Formatters.count(card.attention ?? 0))
                Spacer(minLength: 12)
                statItem("粉丝", Formatters.count(followerCount))
                Spacer(minLength: 12)
                statItem("投稿", "\(usableVideos.count)\(hasMore ? "+" : "")")
            }
            // 上限 420pt：iPhone 上本来就不足这个宽度（三项自然铺满）；
            // macOS 宽窗下不设上限会被 `Spacer` 拉到两三百点的间距，稀得看不出成组。
            .frame(maxWidth: 420, alignment: .leading)
        }
        .padding(14)
        .contentCard(cornerRadius: 16)
    }

    /// 一项统计：标签在上、数值在下（与 B 站 App 同款），整体按自身宽度排版。
    private func statItem(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.callout.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .monospacedDigit()
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        // 关键：整组不换行、不被压缩。少了这条，iOS 15 会把「关注」拆成两行。
        .fixedSize(horizontal: true, vertical: false)
    }

    private var followButton: some View {
        Group {
            if isFollowing {
                Button {
                    showUnfollowConfirm = true
                } label: {
                    Label("已关注", systemImage: "checkmark")
                        .font(.callout.weight(.medium))
                        .frame(minWidth: 64)
                }
                .buttonStyle(.bordered)
                .confirmationDialog("取消关注 \(upName.isEmpty ? "该 UP 主" : upName)？",
                                    isPresented: $showUnfollowConfirm,
                                    titleVisibility: .visible) {
                    Button("取消关注", role: .destructive) {
                        toggleFollow()
                    }
                    Button("保留关注", role: .cancel) {}
                }
            } else {
                Button {
                    toggleFollow()
                } label: {
                    if isTogglingFollow {
                        ProgressView()
                            .controlSize(.small)
                            .frame(minWidth: 64)
                    } else {
                        Label("关注", systemImage: "plus")
                            .font(.callout.weight(.medium))
                            .frame(minWidth: 64)
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .disabled(isTogglingFollow)
        .help(isFollowing ? "取消关注" : "关注")
    }

    private func load() async {
        // 单飞：刷新手势与 .task 撞车时只跑一轮；信息与视频并发拉取减少等待 RTT
        guard !isLoadInFlight else { return }
        isLoadInFlight = true
        hasLoaded = true
        async let info: Void = loadInfo()
        async let vids: Void = loadVideos()
        _ = await (info, vids)
        isLoadInFlight = false
    }

    private func loadInfo() async {
        isLoadingInfo = true
        infoError = nil
        do {
            let data = try await UpService().info(mid: mid)
            card = data.card
            followerCount = data.follower ?? data.card?.fans ?? 0
            if session.loggedIn {
                isFollowing = (try? await RelationService().relation(fid: mid))?.isFollowing ?? false
            }
        } catch {
            infoError = error.localizedDescription
        }
        isLoadingInfo = false
    }

    private func loadVideos(isRefresh: Bool = false) async {
        videoLoadToken &+= 1
        let token = videoLoadToken
        let hadItems = !videos.isEmpty
        if !isRefresh || !hadItems {
            isLoadingVideos = true
        }
        isLoadingMore = false
        loadMoreFailed = false
        videoError = nil
        do {
            let data = try await UpService().videos(mid: mid, page: 1, order: order.apiValue)
            guard token == videoLoadToken else { return }
            videos = data.archives
            BiliImages.prefetch(data.archives.compactMap(\.pic), variant: .card)
            page = 1
            hasMore = data.archives.count >= 30
            if isRefresh && !data.archives.isEmpty {
                RefreshHaptics.succeeded()
            }
        } catch {
            guard token == videoLoadToken else { return }
            videoError = error.localizedDescription
            if isRefresh && hadItems {
                refreshNotice = .failed(error)
            }
        }
        if token == videoLoadToken {
            isLoadingVideos = false
        }
    }

    private func loadMore() async {
        guard !isLoadingMore, hasMore, !videos.isEmpty else { return }
        isLoadingMore = true
        loadMoreFailed = false
        let token = videoLoadToken
        do {
            let data = try await UpService().videos(mid: mid, page: page + 1, order: order.apiValue)
            guard token == videoLoadToken else { return }
            let fresh = videos.appendUnique(data.archives)
            BiliImages.prefetch(fresh.compactMap(\.pic), variant: .card)
            page += 1
            hasMore = !fresh.isEmpty && data.archives.count >= 30
        } catch {
            if token == videoLoadToken { loadMoreFailed = true }
        }
        if token == videoLoadToken {
            isLoadingMore = false
        }
    }

    private func toggleFollow() {
        guard session.loggedIn else {
            showLogin = true
            return
        }
        guard !isTogglingFollow else { return }
        isTogglingFollow = true
        let target = !isFollowing
        Task {
            do {
                try await RelationService().modify(fid: mid, follow: target)
                isFollowing = target
                followerCount = max(0, followerCount + (target ? 1 : -1))
                #if os(iOS)
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                #endif
            } catch {
                followError = error.localizedDescription
            }
            isTogglingFollow = false
        }
    }

    // MARK: - UP 主动态分页

    @ViewBuilder
    private var dynamicSection: some View {
        if isLoadingDynamics && dynamicItems.isEmpty {
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.vertical, 40)
        } else if let dynamicError, dynamicItems.isEmpty {
            LoadErrorView(message: dynamicError) {
                await loadDynamics()
            }
        } else if dynamicItems.isEmpty {
            BiliContentUnavailable(title: "TA 还没有发布动态", systemImage: "text.bubble", message: nil, actionTitle: nil, action: nil)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 40)
        } else {
            LazyVStack(spacing: 12) {
                ForEach(dynamicItems) { item in
                    DynamicCardView(item: item)
                }
            }
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity)

            LoadMoreFooter(isBusy: isLoadingMoreDynamics, hasMore: hasMoreDynamics, failed: false) {
                await loadMoreDynamics()
            }
        }
    }

    private func refreshCurrentTab() async {
        if selectedTab == .videos {
            async let info: Void = loadInfo()
            async let vids: Void = loadVideos(isRefresh: true)
            _ = await (info, vids)
        } else {
            await loadDynamics(isRefresh: true)
        }
    }

    private func loadDynamics(isRefresh: Bool = false) async {
        guard isRefresh || !isLoadingDynamics else { return }
        dynamicLoadToken &+= 1
        let token = dynamicLoadToken
        let hadItems = !dynamicItems.isEmpty
        if !isRefresh || !hadItems {
            isLoadingDynamics = true
        }
        isLoadingMoreDynamics = false
        hasLoadedDynamics = true
        dynamicError = nil
        do {
            let data = try await DynamicService().feed(hostMid: mid)
            guard token == dynamicLoadToken else { return }
            dynamicItems = data.items
            BiliImages.prefetchDynamic(data.items)
            dynamicOffset = data.offset
            hasMoreDynamics = data.hasMore ?? false
            if isRefresh && !data.items.isEmpty {
                RefreshHaptics.succeeded()
            }
        } catch {
            guard token == dynamicLoadToken else { return }
            dynamicError = error.localizedDescription
            if isRefresh && hadItems {
                refreshNotice = .failed(error)
            }
        }
        if token == dynamicLoadToken {
            isLoadingDynamics = false
        }
    }

    private func loadMoreDynamics() async {
        guard !isLoadingMoreDynamics, let dynamicOffset, hasMoreDynamics, !dynamicItems.isEmpty else { return }
        isLoadingMoreDynamics = true
        let token = dynamicLoadToken
        do {
            let data = try await DynamicService().feed(offset: dynamicOffset, hostMid: mid)
            guard token == dynamicLoadToken else { return }
            let fresh = dynamicItems.appendUnique(data.items)
            BiliImages.prefetchDynamic(fresh)
            self.dynamicOffset = data.offset
            hasMoreDynamics = (data.hasMore ?? false) && !fresh.isEmpty
        } catch {
            // 翻页失败静默保留现有列表
        }
        if token == dynamicLoadToken {
            isLoadingMoreDynamics = false
        }
    }
}

/// 仅在独立整页模式应用 `contentWidth()`；嵌入右侧检视器时让内容贴合检视器自身宽度。
private struct ProfileContentWidthModifier: ViewModifier {
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.contentWidth()
        } else {
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
