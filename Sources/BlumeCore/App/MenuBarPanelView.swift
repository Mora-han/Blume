import SwiftUI

/// 菜单栏弹出的卡片：顶部用户信息，下方单列动态流，点击视频跳转主界面。
public struct MenuBarPanelView: View {
    @ObservedObject var session: SessionStore
    @ObservedObject var router: AppRouter
    @ObservedObject private var mediaCenter = SystemMediaCenter.shared
    @ObservedObject private var downloads = DownloadManager.shared

    public init(session: SessionStore, router: AppRouter) {
        self.session = session
        self.router = router
    }

    @State private var items: [DynamicItem] = []
    @State private var offset: String?
    @State private var hasMore = true
    @State private var isLoading = false
    @State private var isLoadingMore = false
    /// 上一次翻页是否失败（失败时底部显示可点重试行）
    @State private var loadMoreFailed = false
    @State private var loadToken = 0
    @AppStorage("appearance") private var appearance = AppearanceMode.system
    @State private var hasLoaded = false
    @State private var errorMessage: String?
    @State private var showLogin = false

    public var body: some View {
        VStack(spacing: 0) {
            header
            if let playing = mediaCenter.nowPlayingSnapshot {
                Divider()
                miniPlayerBar(playing)
            }
            Divider()
            list
            if !downloads.activeTasks.isEmpty {
                Divider()
                activeDownloadsBar
            }
        }
        .frame(width: 380, height: 540)
        .preferredColorScheme(appearance.colorScheme)
        .task(id: session.loggedIn) {
            if session.loggedIn {
                await load()
            } else {
                items = []
                errorMessage = nil
                hasLoaded = false
            }
        }
        .sheet(isPresented: $showLogin) {
            LoginView()
        }
    }

    // MARK: - 顶部用户信息

