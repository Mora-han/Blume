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
    @AppStorage("videoDisplayMode") private var displayMode = VideoDisplayMode.card
    @State private var results: [SearchVideo] = []
    @State private var page = 0
    /// 结果总数：接口没给（App 端端点）时为 nil，界面就不显示假的「0 个视频」。
    @State private var numResults: Int?
    @State private var hasMore = true
    @State private var isLoading = false
    @State private var isLoadingMore = false
    /// 上一次翻页是否失败（失败时底部显示可点重试行）
    @State private var loadMoreFailed = false
    @State private var errorMessage: String?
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
                .feedRefreshable {
                    await search(reset: true, keepingResults: true)
                }
        }
        #if os(iOS)
        .navigationTitle("搜索")
        .searchable(text: $input, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索视频 / UP 主")
        .onSubmit(of: .search) { submitInput() }
        .searchSuggestions {
            ForEach(suggestions, id: \.self) { word in
                Label(word, systemImage: "magnifyingglass")
                    .searchCompletion(word)
            }
        }
        .onChange(of: input) { _, newValue in
            suggestTask?.cancel()
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                suggestions = []
                if !submitted.isEmpty {
                    submitted = ""
                    lastSearched = nil
                }
                return
            }
            if suggestions.contains(trimmed) {
                submitInput()
                return
            }
            suggestTask = Task {
                try? await Task.sleep(for: .milliseconds(250))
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
        .task(id: submitted) {
            guard !submitted.isEmpty else { return }
            // 页面重新出现（标签切回、被盖住再回来）时 task 会重跑：同一词已有
            // 结果就不再重搜，没手动刷新前保留现有结果；失败后（结果为空）重进
            // 照常再试一次，换词则由 id 变化触发、不受影响。
            if lastSearched == submitted, !results.isEmpty { return }
            lastSearched = submitted
            // 记进最近搜索（去重 + 置顶）；只在真正发起搜索时记一次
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
            VStack(alignment: .leading, spacing: 0) {
                if recent.isEmpty {
                    EmptyStateView(title: emptyHint,
                                   systemImage: "magnifyingglass")
                        .frame(maxWidth: .infinity, minHeight: 240)
                } else {
                    HStack(spacing: 12) {
                        Text("最近搜索")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        // 删除态下「全部清空」挨着按钮弹出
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
                        // 「我的」编辑态同款：进入删除态后按钮变「完成」供退出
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
                    .padding(.bottom, 16)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .biliScrollDismissesKeyboard()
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
        #if os(iOS)
        .sensoryFeedback(.impact(weight: .light), trigger: recent)
        #endif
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

    private var header: some View {
        HStack(spacing: 12) {
            Text(submitted)
                .font(.headline)
                .lineLimit(1)
            if let numResults {
                Text("找到 \(Formatters.count(numResults)) 个视频")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("搜索结果")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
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
        .padding(14)
        .frame(maxWidth: 760)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var resultArea: some View {
        if submitted.isEmpty {
            // 空词 → 最近搜索列表（没有记录时退回原先的空态提示）
            recentArea
        } else if isLoading && results.isEmpty {
            // 先用与结果区同宽同列的空白占位，避免「搜索中」白屏
            ScrollView {
                VideoFeedSkeleton(mode: displayMode)
                    .contentWidth()
                    .padding(20)
            }
            .biliScrollDisabled(true)
            .biliHideScrollIndicators()
        } else if let errorMessage, results.isEmpty {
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
        } else if results.isEmpty {
            EmptyStateView(title: "没有找到相关视频",
                           systemImage: "magnifyingglass")
                .frame(maxWidth: .infinity, minHeight: 200)
        } else {
            ScrollView {
                VStack(spacing: 0) {
                    VideoFeedLayout(mode: displayMode) {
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

                    if !results.isEmpty {
                        LoadMoreFooter(isBusy: isLoadingMore, hasMore: hasMore, failed: loadMoreFailed) {
                            await search(reset: false)
                        }
                    }
                }
                .contentWidth()
                #if os(iOS)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                #else
                .padding(20)
                #endif
            }
            // 与首页信息流完全一致（默认 threshold 2000）：滚动到离底部还有约两屏时
            // 就预取下一页，内容始终领着滚动走，基本看不到底部「加载中」。
            // 请求风暴的根因是 LoadMoreFooter 的 onAppear 自循环和「停在顶部就预取」，
            // 已由 autoLoadMore 的三道闸门（滚动过才触发 / 单飞 / 每次贴底最多 5 页）
            // 拦住，不再靠缩小阈值来防。
            .autoLoadMore {
                await search(reset: false)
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

    private func search(reset: Bool, keepingResults: Bool = false) async {
        let trimmed = submitted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if reset {
            guard !isLoading else { return }
            page = 0
            if !keepingResults {
                results = []
                numResults = nil
            }
            hasMore = true
            loadMoreFailed = false
            errorMessage = nil
            isLoading = true
        } else {
            guard !isLoadingMore, hasMore, !results.isEmpty else { return }
            isLoadingMore = true
            loadMoreFailed = false
        }

        do {
            let targetPage = reset ? 1 : page + 1
            let data = try await SearchService().videos(keyword: trimmed, page: targetPage, order: order.apiValue)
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
            // 本页没有新增内容时停止，避免无限重复请求；总数未知就只看「有没有新增」
            hasMore = addedCount > 0
                && results.count < (numResults ?? Int.max)
                && (data.numPages ?? 1) > targetPage
        } catch {
            autoRetryAt = SearchService.rateLimitRetryAt
            if reset {
                errorMessage = error.localizedDescription
            } else {
                loadMoreFailed = true
            }
        }
        isLoading = false
        isLoadingMore = false
        // 打字期间上一轮还在跑时，新词的那次调用会被上面的 isLoading 守卫跳过：
        // 等这轮结束对比一下当前词，不是同一个就补搜最新词，保证「最新输入必达」。
        if reset, submitted.trimmingCharacters(in: .whitespacesAndNewlines) != trimmed {
            await search(reset: true)
        }
    }
}
