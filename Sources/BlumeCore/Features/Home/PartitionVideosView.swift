import SwiftUI

/// 分区热门榜页：全 17 个主分区聚合子分区 `newlist_rank`，严格按近 3 天 / 近 7 天 / 近 30 天
/// 播放量排序，彻底消除旧版停更及推荐流混入数月前旧视频的问题。
struct PartitionVideosView: View {
    let zone: BiliZone

    private enum RankWindow: Int, CaseIterable, Identifiable {
        case days3 = 3
        case days7 = 7
        case days30 = 30

        var id: Int { rawValue }
        var title: String {
            switch self {
            case .days3: return "近 3 天"
            case .days7: return "近 7 天"
            case .days30: return "近 30 天"
            }
        }
    }

    /// 所在标签是否可见（见 `\.isTabVisible`）：隐藏页不声明工具栏条目，
    /// 否则 keep-alive 下会合并进当前窗口（多出刷新按钮）。
    @Environment(\.isTabVisible) private var isTabVisible
    @AppStorage("videoDisplayMode") private var displayMode = VideoDisplayMode.card
    @AppStorage("partitionShowsPubTime") private var showsPubTime = true
    @State private var window: RankWindow = .days3
    @State private var videos: [PopularVideo] = []
    @State private var page = 1
    @State private var hasMore = true
    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var loadMoreFailed = false
    @State private var hasLoaded = false
    @State private var loadToken = 0
    @State private var errorMessage: String?
    @State private var refreshNotice: RefreshNotice?
    @State private var scrollResetToken = 0

    private var usableVideos: [PopularVideo] {
        videos.filter { !($0.bvid ?? "").isEmpty }
    }

