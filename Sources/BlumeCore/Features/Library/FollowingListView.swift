import SwiftUI

/// 「我的 → 关注列表」：查看、搜索、管理已关注的 UP 主，点击直达 UP 主页。
struct FollowingListView: View {
    @EnvironmentObject private var session: SessionStore
    @State private var users: [FollowedUser] = []
    @State private var total: Int?
    @State private var page = 0
    @State private var hasMore = true
    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var loadMoreFailed = false
    @State private var loadToken = 0
    @State private var hasLoaded = false
    @State private var errorMessage: String?
    @State private var refreshNotice: RefreshNotice?
    @State private var filterText = ""
    @State private var pendingUnfollow: FollowedUser?
    @State private var actionError: String?
    @State private var showLogin = false

    private var visibleUsers: [FollowedUser] {
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return users }
        return users.filter { user in
            (user.uname ?? "").lowercased().contains(q)
                || (user.sign ?? "").lowercased().contains(q)
        }
    }

    var body: some View {
        BiliRefreshableScrollView {
            await refresh()
        } content: {
            VStack(alignment: .leading, spacing: 12) {
                if !session.loggedIn {
                    VStack(spacing: 14) {
                        BiliContentUnavailable(title: "登录后查看关注列表", systemImage: "person.2", message: nil, actionTitle: nil, action: nil)
                        Button("立即登录") {
                            showLogin = true
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity, minHeight: 260)
                } else {
                    searchBar

                    if isLoading && users.isEmpty {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 48)
                    } else if let errorMessage, users.isEmpty {
                        LoadErrorView(message: errorMessage) {
                            await load()
                        }
                    } else if visibleUsers.isEmpty {
                        BiliContentUnavailable(
                            title: filterText.isEmpty ? "还没有关注任何 UP 主" : "没有找到匹配的 UP 主",
                            systemImage: "person.2",
                            message: nil,
                            actionTitle: nil,
                            action: nil
                        )
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 48)
                    } else {
                        LazyVStack(spacing: 10) {
                            ForEach(visibleUsers) { user in
                                userRow(user)
                            }
                        }

                        if filterText.isEmpty && !users.isEmpty {
                            LoadMoreFooter(isBusy: isLoadingMore, hasMore: hasMore, failed: loadMoreFailed) {
                                await loadMore()
                            }
                        }
                    }
                }
            }
            .contentWidth()
            #if os(iOS)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            #else
            .padding(20)
            #endif
            .nativeScrollAnchor(key: "following",
                                isContentReady: !users.isEmpty)
        }
        .refreshNoticeOverlay($refreshNotice)
        .autoLoadMore {
            if filterText.isEmpty {
                await loadMore()
            }
        }
        .sheet(isPresented: $showLogin) { LoginView() }
        .confirmationDialog(
            "取消关注 \(pendingUnfollow?.uname ?? "该 UP 主")？",
            isPresented: Binding(
                get: { pendingUnfollow != nil },
                set: { if !$0 { pendingUnfollow = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("取消关注", role: .destructive) {
                if let target = pendingUnfollow {
                    Task { await unfollow(target) }
                }
            }
            Button("保留关注", role: .cancel) {}
        }
        .alert("操作失败", isPresented: Binding(
            get: { actionError != nil },
            set: { if !$0 { actionError = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
        .task(id: session.loggedIn) {
            guard session.loggedIn else {
                users = []
                total = nil
                hasLoaded = false
                return
            }
            if !hasLoaded {
                await load()
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            TextField(total.map { "在 \($0) 位关注中搜索…" } ?? "搜索已关注的 UP 主…", text: $filterText)
                .textFieldStyle(.plain)
                .font(.subheadline)
            if !filterText.isEmpty {
                Button {
                    filterText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func userRow(_ user: FollowedUser) -> some View {
        HStack(spacing: 12) {
            BiliLink(value: UpRoute(mid: user.mid)) {
                HStack(spacing: 12) {
                    RemoteImage(url: Formatters.https(user.face ?? ""), variant: .avatar)
                        .frame(width: 44, height: 44)
                        .clipShape(Circle())

                    VStack(alignment: .leading, spacing: 3) {
                        Text(user.uname ?? "未知UP主")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if let sign = user.sign, !sign.isEmpty {
                            Text(sign)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button("已关注") {
                pendingUnfollow = user
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func refresh() async {
        guard session.loggedIn else { return }
        if session.user == nil {
            await session.refreshUser()
        }
        guard let mid = session.user?.mid else { return }
        hasLoaded = true
        loadToken &+= 1
        let token = loadToken
        let hadItems = !users.isEmpty
        isLoading = !hadItems
        isLoadingMore = false
        errorMessage = nil
        do {
            let data = try await RelationService().followings(mid: mid, page: 1, pageSize: 50)
            guard token == loadToken else { return }
            users = data.list
            total = data.total
            page = 1
            hasMore = data.list.count >= 50 && (data.total.map { users.count < $0 } ?? true)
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
        guard !isLoading, session.loggedIn else { return }
        if session.user == nil {
            await session.refreshUser()
        }
        guard let mid = session.user?.mid else { return }
        hasLoaded = true
        isLoading = true
        isLoadingMore = false
        errorMessage = nil
        loadToken &+= 1
        let token = loadToken
        do {
            let data = try await RelationService().followings(mid: mid, page: 1, pageSize: 50)
            guard token == loadToken else { return }
            users = data.list
            total = data.total
            page = 1
            hasMore = data.list.count >= 50 && (data.total.map { users.count < $0 } ?? true)
        } catch {
            guard token == loadToken else { return }
            errorMessage = error.localizedDescription
        }
        if token == loadToken {
            isLoading = false
        }
    }

    private func loadMore() async {
        guard !isLoadingMore, hasMore, !users.isEmpty, let mid = session.user?.mid else { return }
        isLoadingMore = true
        loadMoreFailed = false
        let token = loadToken
        do {
            let nextPage = page + 1
            let data = try await RelationService().followings(mid: mid, page: nextPage, pageSize: 50)
            guard token == loadToken else { return }
            let fresh = users.appendUnique(data.list)
            page = nextPage
            total = data.total ?? total
            hasMore = !fresh.isEmpty && (total.map { users.count < $0 } ?? (data.list.count >= 50))
        } catch {
            if token == loadToken {
                loadMoreFailed = true
            }
        }
        if token == loadToken {
            isLoadingMore = false
        }
    }

    private func unfollow(_ user: FollowedUser) async {
        do {
            try await RelationService().modify(fid: user.mid, follow: false)
            withAnimation(.snappy(duration: 0.22)) {
                users.removeAll { $0.mid == user.mid }
                if let currentTotal = total, currentTotal > 0 {
                    total = currentTotal - 1
                }
            }
        } catch {
            actionError = error.localizedDescription
        }
    }
}