    private func miniPlayerBar(_ snapshot: SystemMediaCenter.NowPlayingSnapshot) -> some View {
        HStack(spacing: 10) {
            if let artURL = snapshot.artworkURL {
                RemoteImage(url: artURL, variant: .card)
                    .frame(width: 44, height: 28)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(0.08))
                    .frame(width: 44, height: 28)
                    .overlay {
                        Image(systemName: snapshot.isLive ? "dot.radiowaves.left.and.right" : "play.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(snapshot.title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Text(snapshot.isLive ? "直播中 · \(snapshot.artist)" : snapshot.artist)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Button {
                mediaCenter.toggleActivePlayback()
            } label: {
                Image(systemName: snapshot.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 26, height: 26)
                    .background(Color.primary.opacity(0.08), in: Circle())
            }
            .buttonStyle(.plain)
            .help(snapshot.isPlaying ? "暂停" : "播放")

            Button {
                router.openMain()
            } label: {
                Image(systemName: "arrow.up.right.square")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .help("回到播放界面")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.accentColor.opacity(0.06))
    }

    private var activeDownloadsBar: some View {
        let count = downloads.activeTasks.count
        let speed = downloads.activeSpeeds.values.reduce(0, +)
        return Button {
            router.openMain()
            NotificationCenter.default.post(name: .biliSelectSidebarIndex, object: 8)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundStyle(Color.accentColor)
                Text("正在缓存 \(count) 个视频")
                    .font(.caption.weight(.medium))
                Spacer()
                if speed > 0 {
                    Text(DownloadFormat.speed(speed))
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var header: some View {
        HStack(spacing: 12) {
            if let user = session.user {
                RemoteImage(url: Formatters.https(user.face), variant: .avatar)
                    .frame(width: 42, height: 42)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(.white.opacity(0.15), lineWidth: 1))

                VStack(alignment: .leading, spacing: 3) {
                    Text(user.name)
                        .font(.headline)
                        .lineLimit(1)
                    Text("Lv.\(user.level) · 关注 \(Formatters.count(user.following)) · 粉丝 \(Formatters.count(user.follower)) · 硬币 \(Formatters.decimal(user.coin))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
            } else {
                Image(systemName: "person.crop.circle")
                    .font(.system(size: 36))
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(session.loggedIn ? "同步中…" : "未登录")
                        .font(.headline)
                    Text("登录后查看关注动态")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            Button {
                if session.loggedIn {
                    Task { await load(force: true) }
                } else {
                    showLogin = true
                }
            } label: {
                Image(systemName: session.loggedIn ? "arrow.clockwise" : "qrcode")
                    .font(.callout)
            }
            .buttonStyle(.plain)
            .help(session.loggedIn ? "刷新动态" : "扫码登录")

            Button {
                router.openMain()
            } label: {
                Image(systemName: "macwindow")
                    .font(.callout)
            }
            .buttonStyle(.plain)
            .help("返回主界面")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    // MARK: - 动态列表（单列）

    @ViewBuilder
    private var list: some View {
        if isLoading && items.isEmpty {
            // 面板只有 380pt 宽：铺与真实行同构的小骨架，替换整块转圈
            ScrollView(.vertical, showsIndicators: false) {
                MenuBarRowSkeleton()
            }
        } else if let errorMessage, items.isEmpty {
            // 统一走共享的加载失败占位（原先面板里手写了一份，图标/重试样式与别处不同）
            LoadErrorView(message: errorMessage) {
                await load(force: true)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if items.isEmpty {
            EmptyStateView(title: session.loggedIn ? "暂无动态" : "登录后查看关注动态",
                           systemImage: "sparkles")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(spacing: 0) {
                    LazyVStack(spacing: 0) {
                        ForEach(items) { item in
                            MenuBarDynamicRow(item: item) { bvid in
                                router.openVideo(bvid)
                            }
                            Divider()
                                .padding(.leading, 56)
                        }
                    }

                    if !items.isEmpty {
                        LoadMoreFooter(isBusy: isLoadingMore, hasMore: hasMore, failed: loadMoreFailed) {
                            await loadMore()
                        }
                    }
                }
                .padding(.vertical, 6)
            }
            // 接近底部自动预载下一页，与主界面一致的无感连续加载
            .autoLoadMore(threshold: 500) { await loadMore() }
        }
    }

    private func load(force: Bool = false) async {
        guard !isLoading else { return }
        loadToken &+= 1
        let token = loadToken
        if force {
            items = []
            offset = nil
            hasMore = true
            isLoadingMore = false
        }
        hasLoaded = true
        isLoading = true
        errorMessage = nil
        do {
            let data = try await DynamicService().feed()
            guard token == loadToken else { return }
            items = data.items
            offset = data.offset
            hasMore = data.hasMore ?? false
            BiliImages.prefetchDynamic(data.items)
        } catch {
            guard token == loadToken else { return }
            errorMessage = error.localizedDescription
        }
        if token == loadToken {
            isLoading = false
        }
    }

    private func loadMore() async {
        guard !isLoading, !isLoadingMore, hasMore, !items.isEmpty, let offset else { return }
        let token = loadToken
        isLoadingMore = true
        loadMoreFailed = false
        do {
            let data = try await DynamicService().feed(offset: offset)
            guard token == loadToken else { return }
            let fresh = items.appendUnique(data.items)
            self.offset = data.offset
            hasMore = (data.hasMore ?? false) && !fresh.isEmpty
        } catch {
            guard token == loadToken else { return }
            loadMoreFailed = true
        }
        if token == loadToken {
            isLoadingMore = false
        }
    }
}

/// 菜单栏里的紧凑动态行：UP 头像 + 内容；视频动态可点击跳转。
private struct MenuBarDynamicRow: View {
    let item: DynamicItem
    var onOpen: (String) -> Void

    private var author: DynamicItem.ModuleAuthor? { item.modules.moduleAuthor }
    private var dynamic: DynamicItem.ModuleDynamic? { item.modules.moduleDynamic }
    private var archive: DynamicItem.ModuleDynamic.Major.Archive? {
        guard let major = dynamic?.major, major.type == "MAJOR_TYPE_ARCHIVE" else { return nil }
        return major.archive
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                RemoteImage(url: Formatters.https(author?.face ?? ""), variant: .avatar)
                    .frame(width: 26, height: 26)
                    .clipShape(Circle())
                Text(author?.name ?? "未知用户")
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Spacer()
                if let time = author?.pubTime {
                    Text(time)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }

            if let text = dynamic?.desc?.text, !text.isEmpty {
                Text(text)
                    .font(.callout)
                    .lineLimit(3)
                    .textSelection(.enabled)
            }

            if let archive, let bvid = archive.bvid, !bvid.isEmpty {
                Button {
                    onOpen(bvid)
                } label: {
                    HStack(spacing: 10) {
                        RemoteImage(url: Formatters.https(archive.cover ?? ""), variant: .card)
                            .frame(width: 108, height: 62)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(archive.title ?? "")
                                .font(.callout.weight(.medium))
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            if let duration = archive.durationText {
                                Text(duration)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.up.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .padding(8)
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("在应用中打开")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}
