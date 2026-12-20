import SwiftUI

/// 分区视频页：
/// - UGC 主分区接入新版 `region/feed/rcmd`（实时更新、下拉换一批、底部无限翻页）；
/// - 番剧 / 国创 / 纪录片接入 `newlist_rank` 聚合近 14 天播放榜（带排行序号）；
/// - 全站（rid=0）走 `ranking/v2`。
struct PartitionVideosView: View {
    let zone: BiliZone

    /// 所在标签是否可见（见 `\.isTabVisible`）：隐藏页不声明工具栏条目，
    /// 否则 keep-alive 下会合并进当前窗口（多出刷新按钮）。
    @Environment(\.isTabVisible) private var isTabVisible
    @AppStorage("videoDisplayMode") private var displayMode = VideoDisplayMode.card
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

    private var isRankedZone: Bool {
        BiliZones.isRanked(rid: zone.id)
    }

    private var usableVideos: [PopularVideo] {
        videos.filter { !($0.bvid ?? "").isEmpty }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // 与其余列表页同一套判据：只有「正在加载/出错且手上没内容」才换掉列表，
                // 否则下拉刷新会把已有内容整页吃掉、刷新失败还会覆盖成错误页。
                if isLoading && videos.isEmpty {
                    VideoFeedSkeleton(mode: displayMode)
                } else if let errorMessage, videos.isEmpty {
                    LoadErrorView(message: errorMessage) {
                        await load()
                    }
                } else if usableVideos.isEmpty {
                    EmptyStateView(title: isRankedZone ? "该分区暂无热门视频" : "该分区暂无推荐视频",
                                   systemImage: isRankedZone ? "chart.bar" : "play.rectangle")
                        .frame(maxWidth: .infinity, minHeight: 160)
                } else {
                    VideoFeedLayout(mode: displayMode, usesHomeCustomColumns: true) {
                        ForEach(usableVideos.indices, id: \.self) { index in
                            let video = usableVideos[index]
                            BiliLink(value: video.bvid ?? "") {
                                VideoCardView(
                                    bvid: video.bvid ?? "",
                                    title: video.title ?? "未知标题",
                                    pic: video.pic ?? "",
                                    duration: video.duration ?? 0,
                                    ownerName: video.owner?.name ?? "",
                                    viewCount: video.stat?.view ?? 0,
                                    rank: isRankedZone ? (index + 1) : nil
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
                        ForEach(usableVideos.indices, id: \.self) { index in
                            let video = usableVideos[index]
                            BiliLink(value: video.bvid ?? "") {
                                MediaListRow(
                                    coverURL: video.pic ?? "",
                                    title: video.title ?? "未知标题",
                                    line2: isRankedZone
                                        ? "#\(index + 1) \(video.owner?.name ?? "未知UP主")"
                                        : (video.owner?.name ?? "未知UP主"),
                                    line3: "播放 \(Formatters.count(video.stat?.view ?? 0))",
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
        .navigationTitle(isRankedZone ? "\(zone.name) 热门榜" : zone.name)
        // iOS 15 默认会按大标题排版，标题区吃掉近百 pt；压成 inline
        .modifier(InlineNavTitle())
        .autoLoadMore { await loadMore() }
        .feedRefreshable { await refresh() }
        .refreshNoticeOverlay($refreshNotice)
        .homeFeedPinchZoom(enabled: displayMode == .card)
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
        // 推荐流分区下拉刷新递增 display_id，每次都换全新一批内容；榜单分区重拉第 1 页最新榜
        let nextPage = isRankedZone ? 1 : (page + 1)
        isLoading = !hadItems
        isLoadingMore = false
        loadMoreFailed = false
        errorMessage = nil
        do {
            let result = try await HomeService().partitionVideos(rid: zone.id, page: nextPage, pageSize: 20)
            guard token == loadToken else { return }
            if !result.list.isEmpty || !hadItems {
                videos = result.list
                BiliImages.prefetch(result.list.map(\.pic), variant: .card)
                page = nextPage
                hasMore = result.hasMore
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

    private func load() async {
        // 单飞 + 「已尝试过」即置位（见直播页注释）
        guard !isLoading else { return }
        hasLoaded = true
        isLoading = true
        isLoadingMore = false
        loadMoreFailed = false
        errorMessage = nil
        loadToken &+= 1
        let token = loadToken
        do {
            let result = try await HomeService().partitionVideos(rid: zone.id, page: 1, pageSize: 20)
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
        do {
            let result = try await HomeService().partitionVideos(rid: zone.id, page: nextPage, pageSize: 20)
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
}
