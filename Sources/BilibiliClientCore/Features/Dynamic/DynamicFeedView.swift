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
    @State private var hasLoaded = false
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
            return items.filter { $0.modules.moduleDynamic?.major?.type != "MAJOR_TYPE_ARCHIVE" }
        }
    }

    /// 宽屏自适应瀑布流列数：充分利用 iPad / Mac 屏幕宽度，消除单列 780pt 的大片两侧留白。
    private var columnCount: Int {
        if horizontalSizeClass == .compact { return 1 }
        if containerWidth >= 1180 { return 3 }
        if containerWidth >= 740 { return 2 }
        return 1
    }

    var body: some View {
        feedContent
        .navigationTitle("动态")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        #if os(macOS)
        // 独立刷新按钮只留 macOS；iOS 用下拉刷新（见 RecommendView 同处说明）
        .toolbar {
            if isTabVisible {
                ToolbarItem {
                    Button {
                        Task { await load() }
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
                    await load()
                }
            }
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

    /// 动态内容列表（含顶部分类筛选、自适应多列瀑布流、下拉刷新与滚动自动加载）
    private var feedContent: some View {
        ScrollView {
            VStack(spacing: 14) {
                filterBar

                if isLoading && items.isEmpty {
                    // 首屏先铺与真实卡片同构的空白占位，接口返回后原地替换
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
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(0..<columnCount, id: \.self) { colIndex in
                            LazyVStack(spacing: 14) {
                                ForEach(columns[colIndex]) { item in
                                    DynamicCardView(item: item)
                                }
                            }
                            .frame(maxWidth: .infinity)
                        }
                    }
                } else {
                    LazyVStack(spacing: 12) {
                        ForEach(filteredItems) { item in
                            DynamicCardView(item: item)
                        }
                    }
                    .frame(maxWidth: 680)
                    .frame(maxWidth: .infinity)
                }

                if !items.isEmpty {
                    LoadMoreFooter(isBusy: isLoadingMore, hasMore: hasMore, failed: loadMoreFailed) {
                        await loadMore()
                    }
                }
            }
            .frame(maxWidth: 1440)
            .frame(maxWidth: .infinity)
            #if os(iOS)
            .padding(.horizontal, columnCount > 1 ? 20 : 16)
            .padding(.vertical, 12)
            #else
            .padding(20)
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
        .feedRefreshable { await load() }
        .autoLoadMore { await loadMore() }
    }

    private var filterBar: some View {
        HStack {
            Picker("动态筛选", selection: $filter) {
                ForEach(FeedFilter.allCases) { tab in
                    Text(tab.title).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 320)
            #if os(iOS)
            .sensoryFeedback(.selection, trigger: filter)
            #endif
        }
        .frame(maxWidth: .infinity)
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
        var weight = 96
        let descCount = item.modules.moduleDynamic?.desc?.text?.count
            ?? item.modules.moduleDynamic?.major?.opus?.summary?.text?.count
            ?? 0
        weight += min(descCount / 18, 5) * 20

        if let major = item.modules.moduleDynamic?.major {
            switch major.type {
            case "MAJOR_TYPE_ARCHIVE":
                weight += 108
            case "MAJOR_TYPE_DRAW":
                let count = major.draw?.items?.count ?? 0
                weight += count == 1 ? 190 : (count <= 3 ? 130 : 220)
            case "MAJOR_TYPE_OPUS":
                let count = major.opus?.pics?.count ?? 0
                if count > 0 {
                    weight += count == 1 ? 190 : (count <= 3 ? 130 : 220)
                }
            default:
                break
            }
        }
        if item.orig != nil {
            weight += 145
        }
        return weight
    }

    private func prepare() async {
        // 登录后补一次用户资料：动态卡片本身不依赖它，但「我的」页与顶栏头像要用。
        if session.loggedIn, session.user == nil {
            await session.refreshUser()
        }
        await load()
    }

    private func load() async {
        guard !isLoading else { return }
        // 「已尝试过」即置位（失败也算）：与其余信息流页同一套语义
        hasLoaded = true
        isLoading = true
        errorMessage = nil
        loadToken += 1
        let token = loadToken
        do {
            let data = try await DynamicService().feed()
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
        do {
            let data = try await DynamicService().feed(offset: offset)
            guard token == loadToken else {
                isLoadingMore = false
                return
            }
            let fresh = items.appendUnique(data.items)
            BiliImages.prefetchDynamic(fresh)
            self.offset = data.offset
            hasMore = (data.hasMore ?? false) && !fresh.isEmpty
        } catch {
            if token == loadToken { loadMoreFailed = true }
        }
        isLoadingMore = false
    }
}

/// 动态卡片：视频动态点击直接播放；图片/文字/图文/转发等其他动态点击进入详情页。
struct DynamicCardView: View {
    let item: DynamicItem

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            authorHeader

            if isVideoPost {
                cardBody
            } else {
                BiliLink(value: DynamicRoute(id: item.idStr)) {
                    cardBody
                }
                .buttonStyle(.plain)
            }

            Divider().opacity(0.35)

            footer
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        #if os(iOS)
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        #else
        .contentCard(cornerRadius: 16)
        #endif
    }

    /// 是否属于“视频投稿”动态（点击目标为播放视频）。
    private var isVideoPost: Bool {
        item.modules.moduleDynamic?.major?.type == "MAJOR_TYPE_ARCHIVE"
    }

    private var kindBadge: String? {
        if isVideoPost { return "视频" }
        if item.orig != nil { return "转发" }
        if let major = item.modules.moduleDynamic?.major,
           major.type == "MAJOR_TYPE_DRAW" || major.type == "MAJOR_TYPE_OPUS" {
            return "图文"
        }
        return nil
    }

    // MARK: - 头部

    private var authorHeader: some View {
        HStack(spacing: 10) {
            Group {
                if let mid = item.modules.moduleAuthor?.mid {
                    BiliLink(value: UpRoute(mid: mid)) {
                        RemoteImage(url: Formatters.https(item.modules.moduleAuthor?.face ?? ""), variant: .avatar)
                            .frame(width: 34, height: 34)
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                } else {
                    RemoteImage(url: Formatters.https(item.modules.moduleAuthor?.face ?? ""), variant: .avatar)
                        .frame(width: 34, height: 34)
                        .clipShape(Circle())
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(item.modules.moduleAuthor?.name ?? "未知用户")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                if let time = item.modules.moduleAuthor?.pubTime, !time.isEmpty {
                    Text(time)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            Spacer(minLength: 4)

            if let kindBadge {
                Text(kindBadge)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.06), in: Capsule(style: .continuous))
            }
        }
    }

    // MARK: - 正文

    private var cardBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let text = dynamicText, !text.isEmpty {
                RichText(text: text, font: .callout, lineSpacing: 3, selectable: false)
                    .lineLimit(5)
                    .fixedSize(horizontal: false, vertical: true)
            }

            majorContent

            if let orig = item.orig {
                DynamicQuoteView(origin: orig)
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
    private var majorContent: some View {
        if let major = item.modules.moduleDynamic?.major {
            switch major.type {
            case "MAJOR_TYPE_ARCHIVE":
                if let archive = major.archive {
                    DynamicArchiveRow(archive: archive)
                }
            case "MAJOR_TYPE_DRAW":
                if let draw = major.draw {
                    DynamicImageGridView(urls: draw.imageURLs)
                }
            case "MAJOR_TYPE_OPUS":
                if let opus = major.opus {
                    if !opus.picsURLs.isEmpty {
                        DynamicImageGridView(urls: opus.picsURLs)
                    }
                }
            default:
                EmptyView()
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 18) {
            DynamicLikeButton(dynamicID: item.idStr,
                              initialLiked: stat?.like?.status ?? false,
                              initialCount: stat?.like?.count ?? 0)
            Label(Formatters.count(stat?.comment?.count ?? 0), systemImage: "bubble.right")
            Label(Formatters.count(stat?.forward?.count ?? 0), systemImage: "arrowshape.turn.up.right")
            Spacer()
            if !isVideoPost {
                BiliLink(value: DynamicRoute(id: item.idStr)) {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("查看动态详情")
            }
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
        HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(Color.accentColor.opacity(0.45))
                .frame(width: 3)

            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    RemoteImage(url: Formatters.https(origin.modules?.moduleAuthor?.face ?? ""), variant: .avatar)
                        .frame(width: 20, height: 20)
                        .clipShape(Circle())
                    Text(origin.modules?.moduleAuthor?.name ?? "未知用户")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }

                if let text = quotedText, !text.isEmpty {
                    RichText(text: text, font: .subheadline, lineSpacing: 2, selectable: false)
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)
                }

                quotedContent
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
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
        } else if let draw = major?.draw {
            DynamicImageGridView(urls: draw.imageURLs, maxWidth: 240, maxPreviewCount: 3)
        } else if let opus = major?.opus {
            DynamicImageGridView(urls: opus.picsURLs, maxWidth: 240, maxPreviewCount: 3)
        }
    }
}

/// 视频动态的封面信息行：16:9 封面带右下角半透明时长胶囊，点击直接播放。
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
        HStack(spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                RemoteImage(url: Formatters.https(archive.cover ?? ""), variant: .card)
                    .frame(width: 148, height: 83)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                if let duration = archive.durationText, !duration.isEmpty {
                    Text(duration)
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .foregroundStyle(.white)
                        .padding(5)
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(archive.title ?? "")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if let desc = archive.desc, !desc.isEmpty {
                    Text(desc)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// 统一的动态图片网格（兼容带图 draw 与图文 opus.pics）：
/// 单图限高 16:10 横幅防霸屏，双图 4:3 并排，三图及以上 3 列网格且超 6 张显示 `+N` 角标。
struct DynamicImageGridView: View {
    let urls: [URL?]
    var maxWidth: CGFloat = .infinity
    var spacing: CGFloat = 6
    var cornerRadius: CGFloat = 10
    var maxPreviewCount: Int = 6

    private var validURLs: [URL] {
        urls.compactMap { $0 }
    }

    var body: some View {
        if validURLs.count == 1, let single = validURLs.first {
            DynamicImageTile(url: single, cornerRadius: cornerRadius, aspectRatio: 16 / 10)
                .frame(maxWidth: maxWidth, maxHeight: 240, alignment: .leading)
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

/// 动态点赞按钮：乐观更新，失败自动回滚。
struct DynamicLikeButton: View {
    let dynamicID: String
    let initialLiked: Bool
    let initialCount: Int

    @State private var liked: Bool
    @State private var count: Int
    @State private var isBusy = false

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
            HStack(spacing: 5) {
                Image(systemName: liked ? "heart.fill" : "heart")
                Text(Formatters.count(count))
            }
            .font(.caption)
            .foregroundStyle(liked ? Color.red : Color.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
        .help(liked ? "取消点赞" : "点赞")
        .accessibilityLabel(liked ? "取消点赞" : "点赞")
    }

    private func toggle() {
        guard !isBusy else { return }
        isBusy = true
        let target = !liked
        let delta = target ? 1 : -1
        liked = target
        count = max(0, count + delta)
        Task {
            defer { isBusy = false }
            do {
                try await DynamicService().like(dynamicID: dynamicID, liked: target)
            } catch {
                liked = !target
                count = max(0, count - delta)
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
