import SwiftUI

struct FavoritesView: View {
    /// 所在标签是否可见（见 `\.isTabVisible`）：隐藏页不声明工具栏条目，
    /// 否则 keep-alive 下会合并进当前窗口（多出刷新 / 编辑按钮）。
    @Environment(\.isTabVisible) private var isTabVisible
    @EnvironmentObject private var session: SessionStore
    @AppStorage("videoDisplayMode") private var displayMode = VideoDisplayMode.card
    @State private var folders: [FavFolder] = []
    @State private var selectedFolderId: Int?
    @State private var medias: [FavMedia] = []
    @State private var page = 0
    @State private var isLoading = false
    @State private var isLoadingMore = false
    /// 上一次翻页是否失败（失败时底部显示可点重试行）
    @State private var loadMoreFailed = false
    @State private var loadToken = 0
    @State private var hasMore = true
    @State private var errorMessage: String?
    @State private var refreshNotice: RefreshNotice?
    @State private var hasLoaded = false
    @State private var showLogin = false
    @State private var isEditing = false

    private var usableMedias: [FavMedia] {
        medias.filter { $0.isUsable && ($0.type ?? 0) == 2 && !($0.bvid ?? "").isEmpty }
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
        .navigationTitle("收藏")
        #endif
        .toolbar {
            if isTabVisible {
                #if os(macOS)
                // iOS 顶栏右上角只有头像（`RootTopBar`），「编辑」按钮产品要求去掉：
                // iOS 上移除收藏走长按菜单（见下面 rowContent 的 contextMenu）。
                ToolbarItem(placement: .primaryAction) {
                    Button(isEditing ? "完成" : "编辑") {
                        withAnimation { isEditing.toggle() }
                    }
                    .disabled(usableMedias.isEmpty)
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
        // 用登录状态作 id，登录成功后自动补一次拉取（与稍后再看/动态页一致）。
        .task(id: session.loggedIn) {
            guard session.loggedIn else {
                hasLoaded = false
                folders = []
                selectedFolderId = nil
                medias = []
                return
            }
            await loadIfNeeded()
        }
    }


    private var loginPrompt: some View {
        LoginRequiredView(title: "登录后查看收藏",
                          systemImage: "bookmark",
                          message: "需要登录哔哩哔哩账号才能同步收藏夹",
                          showLogin: $showLogin)
    }

    private var content: some View {
        BiliRefreshableScrollView {
            await refresh()
        } content: {
            VStack(alignment: .leading, spacing: 14) {
                if !folders.isEmpty {
                    folderChips
                }

                if isLoading && medias.isEmpty {
                    VideoFeedSkeleton(mode: displayMode)
                } else if let errorMessage, medias.isEmpty {
                    LoadErrorView(message: errorMessage) {
                        await load()
                    }
                } else if usableMedias.isEmpty {
                    EmptyStateView(title: "这个收藏夹里还没有视频", systemImage: "bookmark")
                        .frame(maxWidth: .infinity, minHeight: 160)
                } else {
                    if !isEditing && !usableMedias.isEmpty {
                        HStack {
                            Button {
                                let folderName = folders.first { $0.id == selectedFolderId }?.title ?? "收藏夹"
                                let queued = usableMedias.compactMap { media -> QueuedVideo? in
                                    guard let bvid = media.bvid, !bvid.isEmpty else { return nil }
                                    return QueuedVideo(bvid: bvid,
                                                       title: media.title ?? "",
                                                       ownerName: media.upper?.name ?? "未知UP主",
                                                       pic: media.cover ?? "",
                                                       duration: media.duration ?? 0)
                                }
                                PlaybackQueueStore.shared.start(title: folderName, items: queued)
                            } label: {
                                Label("全部连播（\(usableMedias.count)）", systemImage: "play.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 7)
                                    .background(Color.accentColor, in: Capsule(style: .continuous))
                            }
                            .buttonStyle(.plain)

                            Button {
                                let batch = usableMedias.compactMap { media -> (bvid: String, title: String, cover: String?, ownerName: String?, duration: Int?)? in
                                    guard let bvid = media.bvid, !bvid.isEmpty else { return nil }
                                    return (bvid: bvid,
                                            title: media.title ?? "",
                                            cover: media.cover,
                                            ownerName: media.upper?.name,
                                            duration: media.duration)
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
                        ForEach(usableMedias) { media in
                            EditableFeedItem(isEditing: isEditing) {
                                remove(media)
                            } content: {
                                BiliLink(value: media.bvid ?? "") {
                                    VideoCardView(
                                        bvid: media.bvid ?? "",
                                        title: media.title ?? "",
                                        pic: media.cover ?? "",
                                        duration: media.duration ?? 0,
                                        ownerName: media.upper?.name ?? "未知UP主",
                                        viewCount: media.cntInfo?.play ?? 0,
                                        badgeText: nil
                                    )
                                    .equatable()
                                }
                                .buttonStyle(.plain)
                                .videoHeroSource(media.bvid ?? "")
                                .contextMenu {
                                    Button("从收藏夹移除", role: .destructive) {
                                        remove(media)
                                    }
                                }
                            }
                        }
                    } rowContent: {
                        ForEach(usableMedias) { media in
                            EditableFeedItem(isEditing: isEditing) {
                                remove(media)
                            } content: {
                                BiliLink(value: media.bvid ?? "") {
                                    MediaListRow(
                                        coverURL: media.cover ?? "",
                                        title: media.title ?? "",
                                        line2: media.upper?.name ?? "未知UP主",
                                        line3: "收藏于 \(Formatters.timeAgo(media.favTime ?? 0)) · 播放 \(Formatters.count(media.cntInfo?.play ?? 0))",
                                        durationText: Formatters.duration(media.duration ?? 0)
                                    )
                                }
                                .buttonStyle(.plain)
                                .videoHeroSource(media.bvid ?? "")
                                .contextMenu {
                                    Button("从收藏夹移除", role: .destructive) {
                                        remove(media)
                                    }
                                }
                            }
                        }
                    }

                    LoadMoreFooter(isBusy: isLoadingMore, hasMore: hasMore, failed: loadMoreFailed) {
                        await loadMore()
                    }
                }
            }
            // 不再 .contentWidth()：它把内容封顶 980pt，首页没有这层封顶，
            // 宽屏上「我的」列数就比首页少、右边还空一块（产品要求与首页统一）。
            .padding(20)
            .nativeScrollAnchor(key: "favorites.\(selectedFolderId ?? 0)",
                                isContentReady: !medias.isEmpty)
        }
        .refreshNoticeOverlay($refreshNotice)
        .autoLoadMore { await loadMore() }
    }

    private var folderChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(folders) { folder in
                    Button {
                        selectFolder(folder)
                    } label: {
                        HStack(spacing: 5) {
                            Text(folder.title ?? "未命名")
                            if let count = folder.mediaCount {
                                Text("\(count)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .font(.callout)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            selectedFolderId == folder.id
                                ? AnyShapeStyle(.tint.opacity(0.2))
                                : AnyShapeStyle(.quaternary.opacity(0.4)),
                            in: Capsule()
                        )
                        .foregroundStyle(selectedFolderId == folder.id ? Color.accentColor : .primary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func loadIfNeeded() async {
        guard !hasLoaded, session.loggedIn else { return }
        await load()
    }

    private func refresh() async {
        hasLoaded = true
        guard session.loggedIn else { return }
        guard let mid = session.user?.mid else {
            await session.refreshUser()
            guard let mid = session.user?.mid else { return }
            await loadFolders(mid: mid, isRefresh: true)
            return
        }
        await loadFolders(mid: mid, isRefresh: true)
    }

    private func load() async {
        // 「已尝试过」即置位（失败也算）：切走再回来不自动重拉，避免 keep-alive
        // 反复进出页面反复打请求（与首页/直播页同一套语义）。
        hasLoaded = true
        guard let mid = session.user?.mid else {
            await session.refreshUser()
            guard let mid = session.user?.mid else { return }
            await loadFolders(mid: mid, isRefresh: false)
            return
        }
        await loadFolders(mid: mid, isRefresh: false)
    }

    private func loadFolders(mid: Int, isRefresh: Bool) async {
        // 非强制刷新时单飞：.task 与下拉刷新撞车时只发一次收藏夹请求
        guard isRefresh || !isLoading else { return }
        loadToken &+= 1
        let token = loadToken
        let hadItems = !medias.isEmpty
        if !isRefresh || !hadItems {
            isLoading = true
        }
        errorMessage = nil
        var targetFolderId: Int?
        do {
            let data = try await LibraryService().favoriteFolders(mid: mid)
            guard token == loadToken else { return }
            folders = data.list ?? []
            if let current = selectedFolderId, folders.contains(where: { $0.id == current }) {
                targetFolderId = current
            } else if let first = folders.first {
                selectedFolderId = first.id
                medias = []
                page = 0
                hasMore = true
                targetFolderId = first.id
            }
        } catch {
            guard token == loadToken else { return }
            errorMessage = error.localizedDescription
            if isRefresh && hadItems {
                refreshNotice = .failed(error)
            }
        }
        if token == loadToken {
            isLoading = false
        }
        // 在 isLoading 复位之后串行 await 拉取内容，避免切夹/刷新竞态被 guard !isLoading 吞掉
        if let targetFolderId, token == loadToken {
            await loadFolderResources(mediaId: targetFolderId, isRefresh: isRefresh)
        }
    }

    private func selectFolder(_ folder: FavFolder) {
        guard selectedFolderId != folder.id else { return }
        selectedFolderId = folder.id
        medias = []
        page = 0
        hasMore = true
        Task { await loadFolderResources(mediaId: folder.id, isRefresh: false) }
    }

    private func loadFolderResources(mediaId: Int, isRefresh: Bool) async {
        loadToken &+= 1
        let token = loadToken
        let hadItems = !medias.isEmpty
        if !isRefresh || !hadItems {
            isLoading = true
        }
        isLoadingMore = false
        loadMoreFailed = false
        errorMessage = nil
        do {
            let data = try await LibraryService().favoriteResources(mediaId: mediaId, page: 1)
            // 防止快速连续切换收藏夹时旧请求晚到覆盖新夹子
            guard selectedFolderId == mediaId, token == loadToken else { return }
            medias = []
            medias.appendUnique(data.medias)
            BiliImages.prefetch(data.medias.map { $0.cover }, variant: .card)
            page = 1
            hasMore = data.hasMore ?? false
            if isRefresh {
                RefreshHaptics.succeeded()
            }
        } catch {
            if selectedFolderId == mediaId, token == loadToken {
                errorMessage = error.localizedDescription
                if isRefresh && hadItems {
                    refreshNotice = .failed(error)
                }
            }
        }
        if selectedFolderId == mediaId, token == loadToken {
            isLoading = false
        }
    }

    /// 从当前收藏夹移除一条：仅当服务端成功后同步移除本地条目并带动画。
    private func remove(_ media: FavMedia) {
        Task {
            guard let folderID = selectedFolderId else { return }
            do {
                try await LibraryService().removeFavorite(aid: media.id, folderId: folderID)
                withAnimation(.snappy(duration: 0.22)) {
                    medias.removeAll { $0.id == media.id }
                }
                #if os(iOS)
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                #endif
            } catch {
                refreshNotice = .failed(error)
                if medias.isEmpty { errorMessage = error.localizedDescription }
            }
        }
    }

    private func loadMore() async {
        guard !isLoadingMore, hasMore, !medias.isEmpty, let folderId = selectedFolderId else { return }
        isLoadingMore = true
        loadMoreFailed = false
        let token = loadToken
        do {
            let data = try await LibraryService().favoriteResources(mediaId: folderId, page: page + 1)
            // 防止切换收藏夹或下拉刷新后旧翻页响应污染新列表
            guard selectedFolderId == folderId, token == loadToken, !Task.isCancelled else {
                if token == loadToken { isLoadingMore = false }
                return
            }
            let fresh = medias.appendUnique(data.medias)
            BiliImages.prefetch(fresh.map { $0.cover }, variant: .card)
            page += 1
            hasMore = (data.hasMore ?? false) && !fresh.isEmpty
        } catch {
            if selectedFolderId == folderId, token == loadToken {
                loadMoreFailed = true
            }
        }
        if selectedFolderId == folderId, token == loadToken {
            isLoadingMore = false
        }
    }
}
