import SwiftUI

struct SearchView: View {
    /// 路由带来的初始搜索词（标签跳转、macOS 侧边栏搜索提交都会带词进来）。
    let query: String
    /// 已提交的搜索词：iOS 的页内输入框改的就是它；macOS 没有页内输入框，
    /// 初始值等于路由词，行为与改动前一致。
    @State private var submitted: String
    @State private var input: String
    #if os(iOS)
    @State private var suggestions: [String] = []
    @State private var suggestTask: Task<Void, Never>?
    #endif

    init(query: String) {
        self.query = query
        _submitted = State(initialValue: query)
        _input = State(initialValue: query)
    }

    /// 所在标签是否可见（见 `\.isTabVisible`）：隐藏页不声明工具栏条目，
    /// 否则 keep-alive 下会合并进当前窗口（多出刷新按钮）。
    @Environment(\.isTabVisible) private var isTabVisible
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @AppStorage("videoDisplayMode") private var displayMode = VideoDisplayMode.card
    @State private var category: SearchCategory = .video
    @State private var durationFilter: DurationFilter = .all
    @State private var hotWords: [HotSearchWord] = []
    @State private var results: [SearchVideo] = []
    @State private var userResults: [SearchUpUser] = []
    @State private var liveResults: [SearchLiveRoom] = []
    @State private var page = 0
    /// 结果总数：接口没给（App 端端点）时为 nil，界面就不显示假的「0 个视频」。
    @State private var numResults: Int?
    @State private var hasMore = true
    @State private var isLoading = false
    @State private var isLoadingMore = false
    /// 上一次翻页是否失败（失败时底部显示可点重试行）
    @State private var loadMoreFailed = false
    @State private var errorMessage: String?
    @State private var refreshNotice: RefreshNotice?
    @State private var order: SearchOrder = .totalrank
    /// 上一次真正搜过的词：同词重入不重搜（见 `.task(id: submitted)` 的守卫）。
    @State private var lastSearched: String?
    /// 被限流时的自动重试时间：界面倒计时到点后自己补一次搜索。
    @State private var autoRetryAt: Date?
    /// 最近搜索（空词进入本页时呈现，见 `recentArea`）：每次增删后回读 `RecentSearchStore`。
    @State private var recent = RecentSearchStore.all
    /// 删除态（右上角「删除」进入）：每条胶囊尾部显示 x、旁边弹出「全部清空」，
    /// 与「我的」页编辑态同款交互。列表清空后自动退出。
    @State private var isDeleting = false

    enum SearchCategory: Int, CaseIterable, Identifiable {
        case video = 0
        case user = 1
        case live = 2

        var id: Int { rawValue }
        var title: String {
            switch self {
            case .video: return "视频"
            case .user: return "UP 主"
            case .live: return "直播"
            }
        }
    }

    enum DurationFilter: Int, CaseIterable, Identifiable {
        case all = 0
        case under10 = 1
        case tenTo30 = 2
        case thirtyTo60 = 3
        case over60 = 4

        var id: Int { rawValue }
        var title: String {
            switch self {
            case .all: return "全部时长"
            case .under10: return "10分钟以下"
            case .tenTo30: return "10-30分钟"
            case .thirtyTo60: return "30-60分钟"
            case .over60: return "60分钟以上"
            }
        }
    }

    enum SearchOrder: String, CaseIterable, Identifiable {
        case totalrank = "综合排序"
        case click = "最多播放"
        case pubdate = "最新发布"
        case dm = "最多弹幕"
        case stow = "最多收藏"
        case scores = "最多评论"

        var id: String { rawValue }

