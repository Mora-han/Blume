import SwiftUI

@MainActor
struct WatchLaterView: View {
    /// 所在标签是否可见（见 `\.isTabVisible`）：隐藏页不声明工具栏条目，
    /// 否则 keep-alive 下会合并进当前窗口（多出刷新 / 编辑按钮）。
    @Environment(\.isTabVisible) private var isTabVisible
    @EnvironmentObject private var session: SessionStore
    @AppStorage("videoDisplayMode") private var displayMode = VideoDisplayMode.card
    @State private var items: [ToViewItem] = []
    @State private var isLoading = false
    @State private var loadToken = 0
    @State private var errorMessage: String?
    @State private var refreshNotice: RefreshNotice?
    @State private var hasLoaded = false
    @State private var showLogin = false
    @State private var isEditing = false

    private var usableItems: [ToViewItem] {
        items.filter { !($0.bvid ?? "").isEmpty }
    }

    var body: some View {
        Group {
            if !session.loggedIn {
                loginPrompt
            } else {
                content
            }
        }
        // iOS 上**不再**提供页内「编辑」按钮（产品要求去掉「我的」右上角那颗）。
        // 移除记录/取消收藏走长按菜单（见 rowContent 的 contextMenu），
        // 编辑态本身仍由 macOS 工具栏按钮驱动。
        #if os(macOS)
        // iOS 上嵌在「我的」分段容器里，标题由容器统一给（见 RecommendView 说明）
        .navigationTitle("稍后再看")
        #endif
        .toolbar {
            if isTabVisible {
                #if os(macOS)
                // 「编辑」与刷新都只留 macOS。三个 keep-alive 页在 iOS 上共用同一个
                // 顶栏、工具栏条目会合并，此前这里漏在 #if 外面导致 iOS 顶栏多出一个
                // 「编辑」（见 HistoryView 同处说明）。iOS 上移除走长按菜单。
                ToolbarItem(placement: .primaryAction) {
                    Button(isEditing ? "完成" : "编辑") {
                        withAnimation { isEditing.toggle() }
                    }
                    .disabled(usableItems.isEmpty)
                }
                // 独立刷新按钮只留 macOS；iOS 用下拉刷新（见 RecommendView 同处说明）
                ToolbarItem {
                    Button {
                        Task { await refresh() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("刷新")
                }
                #endif
            }
        }
        .sheet(isPresented: $showLogin) { LoginView() }
        // 扫码登录走 sheet、不让本页 disappear，裸 `.task` 不会重跑：
        // 用登录状态作 id，登录成功后自动补一次拉取（收藏/历史/动态页同款）。
        .task(id: session.loggedIn) {
            guard session.loggedIn else {
                hasLoaded = false
                items = []
                return
            }
            await loadIfNeeded()
        }
    }


    private var loginPrompt: some View {
        LoginRequiredView(title: "登录后查看稍后再看",
                          systemImage: "clock.badge.checkmark",
                          message: "需要登录哔哩哔哩账号才能同步稍后再看列表",
                          showLogin: $showLogin)
    }

    private var content: some View {
        BiliRefreshableScrollView {
            await refresh()
        } content: {
            VStack(alignment: .leading, spacing: 12) {
                if isLoading && items.isEmpty {
                    VideoFeedSkeleton(mode: displayMode)
                } else if let errorMessage, items.isEmpty {
                    LoadErrorView(message: errorMessage) {
                        await load()
                    }
                } else if usableItems.isEmpty {
                    EmptyStateView(title: "稍后再看是空的", systemImage: "clock.badge.checkmark")
                        .frame(maxWidth: .infinity, minHeight: 160)
                } else {
                    if !isEditing && !usableItems.isEmpty {
                        HStack {
                            Button {
                                let queued = usableItems.compactMap { item -> QueuedVideo? in
                                    guard let bvid = item.bvid, !bvid.isEmpty else { return nil }
                                    return QueuedVideo(bvid: bvid,
                                                       title: item.title ?? "未知标题",
                                                       ownerName: item.owner?.name ?? "未知UP主",
                                                       pic: item.pic ?? "",
                                                       duration: item.duration ?? 0)
                                }
                                PlaybackQueueStore.shared.start(title: "稍后再看", items: queued)
                            } label: {
                                Label("全部连播（\(usableItems.count)）", systemImage: "play.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 7)
                                    .background(Color.accentColor, in: Capsule(style: .continuous))
                            }
                            .buttonStyle(.plain)

                            Button {
                                let batch = usableItems.compactMap { item -> (bvid: String, title: String, cover: String?, ownerName: String?, duration: Int?)? in
                                    guard let bvid = item.bvid, !bvid.isEmpty else { return nil }
                                    return (bvid: bvid,
                                            title: item.title ?? "",
                                            cover: item.pic,
                                            ownerName: item.owner?.name,
                                            duration: item.duration)
                                }
                                DownloadManager.shared.enqueueBatchFromBvids(batch)
                            } label: {
                                Label("全部缓存", systemImage: "arrow.down.circle")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(Color.accentColor.opacity(0.12), in: Capsule(style: .continuous))
                            }
                            .buttonStyle(.plain)
                            Spacer()
                        }
                        .padding(.bottom, 10)
                    }
                    VideoFeedLayout(mode: displayMode, forceSingleColumnCards: isEditing, usesHomeCustomColumns: true) {
                        ForEach(usableItems) { item in
                            EditableFeedItem(isEditing: isEditing) {
                                remove(item)
                            } content: {
                                BiliLink(value: item.bvid ?? "") {
                                    VideoCardView(
                                        bvid: item.bvid ?? "",
                                        title: item.title ?? "未知标题",
                                        pic: item.pic ?? "",
                                        duration: item.duration ?? 0,
                                        ownerName: item.owner?.name ?? "未知UP主",
                                        viewCount: item.stat?.view ?? 0,
                                        badgeText: nil
                                    )
                                    .equatable()
                                }
                                .buttonStyle(.plain)
                                .videoHeroSource(item.bvid ?? "")
                                .contextMenu {
                                    Button("移出稍后再看", role: .destructive) {
                                        remove(item)
                                    }
                                }
                            }
                        }
                    } rowContent: {
                        ForEach(usableItems) { item in
                            EditableFeedItem(isEditing: isEditing) {
                                remove(item)
                            } content: {
                                BiliLink(value: item.bvid ?? "") {
                                    row(item)
                                }
                                .buttonStyle(.plain)
                                .videoHeroSource(item.bvid ?? "")
                                .contextMenu {
                                    Button("移出稍后再看", role: .destructive) {
                                        remove(item)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            // 不再 .contentWidth()：它把内容封顶 980pt，首页没有这层封顶，
            // 宽屏上「我的」列数就比首页少、右边还空一块（产品要求与首页统一）。
            .padding(20)
            .nativeScrollAnchor(key: "watchLater",
                                isContentReady: !items.isEmpty)
        }
        .refreshNoticeOverlay($refreshNotice)
    }

    private func row(_ item: ToViewItem) -> some View {
        let duration = Double(item.duration ?? 0)
        let rawProgress = item.progress ?? 0
        // B 站用 progress == -1 表示「已看完」，与历史记录保持一致
        let progress: Double = rawProgress < 0 ? 1 : (duration > 0 ? min(max(Double(rawProgress) / duration, 0), 1) : 0)

        return MediaListRow(
            coverURL: item.pic ?? "",
            title: item.title ?? "未知标题",
            line2: item.owner?.name ?? "未知UP主",
            line3: "添加于 \(Formatters.timeAgo(item.addAt ?? 0)) · 播放 \(Formatters.count(item.stat?.view ?? 0))",
            durationText: Formatters.duration(item.duration ?? 0),
            progress: progress
        )
    }

    /// 移出稍后再看：仅当服务端成功移除后才更新本地列表，避免请求失败静默丢失条目。
    private func remove(_ item: ToViewItem) {
        Task {
            do {
                try await LibraryService().removeFromWatchLater(aid: item.aid)
                withAnimation(.snappy(duration: 0.22)) {
                    items.removeAll { $0.id == item.id }
                }
                #if os(iOS)
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                #endif
            } catch {
                refreshNotice = .failed(error)
                if items.isEmpty { errorMessage = error.localizedDescription }
            }
        }
    }

    private func loadIfNeeded() async {
        guard !hasLoaded, session.loggedIn else { return }
        await load()
    }

    private func refresh() async {
        hasLoaded = true
        loadToken &+= 1
        let token = loadToken
        let hadItems = !items.isEmpty
        isLoading = !hadItems
        errorMessage = nil
        do {
            let data = try await LibraryService().watchLater()
            guard token == loadToken else { return }
            items = data.list
            BiliImages.prefetch(data.list.map(\.pic), variant: .card)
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
        // 单飞 + 「已尝试过」即置位（与首页/直播页同一套语义）
        guard !isLoading else { return }
        hasLoaded = true
        isLoading = true
        errorMessage = nil
        loadToken &+= 1
        let token = loadToken
        do {
            let data = try await LibraryService().watchLater()
            guard token == loadToken else { return }
            items = data.list
            BiliImages.prefetch(data.list.map(\.pic), variant: .card)
        } catch {
            guard token == loadToken else { return }
            errorMessage = error.localizedDescription
        }
        if token == loadToken {
            isLoading = false
        }
    }
}
