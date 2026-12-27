import SwiftUI

/// 直播页：热门/推荐直播的卡片流，布局与首页视频卡片一致
/// （可切换卡片 / 列表模式），点击进入直播间。
struct LiveFeedView: View {
    /// 所在标签是否可见（见 `\.isTabVisible`）：隐藏页不声明工具栏条目，
    /// 否则 keep-alive 下会合并进当前窗口（多出刷新 / 编辑按钮）。
    @Environment(\.isTabVisible) private var isTabVisible
    @AppStorage("videoDisplayMode") private var displayMode = VideoDisplayMode.card
    @State private var rooms: [LiveRoomCard] = []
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

    /// 每页条数：与 `LiveService.recommend` 的默认值保持一致（“本页不足一页”判据用它）。
    private static let pageSize = 20

    private var usableRooms: [LiveRoomCard] {
        rooms.filter { $0.roomid > 0 }
    }

    var body: some View {
        BiliRefreshableScrollView {
            await refresh()
        } content: {
            VStack(alignment: .leading, spacing: 14) {
                if isLoading && rooms.isEmpty {
                    VideoFeedSkeleton(mode: displayMode)
                } else {
                    VideoFeedLayout(mode: displayMode, usesHomeCustomColumns: true) {
                        ForEach(usableRooms) { room in
                            BiliLink(value: LiveRoute(room: room)) {
                                LiveCardView(room: room)
                            }
                            .buttonStyle(.plain)
                        }
                    } rowContent: {
                        ForEach(usableRooms) { room in
                            BiliLink(value: LiveRoute(room: room)) {
                                MediaListRow(
                                    coverURL: room.cover,
                                    title: room.title ?? "未知直播",
                                    line2: room.uname ?? "未知主播",
                                    line3: watchingText(room) ?? "",
                                    durationText: nil
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    if !usableRooms.isEmpty {
                        LoadMoreFooter(isBusy: isLoadingMore, hasMore: hasMore, failed: loadMoreFailed) {
                            await loadMore()
                        }
                    }
                }
            }
            .padding(20)
            .nativeScrollAnchor(key: "live",
                                isContentReady: !rooms.isEmpty,
                                resetToken: scrollResetToken)
        }
        #if os(macOS)
        // iOS 上嵌在「首页」分段容器里，标题由容器统一给（见 RecommendView 说明）
        .navigationTitle("直播")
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
            if !isLoading, let errorMessage, rooms.isEmpty {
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

    private func watchingText(_ room: LiveRoomCard) -> String? {
        if let text = room.watchedShow?.textSmall, !text.isEmpty {
            return "\(text) 人在看"
        }
        guard let online = room.online, online > 0 else { return nil }
        return "\(Formatters.count(online)) 人在看"
    }

    private func refresh() async {
        hasLoaded = true
        loadToken &+= 1
        let token = loadToken
        let hadItems = !rooms.isEmpty
        isLoading = !hadItems
        isLoadingMore = false
        loadMoreFailed = false
        errorMessage = nil
        do {
            let fresh = try await LiveService().recommend(page: 1)
            guard token == loadToken else { return }
            rooms = fresh
            BiliImages.prefetch(fresh.map(\.cover), variant: .card)
            page = 1
            hasMore = true
            scrollResetToken &+= 1
            if !fresh.isEmpty {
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
        // 单飞：刷新按钮连点 / 重试与 .task 撞车时只发一个请求
        guard !isLoading else { return }
        // 「已尝试过」就算失败也置位：失败后重新出现不再自动重拉，
        // 等用户点重试 / 下拉刷新（避免 keep-alive 反复进出页面撞风控）
        hasLoaded = true
        isLoading = true
        isLoadingMore = false
        loadMoreFailed = false
        errorMessage = nil
        loadToken &+= 1
        let token = loadToken
        do {
            let fresh = try await LiveService().recommend(page: 1)
            guard token == loadToken else { return }
            rooms = fresh
            BiliImages.prefetch(fresh.map(\.cover), variant: .card)
            page = 1
            hasMore = true
        } catch {
            guard token == loadToken else { return }
            errorMessage = error.localizedDescription
        }
        if token == loadToken {
            isLoading = false
        }
    }

    private func loadMore() async {
        guard !isLoadingMore, hasMore, !rooms.isEmpty else { return }
        isLoadingMore = true
        loadMoreFailed = false
        let token = loadToken
        do {
            let fresh = try await LiveService().recommend(page: page + 1)
            guard token == loadToken else { return }
            rooms.appendUnique(fresh)
            page += 1
            // 推荐接口没有明确的“到底”标记：本页不足一页即视为没有更多
            hasMore = fresh.count >= Self.pageSize
        } catch {
            if token == loadToken { loadMoreFailed = true }
        }
        if token == loadToken {
            isLoadingMore = false
        }
    }
}

/// 直播卡片：与视频卡片同尺寸布局（16:9 封面固定、标题两行等高），
/// 左上角红色“直播”徽标，底部展示主播与观看人数。
struct LiveCardView: View {
    let room: LiveRoomCard
    /// 与 `VideoCardView` 同一档紧凑排版（见 `VideoFeedLayout` 注入点）：
    /// 首页「直播」板块也在 `VideoFeedLayout` 里，一行两个时卡片只有 ~161pt 宽。
    @Environment(\.videoCardCompact) private var compact

    private var titleFont: Font {
        compact ? .subheadline.weight(.medium) : .callout.weight(.medium)
    }

    private var metaFont: Font {
        compact ? .caption2 : .caption
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 6 : 8) {
            thumbnail

            ZStack(alignment: .topLeading) {
                Text("\n")
                    .font(titleFont)
                    .lineLimit(2)
                    .hidden()
                Text(room.title ?? "未知直播")
                    .font(titleFont)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .foregroundStyle(.primary)
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)

            HStack(spacing: 8) {
                Text(room.uname?.isEmpty == false ? room.uname! : "未知主播")
                    .lineLimit(1)
                Spacer()
                if let text = watchingText {
                    Image(systemName: "person.2.fill")
                    Text(text)
                }
            }
            .font(metaFont)
            .foregroundStyle(.secondary)
        }
        .padding(compact ? 8 : 10)
        .contentCard()
        .hoverScale(cornerRadius: 18)
    }

    private var watchingText: String? {
        if let text = room.watchedShow?.textSmall, !text.isEmpty {
            return text
        }
        guard let online = room.online, online > 0 else { return nil }
        return Formatters.count(online)
    }

    private var thumbnail: some View {
        ZStack(alignment: .bottomTrailing) {
            Color.clear
                .aspectRatio(16 / 9, contentMode: .fit)
                .overlay {
                    RemoteImage(url: Formatters.https(room.cover), variant: .card)
                }
        }
        .overlay(alignment: .topLeading) {
            HStack(spacing: 4) {
                Circle()
                    .fill(Color.red)
                    .frame(width: 6, height: 6)
                Text("直播")
                    .font(.caption2.weight(.semibold))
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(.red.opacity(0.88), in: RoundedRectangle(cornerRadius: 6))
            .foregroundStyle(.white)
            .padding(6)
        }
        .clipShape(RoundedRectangle(cornerRadius: compact ? 10 : 12, style: .continuous))
    }
}