        var apiValue: String {
            switch self {
            case .totalrank: return "totalrank"
            case .click: return "click"
            case .pubdate: return "pubdate"
            case .dm: return "dm"
            case .stow: return "stow"
            case .scores: return "scores"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !submitted.isEmpty {
                header
                Divider()
            }
            resultArea
                .refreshNoticeOverlay($refreshNotice)
        }
        #if os(iOS)
        .navigationTitle("搜索")
        .modifier(SearchSuggestionsModifier(input: $input, suggestions: suggestions))
        .onSubmit(of: .search) { submitInput() }
        .biliOnChange(of: input) { oldValue, newValue in
            suggestTask?.cancel()
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                searchToken &+= 1
                isLoading = false
                isLoadingMore = false
                suggestions = []
                if !submitted.isEmpty {
                    submitted = ""
                    lastSearched = nil
                }
                return
            }
            // 仅在点击搜索建议（一次性跳变 ≥2 字符）时自动提交，避免逐字输入刚好命中前缀就被强行打断
            let previous = oldValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if suggestions.contains(trimmed) && (trimmed.count >= previous.count + 2 || trimmed != previous && !trimmed.hasPrefix(previous)) {
                submitInput()
                return
            }
            suggestTask = Task {
                await Task.biliSleep(milliseconds: 250)
                guard !Task.isCancelled else { return }
                let words = await SearchSuggestService().suggest(term: trimmed)
                guard !Task.isCancelled else { return }
                suggestions = words
            }
        }
        #endif
        #if os(macOS)
        // 独立刷新按钮只留 macOS；iOS 用下拉刷新（见 RecommendView 同处说明）
        .toolbar {
            if isTabVisible {
                ToolbarItem {
                    Button {
                        Task { await search(reset: true) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("刷新")
                }
            }
        }
        .navigationTitle("搜索")
        #endif
        .task {
            guard hotWords.isEmpty else { return }
            hotWords = await SearchService().hotKeywords()
        }
        .task(id: submitted) {
            guard !submitted.isEmpty else { return }
            if lastSearched == submitted, !currentResultsEmpty { return }
            lastSearched = submitted
            RecentSearchStore.add(submitted)
            recent = RecentSearchStore.all
            await search(reset: true)
        }
        .biliOnChange(of: query) { _, newValue in
            // 路由带新词进来（如标签点击、再次带词推入同一页）：同步页内状态，
            // 上面的 task(id:) 接着搜。同一目的地复用 @State 时 init 不会重跑，
            // 这条 onChange 是唯一的同步点。
            guard newValue != submitted else { return }
            submitted = newValue
            input = newValue
        }
    }

    #if os(iOS)
    /// 提交搜索词：空词不动；与当前词相同不重复搜；不同则替换 submitted 触发 task(id:)。
    private func submitInput() {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != submitted else { return }
        submitted = trimmed
    }
    #endif

    /// 最近搜索（空词进入本页时呈现）：
    /// - 换行胶囊流，不再是一行一条的列表；
    /// - 常态胶囊没有删除按钮；右上角「删除」进入删除态后每条胶囊尾部出现 x，
    ///   同时旁边弹出「全部清空」一次清掉全部（与「我的」页编辑态同款交互）；
    /// - 非删除态点一条直接以该词搜索，删除态下点 x 删这一条、点词无操作。
    /// 一条记录都没有时，退回原先那句空态提示。
    private var recentArea: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if !recent.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 12) {
                            Text("最近搜索")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                            if isDeleting {
                                Button("全部清空") {
                                    RecentSearchStore.clear()
                                    withAnimation(.biliSnappy(duration: 0.2)) {
                                        recent = []
                                        isDeleting = false
                                    }
                                }
                                .font(.subheadline)
                                .foregroundStyle(.red)
                                .transition(.opacity.combined(with: .move(edge: .trailing)))
                            }
                            Button(isDeleting ? "完成" : "删除") {
                                withAnimation(.biliSnappy(duration: 0.2)) { isDeleting.toggle() }
                            }
                            .font(.subheadline)
                            .foregroundStyle(isDeleting ? Color.accentColor : Color.secondary)
                        }
                        .padding(.horizontal, 16)
                        .frame(height: 44)

                        FlowLayout(spacing: 8) {
                            ForEach(recent, id: \.self) { term in
                                recentChip(term)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 4)
                        .padding(.bottom, 8)
                    }
                }

