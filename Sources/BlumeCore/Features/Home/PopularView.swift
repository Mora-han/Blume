import SwiftUI

/// 热门页：按排行顺序的卡片流，封面右上角标记序号
struct PopularView: View {
    /// 所在标签是否可见（见 `\.isTabVisible`）：隐藏页不声明工具栏条目，
    /// 否则 keep-alive 下会合并进当前窗口（多出刷新按钮）。
    @Environment(\.isTabVisible) private var isTabVisible
    @AppStorage("videoDisplayMode") private var displayMode = VideoDisplayMode.card
    @State private var videos: [PopularVideo] = []
    @State private var page = 0
    @State private var hasMore = true
    @State private var isLoading = false
    @State private var isLoadingMore = false
    /// 上一次翻页是否失败（失败时底部显示可点重试行）
    @State private var loadMoreFailed = false
    @State private var loadToken = 0
    @State private var errorMessage: String?
    @State private var refreshNotice: RefreshNotice?
    @State private var hasLoaded = false
    @State private var scrollResetToken = 0

    private var usableVideos: [PopularVideo] {
        videos.filter { !($0.bvid ?? "").isEmpty }
    }

    var body: some View {
        BiliRefreshableScrollView {
            await refresh()
        } content: {
            VStack(alignment: .leading, spacing: 14) {
                if isLoading && videos.isEmpty {
                    VideoFeedSkeleton(mode: displayMode)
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
                                    rank: index + 1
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

                    if !usableVideos.isEmpty {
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
            .nativeScrollAnchor(key: "popular",
                                isContentReady: !videos.isEmpty,
                                resetToken: scrollResetToken)
        }
        #if os(macOS)
        // iOS 上嵌在「首页」分段容器里，标题由容器统一给（见 RecommendView 说明）
        .navigationTitle("热门")
        #endif
        .autoLoadMore { await loadMore() }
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
        .overlay {
            if !isLoading, let errorMessage, videos.isEmpty {
                LoadErrorView(message: errorMessage) {
                    await load()
                }
            }
        }
        .refreshNoticeOverlay($refreshNotice)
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
        isLoading = !hadItems
        isLoadingMore = false
        loadMoreFailed = false
        errorMessage = nil
        do {
            let data = try await HomeService().popular(page: 1, pageSize: 20)
            guard token == loadToken else { return }
            videos = data.list
            BiliImages.prefetch(data.list.map(\.pic), variant: .card)
            page = 1
            hasMore = !(data.noMore ?? false)
            scrollResetToken &+= 1
            if !data.list.isEmpty {
                RefreshHaptics.succeeded()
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
            let data = try await HomeService().popular(page: 1, pageSize: 20)
            guard token == loadToken else { return }
            videos = data.list
            BiliImages.prefetch(data.list.map(\.pic), variant: .card)
            page = 1
            hasMore = !(data.noMore ?? false)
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
        do {
            let data = try await HomeService().popular(page: page + 1, pageSize: 20)
            guard token == loadToken else { return }
            let fresh = videos.appendUnique(data.list)
            BiliImages.prefetch(fresh.map(\.pic), variant: .card)
            page += 1
            hasMore = !(data.noMore ?? false) && !fresh.isEmpty
        } catch {
            if token == loadToken { loadMoreFailed = true }
        }
        if token == loadToken {
            isLoadingMore = false
        }
    }
}