    var body: some View {
        BiliRefreshableScrollView {
            await refresh()
        } content: {
            VStack(alignment: .leading, spacing: 14) {
                if zone.id != 0 {
                    HStack(spacing: 10) {
                        Picker("时间范围", selection: $window) {
                            ForEach(RankWindow.allCases) { item in
                                Text(item.title).tag(item)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(maxWidth: 300)

                        Spacer(minLength: 0)

                        Button {
                            withAnimation(.snappy(duration: 0.18)) {
                                showsPubTime.toggle()
                            }
                        } label: {
                            Label("发布时间", systemImage: showsPubTime ? "clock.fill" : "clock")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(showsPubTime ? Color.accentColor : Color.secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    showsPubTime ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.05),
                                    in: Capsule(style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)
                        .help(showsPubTime ? "隐藏相对发布时间" : "显示相对发布时间")
                        .accessibilityLabel(showsPubTime ? "隐藏相对发布时间" : "显示相对发布时间")
                    }
                }

                // 与其余列表页同一套判据：只有「正在加载/出错且手上没内容」才换掉列表，
                // 否则下拉刷新会把已有内容整页吃掉、刷新失败还会覆盖成错误页。
                if isLoading && videos.isEmpty {
                    VideoFeedSkeleton(mode: displayMode)
                } else if let errorMessage, videos.isEmpty {
                    LoadErrorView(message: errorMessage) {
                        await load()
                    }
                } else if usableVideos.isEmpty {
                    EmptyStateView(title: "该时间范围内暂无热门视频", systemImage: "chart.bar")
                        .frame(maxWidth: .infinity, minHeight: 160)
                } else {
                    VideoFeedLayout(mode: displayMode, usesHomeCustomColumns: true) {
                        ForEach(Array(usableVideos.enumerated()), id: \.element.id) { index, video in
                            BiliLink(value: video.bvid ?? "") {
                                VideoCardView(
                                    bvid: video.bvid ?? "",
                                    title: video.title ?? "未知标题",
                                    pic: video.pic ?? "",
                                    duration: video.duration ?? 0,
                                    ownerName: video.owner?.name ?? "",
                                    viewCount: video.stat?.view ?? 0,
                                    rank: index + 1,
                                    relativeTime: relativeTimeText(video.pubdate)
                                )
                                .equatable()
                            }
                            .buttonStyle(.plain)
                            .videoHeroSource(video.bvid ?? "")
                            .videoContextMenu(bvid: video.bvid ?? "",
                                              aid: video.aid,
                                              title: video.title,
                                              upMid: video.owner?.mid,
                                              upName: video.owner?.name)
                        }
                    } rowContent: {
                        ForEach(Array(usableVideos.enumerated()), id: \.element.id) { index, video in
                            BiliLink(value: video.bvid ?? "") {
                                MediaListRow(
                                    coverURL: video.pic ?? "",
                                    title: video.title ?? "未知标题",
                                    line2: "#\(index + 1) \(video.owner?.name ?? "未知UP主")",
                                    line3: listMetaLine(video),
                                    durationText: Formatters.duration(video.duration ?? 0)
                                )
                            }
                            .buttonStyle(.plain)
                            .videoHeroSource(video.bvid ?? "")
                            .videoContextMenu(bvid: video.bvid ?? "",
                                              aid: video.aid,
                                              title: video.title,
                                              upMid: video.owner?.mid,
                                              upName: video.owner?.name)
                        }
                    }

                    if !usableVideos.isEmpty && (hasMore || loadMoreFailed) {
                        LoadMoreFooter(isBusy: isLoadingMore, hasMore: hasMore, failed: loadMoreFailed) {
                            await loadMore()
                        }
                    }
                }
            }
            #if os(iOS)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            #else
            .padding(20)
            #endif
            .nativeScrollAnchor(key: "partition.\(zone.id).\(window.rawValue)",
                                isContentReady: !videos.isEmpty,
                                resetToken: scrollResetToken)
        }
        #if os(macOS)
        // 独立刷新按钮只留 macOS；iOS 用下拉刷新（见 RecommendView 同处说明）
        .toolbar {
            if isTabVisible {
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
        .navigationTitle("\(zone.name) 热门榜")
        // iOS 15 默认会按大标题排版，标题区吃掉近百 pt；压成 inline
        .modifier(InlineNavTitle())
        .autoLoadMore { await loadMore() }
        .refreshNoticeOverlay($refreshNotice)
        .biliOnChange(of: window) { _, _ in
            videos = []
            page = 1
            hasMore = true
            scrollResetToken &+= 1
            Task { await load(force: true) }
        }
        .task {
            guard !hasLoaded else { return }
            await load()
        }
    }

    private func refresh() async {
        hasLoaded = true
        loadToken &+= 1
        let token = loadToken
        let hadItems = !videos.isEmpty
        let targetDays = window.rawValue
        isLoading = !hadItems
        isLoadingMore = false
        loadMoreFailed = false
        errorMessage = nil
        do {
            let result = try await HomeService().partitionVideos(rid: zone.id,
                                                                 days: targetDays,
                                                                 page: 1,
                                                                 pageSize: 20)
            guard token == loadToken else { return }
            if !result.list.isEmpty || !hadItems {
                videos = result.list
                BiliImages.prefetch(result.list.map(\.pic), variant: .card)
                page = 1
                hasMore = result.hasMore
                scrollResetToken &+= 1
                if !result.list.isEmpty {
                    RefreshHaptics.succeeded()
                }
            } else {
                refreshNotice = .info("暂时没有新内容")
            }
        } catch {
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
        hasLoaded = true
        isLoading = true
        isLoadingMore = false
        loadMoreFailed = false
        errorMessage = nil
        loadToken &+= 1
        let token = loadToken
        let targetDays = window.rawValue
        do {
            let result = try await HomeService().partitionVideos(rid: zone.id,
                                                                 days: targetDays,
                                                                 page: 1,
                                                                 pageSize: 20)
            guard token == loadToken else { return }
            videos = result.list
            BiliImages.prefetch(result.list.map(\.pic), variant: .card)
            page = 1
            hasMore = result.hasMore
        } catch {
            guard token == loadToken else { return }
            errorMessage = error.localizedDescription
        }
        if token == loadToken {
            isLoading = false
        }
    }

    private func loadMore() async {
        guard !isLoadingMore, hasMore, !videos.isEmpty else { return }
        isLoadingMore = true
        loadMoreFailed = false
        let token = loadToken
        let nextPage = page + 1
        let targetDays = window.rawValue
        do {
            let result = try await HomeService().partitionVideos(rid: zone.id,
                                                                 days: targetDays,
                                                                 page: nextPage,
                                                                 pageSize: 20)
            guard token == loadToken else { return }
            let fresh = videos.appendUnique(result.list)
            BiliImages.prefetch(fresh.map(\.pic), variant: .card)
            page = nextPage
            hasMore = result.hasMore && !fresh.isEmpty
        } catch {
            if token == loadToken { loadMoreFailed = true }
        }
        if token == loadToken {
            isLoadingMore = false
        }
    }

    private func relativeTimeText(_ pubdate: Int?) -> String? {
        guard showsPubTime, let pubdate, pubdate > 0 else { return nil }
        return Formatters.timeAgo(pubdate)
    }

    private func listMetaLine(_ video: PopularVideo) -> String {
        let playText = "播放 \(Formatters.count(video.stat?.view ?? 0))"
        if let rel = relativeTimeText(video.pubdate) {
            return "\(playText) · \(rel)"
        }
        return playText
    }
}