                if !hotWords.isEmpty {
                    hotSearchSection
                } else if recent.isEmpty {
                    EmptyStateView(title: emptyHint,
                                   systemImage: "magnifyingglass")
                        .frame(maxWidth: .infinity, minHeight: 240)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 24)
        }
        .biliScrollDismissesKeyboard()
    }

    private var hotSearchSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "flame.fill")
                    .font(.subheadline)
                    .foregroundStyle(.orange)
                Text("B 站热搜")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)

            let hotColumns: [GridItem] = horizontalSizeClass == .compact
                ? [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]
                : [GridItem(.adaptive(minimum: 260), spacing: 12)]
            LazyVGrid(columns: hotColumns, spacing: 10) {
                ForEach(Array(hotWords.enumerated()), id: \.element.id) { index, item in
                    Button {
                        searchRecent(item.keyword)
                    } label: {
                        HStack(spacing: 8) {
                            Text("\(index + 1)")
                                .font(.caption.weight(.bold))
                                .monospacedDigit()
                                .foregroundStyle(index < 3 ? Color.orange : Color.secondary)
                                .frame(width: 18, alignment: .center)
                            Text(item.displayTitle)
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(Color.primary.opacity(0.05),
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    /// 一条最近搜索的胶囊：常态点按搜索；删除态点按整颗胶囊即可删除（扩大热区 ≥44pt）。
    private func recentChip(_ term: String) -> some View {
        Button {
            if isDeleting {
                removeRecent(term)
            } else {
                searchRecent(term)
            }
        } label: {
            HStack(spacing: 6) {
                Text(term)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if isDeleting {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                        .background(Circle().fill(Color.gray.opacity(0.28)))
                        .transition(.opacity)
                }
            }
            .padding(.horizontal, isDeleting ? 10 : 12)
            .padding(.vertical, 8)
            .frame(minWidth: 44, minHeight: 36)
            .background(Capsule().fill(Color.gray.opacity(0.12)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isDeleting ? "删除搜索记录 \(term)" : "搜索 \(term)")
    }

    /// 点一条最近搜索：填进输入框并直接搜（`submitted` 变化触发 `.task(id:)`）。
    private func searchRecent(_ term: String) {
        input = term
        submitted = term
    }

    /// 删掉一条最近搜索。删到一条不剩时自动退出删除态（标题行都要没了）。
    private func removeRecent(_ term: String) {
        RecentSearchStore.remove(term)
        withAnimation(.biliSnappy(duration: 0.2)) {
            recent = RecentSearchStore.all
            if recent.isEmpty { isDeleting = false }
        }
    }

    private var currentResultsEmpty: Bool {
        switch category {
        case .video: return results.isEmpty
        case .user: return userResults.isEmpty
        case .live: return liveResults.isEmpty
        }
    }

    private var header: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                Picker("搜索分类", selection: $category) {
                    ForEach(SearchCategory.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 240)
                #if os(iOS)
                .biliSensoryFeedback(.selection, trigger: category)
                #endif
                .biliOnChange(of: category) { _, _ in
                    Task { await search(reset: true) }
                }

                Spacer(minLength: 4)

                if category == .video {
                    Menu {
                        ForEach(SearchOrder.allCases) { item in
                            Button {
                                guard order != item else { return }
                                order = item
                                Task { await search(reset: true) }
                            } label: {
                                if item == order {
                                    Label(item.rawValue, systemImage: "checkmark")
                                } else {
                                    Text(item.rawValue)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(order.rawValue)
                                .font(.caption.weight(.medium))
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 9))
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.primary.opacity(0.06), in: Capsule(style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .fixedSize()

                    Menu {
                        ForEach(DurationFilter.allCases) { item in
                            Button {
                                guard durationFilter != item else { return }
                                durationFilter = item
                                Task { await search(reset: true) }
                            } label: {
                                if item == durationFilter {
                                    Label(item.title, systemImage: "checkmark")
                                } else {
                                    Text(item.title)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(durationFilter == .all ? "时长" : durationFilter.title)
                                .font(.caption.weight(.medium))
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 9))
                        }
                        .foregroundStyle(durationFilter == .all ? Color.secondary : Color.accentColor)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            durationFilter == .all ? Color.primary.opacity(0.06) : Color.accentColor.opacity(0.14),
                            in: Capsule(style: .continuous)
                        )
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                }
            }
        }
        #if os(iOS)
        .padding(.horizontal, 16)
        #else
        .padding(.horizontal, 20)
        #endif
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var resultArea: some View {
        if submitted.isEmpty {
            recentArea
        } else if isLoading && currentResultsEmpty {
            ScrollView {
                VideoFeedSkeleton(mode: displayMode)
                    #if os(iOS)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    #else
                    .padding(20)
                    #endif
            }
            .biliScrollDisabled(true)
            .biliHideScrollIndicators()
        } else if let errorMessage, currentResultsEmpty {
            VStack(spacing: 14) {
                LoadErrorView(message: errorMessage) {
                    await search(reset: true)
                }
                if let at = autoRetryAt, at.timeIntervalSinceNow > 0 {
                    Text("已暂停自动重试，\(Int(at.timeIntervalSinceNow.rounded())) 秒后继续")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { now in
                guard let at = autoRetryAt, now >= at else { return }
                autoRetryAt = nil
                Task { await search(reset: true) }
            }
        } else if currentResultsEmpty {
            EmptyStateView(title: "没有找到相关\(category.title)",
                           systemImage: "magnifyingglass")
                .frame(maxWidth: .infinity, minHeight: 200)
        } else {
            BiliRefreshableScrollView {
                await search(reset: true, keepingResults: true)
            } content: {
                VStack(spacing: 0) {
                    switch category {
                    case .video:
                        videoResultsGrid
                    case .user:
                        userResultsList
                    case .live:
                        liveResultsList
                    }

                    if !currentResultsEmpty {
                        LoadMoreFooter(isBusy: isLoadingMore, hasMore: hasMore, failed: loadMoreFailed) {
                            await search(reset: false)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                #if os(iOS)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                #else
                .padding(20)
                #endif
            }
            .biliScrollDismissesKeyboard()
            .autoLoadMore {
                await search(reset: false)
            }
        }
    }

    private var videoResultsGrid: some View {
        VideoFeedLayout(mode: displayMode, usesHomeCustomColumns: true) {
            ForEach(results) { video in
                if let bvid = video.bvid, !bvid.isEmpty {
                    BiliLink(value: bvid) {
                        VideoCardView(
                            bvid: bvid,
                            title: video.cleanTitle,
                            pic: video.pic ?? "",
                            duration: Formatters.seconds(fromDurationText: video.duration),
                            ownerName: video.author ?? "未知UP主",
                            viewCount: video.play ?? 0,
                            badgeText: nil
                        )
                        .equatable()
                    }
                    .buttonStyle(.plain)
                    .videoHeroSource(bvid)
                    .videoContextMenu(bvid: bvid,
                                      aid: video.aid,
                                      title: video.cleanTitle,
                                      upName: video.author)
                }
            }
        } rowContent: {
            ForEach(results) { video in
                if let bvid = video.bvid, !bvid.isEmpty {
                    BiliLink(value: bvid) {
                        row(video)
                    }
                    .buttonStyle(.plain)
                    .videoHeroSource(bvid)
                    .videoContextMenu(bvid: bvid,
                                      aid: video.aid,
                                      title: video.cleanTitle,
                                      upName: video.author)
                }
            }
        }
    }

    private var userResultsList: some View {
        LazyVStack(spacing: 10) {
            ForEach(userResults) { user in
                BiliLink(value: UpRoute(mid: user.mid)) {
                    HStack(spacing: 12) {
                        RemoteImage(url: Formatters.https(user.avatarURL), variant: .avatar)
                            .frame(width: 48, height: 48)
                            .clipShape(Circle())

                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(user.uname)
                                    .font(.callout.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                if user.isLive == 1 {
                                    Text("直播中")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.red.opacity(0.9), in: Capsule(style: .continuous))
                                }
                            }
                            HStack(spacing: 10) {
                                if let fans = user.fans {
                                    Text("粉丝 \(Formatters.count(fans))")
                                }
                                if let videos = user.videos {
                                    Text("投稿 \(Formatters.count(videos))")
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)

                            if let sign = user.usign, !sign.isEmpty {
                                Text(sign)
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(12)
                    .background(Color.primary.opacity(0.05),
                                in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var liveResultsList: some View {
        LazyVStack(spacing: 12) {
            ForEach(liveResults) { room in
                BiliLink(value: LiveRoute(roomId: room.roomid,
                                          uname: room.uname,
                                          title: room.displayTitle,
                                          cover: room.displayCover)) {
                    MediaListRow(
                        coverURL: room.displayCover,
                        title: room.displayTitle,
                        line2: room.uname ?? "未知主播",
                        line3: [room.cateName, room.online.map { "\($0 > 0 ? "\(Formatters.count($0)) 人气" : "")" }]
                            .compactMap { $0 }
                            .filter { !$0.isEmpty }
                            .joined(separator: " · "),
                        durationText: room.liveStatus == 1 ? "直播中" : nil
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func row(_ video: SearchVideo) -> some View {
        MediaListRow(
            coverURL: video.pic ?? "",
            title: video.cleanTitle,
            line2: "\(video.author ?? "未知UP主") · \(video.typename ?? "")",
            line3: "播放 \(Formatters.count(video.play ?? 0)) · 弹幕 \(Formatters.count(video.videoReview ?? 0)) · 收藏 \(Formatters.count(video.favorites ?? 0)) · \(Formatters.timeAgo(video.pubdate ?? 0))",
            durationText: video.duration
        )
    }

    /// 空词提示：iOS 输入框就在本页顶部，macOS 靠侧边栏搜索框。
    private var emptyHint: String {
        #if os(iOS)
        return "在上方输入关键词搜索视频"
        #else
        return "在左上角搜索框输入关键词"
        #endif
    }

    @State private var searchToken = 0

    private func search(reset: Bool, keepingResults: Bool = false) async {
        let trimmed = submitted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let targetCategory = category
        let targetOrder = order
        let targetDuration = durationFilter
        let token: Int
        if reset {
            searchToken &+= 1
            token = searchToken
            page = 0
            if !keepingResults {
                switch targetCategory {
                case .video:
                    results = []
                    numResults = nil
                case .user:
                    userResults = []
                case .live:
                    liveResults = []
                }
            }
            hasMore = true
            loadMoreFailed = false
            errorMessage = nil
            isLoading = true
            isLoadingMore = false
        } else {
            guard !isLoading, !isLoadingMore, hasMore, !currentResultsEmpty else { return }
            token = searchToken
            isLoadingMore = true
            loadMoreFailed = false
        }

        do {
            let targetPage = reset ? 1 : page + 1
            switch targetCategory {
            case .video:
                let data = try await SearchService().videos(
                    keyword: trimmed,
                    page: targetPage,
                    order: targetOrder.apiValue,
                    duration: targetDuration.rawValue
                )
                guard token == searchToken, !Task.isCancelled else { return }
                var addedCount = 0
                if reset {
                    results = data.result
                    BiliImages.prefetch(data.result.map(\.pic), variant: .card)
                    page = 1
                    addedCount = results.count
                } else {
                    let fresh = results.appendUnique(data.result)
                    BiliImages.prefetch(fresh.map(\.pic), variant: .card)
                    page = targetPage
                    addedCount = fresh.count
                }
                autoRetryAt = nil
                numResults = data.numResults
                hasMore = addedCount > 0
                    && results.count < (numResults ?? Int.max)
                    && (data.numPages.map { $0 > targetPage } ?? true)

            case .user:
                let list = try await SearchService().users(keyword: trimmed, page: targetPage)
                guard token == searchToken, !Task.isCancelled else { return }
                let addedCount: Int
                if reset {
                    userResults = list
                    page = 1
                    addedCount = userResults.count
                } else {
                    let fresh = userResults.appendUnique(list)
                    page = targetPage
                    addedCount = fresh.count
                }
                autoRetryAt = nil
                hasMore = addedCount > 0 && !list.isEmpty

            case .live:
                let list = try await SearchService().liveRooms(keyword: trimmed, page: targetPage)
                guard token == searchToken, !Task.isCancelled else { return }
                let addedCount: Int
                if reset {
                    liveResults = list
                    page = 1
                    addedCount = liveResults.count
                } else {
                    let fresh = liveResults.appendUnique(list)
                    page = targetPage
                    addedCount = fresh.count
                }
                autoRetryAt = nil
                hasMore = addedCount > 0 && !list.isEmpty
            }
        } catch is CancellationError {
            if token == searchToken {
                isLoading = false
                isLoadingMore = false
            }
            return
        } catch {
            guard token == searchToken, !Task.isCancelled else { return }
            autoRetryAt = SearchService.rateLimitRetryAt
            if reset {
                errorMessage = error.localizedDescription
                if keepingResults && !currentResultsEmpty {
                    refreshNotice = .failed(error)
                }
            } else {
                loadMoreFailed = true
            }
        }
        guard token == searchToken else { return }
        isLoading = false
        isLoadingMore = false
    }
}

#if os(iOS)
private struct SearchSuggestionsModifier: ViewModifier {
    @Binding var input: String
    let suggestions: [String]

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content
                .searchable(text: $input, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索视频 / UP 主")
                .searchSuggestions {
                    ForEach(suggestions, id: \.self) { word in
                        Label(word, systemImage: "magnifyingglass")
                            .searchCompletion(word)
                    }
                }
        } else {
            content
                .searchable(text: $input, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索视频 / UP 主") {
                    ForEach(suggestions, id: \.self) { word in
                        Label(word, systemImage: "magnifyingglass")
                            .searchCompletion(word)
                    }
                }
        }
    }
}
#endif
