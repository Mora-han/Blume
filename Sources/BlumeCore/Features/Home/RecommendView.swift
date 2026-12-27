import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// 推荐页（视频卡片流）
struct RecommendView: View {
    /// 所在标签是否可见（见 `\.isTabVisible`）：隐藏页不声明工具栏条目，
    /// 否则 keep-alive 下会合并进当前窗口（多出刷新 / 编辑按钮）。
    @EnvironmentObject private var session: SessionStore
    @Environment(\.isTabVisible) private var isTabVisible
    @AppStorage("videoDisplayMode") private var displayMode = VideoDisplayMode.card
    @AppStorage(RecommendSource.storageKey) private var sourceRaw = RecommendSource.web.rawValue
    @ObservedObject private var appAuth = AppFeedAuthStore.shared
    @State private var items: [RecommendItem] = []
    @State private var page = 0
    @State private var appIdx = 0
    @State private var showAppAuth = false
    @State private var isLoading = false

    private var currentSource: RecommendSource {
        RecommendSource(rawValue: sourceRaw) ?? .web
    }
    @State private var isLoadingMore = false
    /// 上一次翻页是否失败（失败时底部显示可点重试行）
    @State private var loadMoreFailed = false
    @State private var errorMessage: String?
    @State private var hasLoaded = false
    @State private var hasMore = true
    /// 推荐流刷新批次号（同步用于 `brush` 与 `fresh_idx` / `fresh_idx_1h`）：
    /// 每次刷新与翻页均递增，确保接口返回全新一批推荐。
    @State private var brush = 1
    /// 最近已展示的视频 aid 队列（传给 `last_showlist` 做服务端去重，避免登录态反复推同一批）。
    @State private var shownAids: [Int] = []
    /// 刷新代次：允许用户主动刷新直接打断冷启动/旧批次请求并丢弃过期响应。
    @State private var loadToken = 0
    /// 下拉刷新失败时的轻提示（避免已有列表时静默失败看起来像「刷新无效」）。
    @State private var refreshToast: String?
    @State private var toastHideTask: Task<Void, Never>?
    @State private var scrollResetToken = 0
    @State private var resetScrollOnLoad = false

    init() {
        let currentRaw = UserDefaults.standard.string(forKey: RecommendSource.storageKey)
            ?? RecommendSource.web.rawValue
        if let snapshot = RecommendSnapshot.loadInitialOnce(),
           snapshot.sourceRaw == currentRaw {
            _items = State(initialValue: snapshot.items)
            let initialAids = Array(snapshot.shownAids.suffix(120))
            _shownAids = State(initialValue: initialAids)
            if snapshot.isFreshForResume {
                // 首帧直接携带完整快照与已加载标记，消除「空白/骨架 → 列表顶部 → 跳到原位」的闪烁与回弹。
                _page = State(initialValue: snapshot.page)
                _brush = State(initialValue: snapshot.brush)
                _appIdx = State(initialValue: snapshot.appIdx)
                _hasLoaded = State(initialValue: true)
            } else {
                _brush = State(initialValue: snapshot.brush + 1)
                _resetScrollOnLoad = State(initialValue: true)
            }
        }
    }

