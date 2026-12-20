import SwiftUI

/// 推荐页（视频卡片流）
struct RecommendView: View {
    /// 所在标签是否可见（见 `\.isTabVisible`）：隐藏页不声明工具栏条目，
    /// 否则 keep-alive 下会合并进当前窗口（多出刷新 / 编辑按钮）。
    @Environment(\.isTabVisible) private var isTabVisible
    @AppStorage("videoDisplayMode") private var displayMode = VideoDisplayMode.card
    @State private var items: [RecommendItem] = []
    @State private var page = 0
    @State private var isLoading = false
    @State private var isLoadingMore = false
    /// 上一次翻页是否失败（失败时底部显示可点重试行）
    @State private var loadMoreFailed = false
    @State private var errorMessage: String?
    @State private var hasLoaded = false
    @State private var hasMore = true
    /// 推荐流刷新批次号（同步用于 `brush` 与 `fresh_idx` / `fresh_idx_1h`）：
    /// 每次刷新与翻页均递增，确保接口返回全新一批推荐。
    @State private var brush = 1
    /// 刷新代次：允许用户主动刷新直接打断冷启动/旧批次请求并丢弃过期响应。
    @State private var loadToken = 0

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                if isLoading && items.isEmpty {
                    // 首屏先用空白占位铺出卡片网格，接口返回后再原地替换成真实内容
                    VideoFeedSkeleton(mode: displayMode)
                } else {
                    VideoFeedLayout(mode: displayMode, usesHomeCustomColumns: true) {
                        ForEach(items) { item in
                            BiliLink(value: item.bvid) {
                                VideoCardView(
                                    bvid: item.bvid,
                                    title: item.title,
                                    pic: item.pic,
                                    duration: item.duration,
                                    ownerName: item.owner?.name ?? "",
                                    viewCount: item.stat?.view ?? 0,
                                    badgeText: item.rcmdReason?.content
                                )
                                .equatable()
                            }
                            .buttonStyle(.plain)
                            .videoHeroSource(item.bvid)
                            .videoContextMenu(bvid: item.bvid,
                                              aid: item.id,
                                              title: item.title,
                                              upMid: item.owner?.mid,
                                              upName: item.owner?.name)
                        }
                    } rowContent: {
                        ForEach(items) { item in
                            BiliLink(value: item.bvid) {
                                MediaListRow(
                                    coverURL: item.pic,
                                    title: item.title,
                                    line2: item.owner?.name ?? "未知UP主",
                                    line3: "播放 \(Formatters.count(item.stat?.view ?? 0))",
                                    durationText: Formatters.duration(item.duration)
                                )
                            }
                            .buttonStyle(.plain)
                            .videoHeroSource(item.bvid)
                            .videoContextMenu(bvid: item.bvid,
                                              aid: item.id,
                                              title: item.title,
                                              upMid: item.owner?.mid,
                                              upName: item.owner?.name)
                        }
                    }

                    // 翻页脚与列表同处一个带 padding 的容器里（与热门/直播等页一致，
                    // 原先它挂在 padding 之外，左右留白比别的页少一截）
                    if !items.isEmpty {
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
        // iOS 上本页嵌在「首页」分段容器里（SegmentedPages），标题由容器统一给——
        // SwiftUI 里子页自带的 navigationTitle 会盖过外层；macOS 单独成页时仍归自己。
        .navigationTitle("推荐")
        #endif
        .autoLoadMore { await loadMore() }
        .feedRefreshable { await refresh() }
        .homeFeedPinchZoom(enabled: displayMode == .card)
        #if os(macOS)
        // 独立刷新按钮只留 macOS（没有下拉手势）；iOS 用下拉刷新（feedRefreshable），
        // 右上角让位给统一的搜索/头像（见 RootTopBar）。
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
            if !isLoading, let errorMessage, items.isEmpty {
                LoadErrorView(message: errorMessage) {
                    await load()
                }
            }
        }
        .task {
            guard !hasLoaded else { return }
            if items.isEmpty {
                let snapshot = await Task.detached(priority: .userInitiated) {
                    RecommendSnapshot.load()
                }.value
                if let snapshot, items.isEmpty {
                    items = snapshot.items
                    // 快照已用掉 brush，冷启动静默刷新应直接请求下一批
                    brush = snapshot.brush + 1
                }
            }
            await load()
        }
    }

    /// 下拉/按钮刷新：递增 `brush` 与 `fresh_idx`，让 B 站接口真的换一批全新推荐；
    /// 即使首屏请求仍在途，也允许用户主动刷新立即发起新一轮（靠 `loadToken` 丢弃过期结果）。
    private func refresh() async {
        brush += 1
        hasMore = true
        await load(force: true)
    }

    private func load(force: Bool = false) async {
        guard force || !isLoading else { return }
        hasLoaded = true
        loadToken &+= 1
        let token = loadToken
        let requestIdx = brush
        isLoading = true
        defer {
            if token == loadToken {
                isLoading = false
            }
        }
        errorMessage = nil
        var loadedSuccess = false
        do {
            let newItems = try await FeedService().recommend(page: requestIdx, brush: requestIdx)
            guard token == loadToken, !Task.isCancelled else { return }
            items = newItems
            BiliImages.prefetch(newItems.map(\.pic), variant: .card)
            page = requestIdx
            hasMore = !newItems.isEmpty
            loadedSuccess = true
            // 成功才刷新快照：失败时保留上一次的，下次冷启动仍有内容可铺。
            RecommendSnapshot.save(newItems, brush: requestIdx)
        } catch is CancellationError {
            return
        } catch let urlError as URLError where urlError.code == .cancelled {
            return
        } catch {
            guard token == loadToken else { return }
            errorMessage = error.localizedDescription
        }
        guard token == loadToken else { return }
        isLoading = false
        // 仅在首屏真正成功后再预载下一页，避免离线失败时仍发无效请求
        if loadedSuccess && hasMore && !items.isEmpty {
            Task { await loadMore() }
        }
    }

    private func loadMore() async {
        guard !isLoading, !isLoadingMore, hasMore, !items.isEmpty else { return }
        let token = loadToken
        let nextIdx = max(page, brush) + 1
        isLoadingMore = true
        defer {
            if token == loadToken {
                isLoadingMore = false
            }
        }
        loadMoreFailed = false
        do {
            let newItems = try await FeedService().recommend(page: nextIdx, brush: brush)
            guard token == loadToken, !Task.isCancelled else { return }
            let fresh = items.appendUnique(newItems)
            BiliImages.prefetch(fresh.map(\.pic), variant: .card)
            page = nextIdx
            brush = nextIdx
            // 本页没有新增内容（接口翻页返回重复或空）时停止自动加载，避免无限转圈
            hasMore = !fresh.isEmpty
        } catch is CancellationError {
            return
        } catch let urlError as URLError where urlError.code == .cancelled {
            return
        } catch {
            guard token == loadToken else { return }
            loadMoreFailed = true
        }
    }
}