    var body: some View {
        BiliRefreshableScrollView {
            await refresh()
        } content: {
            VStack(spacing: 0) {
                if currentSource == .app && !appAuth.isAuthorized {
                    HStack(spacing: 10) {
                        Image(systemName: "sparkles")
                            .foregroundStyle(Color.accentColor)
                        Text("当前为匿名 App 推荐，授权后可同步个性化口味")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        Spacer(minLength: 6)
                        Button("扫码授权") {
                            showAppAuth = true
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .padding(.bottom, 12)
                }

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
            .nativeScrollAnchor(key: "recommend.\(sourceRaw)",
                                isContentReady: !items.isEmpty,
                                restoreAcrossLaunch: false,
                                resetToken: scrollResetToken)
        }
        .biliOnChange(of: session.loggedIn) { _, _ in
            items = []
            shownAids = []
            page = 0
            appIdx = 0
            hasMore = true
            Task { await load(force: true) }
        }
        #if os(macOS)
        // iOS 上本页嵌在「首页」分段容器里（SegmentedPages），标题由容器统一给——
        // SwiftUI 里子页自带的 navigationTitle 会盖过外层；macOS 单独成页时仍归自己。
        .navigationTitle("推荐")
        #endif
        .autoLoadMore { await loadMore() }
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
        .overlay(alignment: .top) {
            if let refreshToast {
                Label(refreshToast, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .biliGlass(Capsule(style: .continuous))
                    .padding(.top, 10)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .allowsHitTesting(false)
            }
        }
        .sheet(isPresented: $showAppAuth) {
            AppFeedAuthView {
                Task { await refresh() }
            }
        }
        .biliOnChange(of: sourceRaw) { _, _ in
            items = []
            page = 0
            brush = 1
            appIdx = 0
            shownAids = []
            hasMore = true
            errorMessage = nil
            scrollResetToken &+= 1
            Task { await load(force: true) }
        }
        .task {
            guard !hasLoaded else { return }
            if resetScrollOnLoad {
                resetScrollOnLoad = false
                scrollResetToken &+= 1
            }
            await load()
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.backgroundSaveNotification)) { _ in
            persistSnapshot()
        }
    }

    private static var backgroundSaveNotification: Notification.Name {
        #if os(iOS)
        UIApplication.didEnterBackgroundNotification
        #else
        NSApplication.willTerminateNotification
        #endif
    }

    private func persistSnapshot() {
        guard !items.isEmpty else { return }
        RecommendSnapshot.save(items,
                               brush: max(page, brush),
                               page: max(1, page),
                               appIdx: appIdx,
                               shownAids: shownAids,
                               sourceRaw: sourceRaw)
    }

    private func recordShown(_ list: [RecommendItem]) {
        var seen = Set(shownAids)
        for item in list where item.id > 0 && seen.insert(item.id).inserted {
            shownAids.append(item.id)
        }
        if shownAids.count > 120 {
            shownAids.removeFirst(shownAids.count - 120)
        }
    }

    private func showRefreshToast(_ message: String) {
        toastHideTask?.cancel()
        withAnimation(.snappy(duration: 0.22)) {
            refreshToast = message
        }
        toastHideTask = Task { @MainActor in
            await Task.biliSleep(seconds: 2.5)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                refreshToast = nil
            }
        }
    }

    /// 下拉/按钮刷新：
    /// 1) 独立 Task 执行网络请求，避免 SwiftUI `.refreshable` 在松手/回弹/布局刷新瞬间
    ///    取消包装任务导致下拉刷新静默中止；
    /// 2) 携带 `last_showlist` + 递增 `fresh_idx` / `brush` 请求全新内容；若服务端仍返回
    ///    与当前首条完全相同的缓存批次，自动切换 `fresh_type=3` 再拉一批；
    /// 3) 若失败则弹出顶部轻提示，绝不静默吞错。
    private func refresh() async {
        loadToken &+= 1
        let token = loadToken
        let source = currentSource
        let currentAccessKey = appAuth.accessKey
        let currentAppIdx = appIdx
        let nextIdx = max(page, brush) + 1
        brush = nextIdx
        let currentFirstBvid = items.first?.bvid
        let excludedAids = shownAids
        hasMore = true
        isLoading = false
        isLoadingMore = false
        errorMessage = nil

        let worker = Task<([RecommendItem], Int, Int), Error> {
            let service = FeedService()
            if source == .app {
                let res = try await service.recommendApp(idx: currentAppIdx,
                                                         pull: true,
                                                         accessKey: currentAccessKey)
                return (res.items, nextIdx, res.nextIdx)
            }
            let firstAttempt = try await service.recommend(
                page: nextIdx,
                brush: nextIdx,
                freshType: 4,
                lastShownAids: excludedAids
            )
            // 若登录态推荐池仍原样返回相同首条，自动换 fresh_type=3 + nextIdx+1 强制换池重试一次
            if let currentFirstBvid,
               !firstAttempt.isEmpty,
               firstAttempt.first?.bvid == currentFirstBvid {
                let retryIdx = nextIdx + 1
                var expanded = excludedAids
                expanded.append(contentsOf: firstAttempt.map(\.id))
                let retried = try await service.recommend(
                    page: retryIdx,
                    brush: retryIdx,
                    freshType: 3,
                    lastShownAids: expanded
                )
                return (retried, retryIdx, currentAppIdx)
            }
            return (firstAttempt, nextIdx, currentAppIdx)
        }

        do {
            let (newItems, usedIdx, nextAppIdx) = try await worker.value
            guard token == loadToken else { return }
            if !newItems.isEmpty {
                var deduped: [RecommendItem] = []
                _ = deduped.appendUnique(newItems)
                items = deduped
                recordShown(deduped)
                BiliImages.prefetch(deduped.map(\.pic), variant: .card)
                page = usedIdx
                brush = usedIdx
                if source == .app {
                    appIdx = nextAppIdx
                }
                persistSnapshot()
                scrollResetToken &+= 1
                hasMore = !deduped.isEmpty
                #if os(iOS)
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                #endif
            } else {
                hasMore = false
                showRefreshToast("暂时没有新推荐")
            }
        } catch {
            guard token == loadToken else { return }
            let message = error.localizedDescription
            errorMessage = message
            showRefreshToast("刷新失败：\(message)")
        }
    }

    private func load(force: Bool = false) async {
        guard force || !isLoading else { return }
        hasLoaded = true
        loadToken &+= 1
        let token = loadToken
        let source = currentSource
        let currentAccessKey = appAuth.accessKey
        let requestIdx = max(page, brush)
        brush = requestIdx
        let excludedAids = shownAids
        isLoading = true
        defer {
            if token == loadToken {
                isLoading = false
            }
        }
        errorMessage = nil
        var loadedSuccess = false
        do {
            let newItems: [RecommendItem]
            var nextAppCursor: Int?
            if source == .app {
                let res = try await FeedService().recommendApp(idx: 0,
                                                               pull: true,
                                                               accessKey: currentAccessKey)
                newItems = res.items
                nextAppCursor = res.nextIdx
            } else {
                newItems = try await FeedService().recommend(
                    page: requestIdx,
                    brush: requestIdx,
                    freshType: 4,
                    lastShownAids: excludedAids
                )
            }
            guard token == loadToken, !Task.isCancelled else { return }
            if let nextAppCursor {
                appIdx = nextAppCursor
            }
            var deduped: [RecommendItem] = []
            _ = deduped.appendUnique(newItems)
            items = deduped
            recordShown(deduped)
            BiliImages.prefetch(deduped.map(\.pic), variant: .card)
            page = requestIdx
            hasMore = !deduped.isEmpty
            loadedSuccess = true
            resetScrollOnLoad = false
            persistSnapshot()
        } catch is CancellationError {
            return
        } catch let urlError as URLError where urlError.code == .cancelled {
            return
        } catch {
            guard token == loadToken else { return }
            errorMessage = error.localizedDescription
            if !items.isEmpty {
                showRefreshToast("刷新失败：\(error.localizedDescription)")
            }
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
        let source = currentSource
        let currentAccessKey = appAuth.accessKey
        let currentAppIdx = appIdx
        let nextIdx = max(page, brush) + 1
        let excludedAids = shownAids
        isLoadingMore = true
        defer {
            if token == loadToken {
                isLoadingMore = false
            }
        }
        loadMoreFailed = false
        do {
            let newItems: [RecommendItem]
            var nextAppCursor = currentAppIdx
            if source == .app {
                let res = try await FeedService().recommendApp(idx: currentAppIdx,
                                                               pull: false,
                                                               accessKey: currentAccessKey)
                newItems = res.items
                nextAppCursor = res.nextIdx
            } else {
                newItems = try await FeedService().recommend(
                    page: nextIdx,
                    brush: brush,
                    freshType: 4,
                    lastShownAids: excludedAids
                )
            }
            guard token == loadToken, !Task.isCancelled else { return }
            let fresh = items.appendUnique(newItems)
            recordShown(fresh)
            BiliImages.prefetch(fresh.map(\.pic), variant: .card)
            page = nextIdx
            brush = nextIdx
            if source == .app {
                appIdx = nextAppCursor
            }
            if !fresh.isEmpty {
                persistSnapshot()
            }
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
