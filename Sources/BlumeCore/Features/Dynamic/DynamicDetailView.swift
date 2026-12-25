import SwiftUI

/// 动态详情页：展示动态文字内容、图片、引用内容与评论区。
@MainActor
struct DynamicDetailView: View {
    let id: String

    @EnvironmentObject private var session: SessionStore
    @Environment(\.dismiss) private var dismiss
    @State private var item: DynamicItem?
    @State private var showDeleteConfirm = false
    @State private var refreshNotice: RefreshNotice?
    @State private var isLoading = true
    /// 详情请求在途标志（`isLoading` 初值是 true，不能拿来当单飞守卫），见 `VideoDetailView` 同名处。
    @State private var isDetailLoadInFlight = false
    @State private var errorMessage: String?

    @State private var comments: [CommentItem] = []
    @State private var commentPage = 1
    @State private var commentSort: CommentService.Sort = .hot
    @State private var commentLoadToken = 0
    @State private var isLoadingComments = false
    @State private var hasMoreComments = true
    /// 上一次评论请求是否失败（失败时给一行可点重试，不再静默吞掉）。
    @State private var commentError: String?
    @State private var loadMoreFailed = false
    @State private var commentDraft = ""
    @State private var replyTarget: CommentItem?
    @State private var isPostingComment = false
    @State private var showLogin = false
    @State private var postError: String?

    @State private var lightbox: ImageLightboxItem?

    private let service = DynamicService()
    private let commentService = CommentService()

    var body: some View {
        Group {
            if isLoading {
                ScrollView {
                    DynamicDetailSkeleton()
                        .frame(maxWidth: 860)
                        .frame(maxWidth: .infinity)
                        .padding(24)
                }
            } else if let errorMessage {
                LoadErrorView(message: errorMessage) {
                    await load()
                }
            } else if let item {
                content(item)
            }
        }
        .navigationTitle("动态详情")
        // iOS 15 默认会按大标题排版，标题区吃掉近百 pt；压成 inline
        .modifier(InlineNavTitle())
        .toolbar {
            if let item, session.loggedIn,
               let myMid = session.user?.mid, myMid > 0,
               item.modules.moduleAuthor?.mid == myMid {
                ToolbarItem {
                    Button(role: .destructive) {
                        showDeleteConfirm = true
                    } label: {
                        Image(systemName: "trash")
                    }
                    .help("删除动态")
                    .accessibilityLabel("删除动态")
                }
            }
        }
        .confirmationDialog("确定删除这条动态？", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
            Button("删除动态", role: .destructive) {
                Task { await deleteCurrent() }
            }
            Button("取消", role: .cancel) {}
        }
        .refreshNoticeOverlay($refreshNotice)
        .task {
            guard item == nil else { return }
            await load()
        }
        .imageLightbox($lightbox)
        .sheet(isPresented: $showLogin) { LoginView() }
        .alert("发送失败", isPresented: Binding(
            get: { postError != nil },
            set: { if !$0 { postError = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(postError ?? "")
        }
    }

    private func content(_ item: DynamicItem) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    authorHeader(item)
                    if let opusTitle = item.modules.moduleDynamic?.major?.opus?.title, !opusTitle.isEmpty {
                        Text(opusTitle)
                            .font(.title3.bold())
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let text = mainText(item), !text.isEmpty {
                        let dynamicEmotes = item.modules.moduleDynamic?.inlineEmotes ?? [:]
                        RichText(text: text,
                                 font: .body,
                                 lineSpacing: 3,
                                 emotes: dynamicEmotes)
                            .fixedSize(horizontal: false, vertical: true)
                        AnimatedLargeEmoteStrip(emotes: dynamicEmotes, maxCount: 6, stickerSize: 64)
                    }

                    imageArea(item)

                    if let archive = item.modules.moduleDynamic?.major?.archive {
                        DynamicArchiveRow(archive: archive)
                    }

                    if let live = item.modules.moduleDynamic?.major?.resolvedLive {
                        DynamicLiveRow(live: live,
                                       uname: item.modules.moduleAuthor?.name,
                                       face: item.modules.moduleAuthor?.face)
                    }

                    if let orig = item.orig {
                        DynamicQuoteView(origin: orig, opensOrigin: true)
                    }

                    statBar(item)
                    Divider()
                    commentSection(item)
                }
                .frame(maxWidth: 860)
                .frame(maxWidth: .infinity)
                #if os(iOS)
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                #else
                .padding(24)
                #endif
            }
            // 评论同样走自动翻页：滚到接近底部即补下一页，与其余列表页一致
            .autoLoadMore { await loadMoreComments() }

            if commentTarget != nil {
                Divider()
                commentComposerBar
            }
        }
    }

    // MARK: - 内容

    private func authorHeader(_ item: DynamicItem) -> some View {
        HStack(spacing: 12) {
            if let mid = item.modules.moduleAuthor?.mid {
                BiliLink(value: UpRoute(mid: mid)) {
                    RemoteImage(url: Formatters.https(item.modules.moduleAuthor?.face ?? ""), variant: .avatar)
                        .frame(width: 46, height: 46)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
            } else {
                RemoteImage(url: Formatters.https(item.modules.moduleAuthor?.face ?? ""), variant: .avatar)
                    .frame(width: 46, height: 46)
                    .clipShape(Circle())
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(item.modules.moduleAuthor?.name ?? "未知用户")
                    .font(.headline)
                if let time = item.modules.moduleAuthor?.pubTime {
                    Text(time)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
    }

    private func mainText(_ item: DynamicItem) -> String? {
        if let text = item.modules.moduleDynamic?.desc?.text, !text.isEmpty {
            return text
        }
        if item.modules.moduleDynamic?.major?.type == "MAJOR_TYPE_OPUS" {
            return item.modules.moduleDynamic?.major?.opus?.summary?.text
        }
        return nil
    }

    private func imageArea(_ item: DynamicItem) -> some View {
        let urls = imageURLs(of: item)
        if urls.isEmpty {
            return AnyView(EmptyView())
        }
        return AnyView(detailImageGrid(urls))
    }

    private func imageURLs(of item: DynamicItem) -> [URL] {
        let major = item.modules.moduleDynamic?.major
        if let draw = major?.draw {
            return (draw.items ?? []).compactMap { Formatters.https($0.src ?? "") }
        }
        if let opus = major?.opus {
            return (opus.pics ?? []).compactMap { Formatters.https($0.url ?? $0.src ?? "") }
        }
        return []
    }

    private func detailImageGrid(_ urls: [URL]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 200, maximum: 320), spacing: 10)],
                  spacing: 10) {
            ForEach(Array(urls.enumerated()), id: \.offset) { idx, url in
                Button {
                    lightbox = ImageLightboxItem(urls: urls, initialIndex: idx)
                } label: {
                    DynamicImageTile(url: url, cornerRadius: 10)
                }
                .buttonStyle(.plain)
                .help("查看大图")
            }
        }
    }

    private func statBar(_ item: DynamicItem) -> some View {
        let preview = mainText(item)
            ?? item.modules.moduleDynamic?.major?.archive?.title
            ?? item.modules.moduleDynamic?.major?.resolvedLive?.title
            ?? ""
        let target = DynamicRepostTarget(
            id: item.idStr,
            authorName: item.modules.moduleAuthor?.name ?? "未知用户",
            authorAvatar: item.modules.moduleAuthor?.face,
            previewText: preview
        )
        return HStack(spacing: 24) {
            DynamicLikeButton(dynamicID: item.idStr,
                              initialLiked: stat(item)?.like?.status ?? false,
                              initialCount: stat(item)?.like?.count ?? 0)
            Label(Formatters.count(stat(item)?.comment?.count ?? 0), systemImage: "bubble.right")
                .foregroundStyle(.secondary)
            DynamicRepostButton(target: target,
                                initialCount: stat(item)?.forward?.count ?? 0) {
                refreshNotice = .info("已转发")
            }
            .foregroundStyle(.secondary)
            Spacer()
        }
        .font(.callout)
    }

    private func deleteCurrent() async {
        guard let item else { return }
        do {
            try await DynamicService().delete(dynamicID: item.idStr)
            RefreshHaptics.succeeded()
            dismiss()
        } catch {
            postError = error.localizedDescription
        }
    }

    private func stat(_ item: DynamicItem) -> DynamicItem.ModuleStat? {
        item.modules.moduleStat
    }

    // MARK: - 评论区

    @ViewBuilder
    private func commentSection(_ item: DynamicItem) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("评论 \(commentCountText(item))")
                    .font(.title3.weight(.semibold))
                Spacer()
                Picker("排序", selection: $commentSort) {
                    ForEach(CommentService.Sort.allCases) { sort in
                        Text(sort.title).tag(sort)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 144)
                .onChange(of: commentSort) { _, _ in
                    Task { await loadFirstComments() }
                }
            }

            if isLoadingComments && comments.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else if let commentError, comments.isEmpty {
                // 与视频页一致：错误文案 + 可点重试（原先 catch 里直接 hasMoreComments=false，静默失败）
                VStack(spacing: 6) {
                    Text(commentError)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button("点击重试") {
                        Task { await loadFirstComments() }
                    }
                    .font(.caption)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 60)
            } else if comments.isEmpty {
                Text("暂无评论")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 60)
            } else {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(comments) { comment in
                        if let target = commentTarget {
                            CommentCardView(comment: comment, oid: target.oid, commentType: target.type) { targetComment in
                                replyTarget = targetComment
                            }
                        } else {
                            DynamicCommentRowView(comment: comment)
                        }
                        if comment.id != comments.last?.id {
                            Divider()
                        }
                    }
                }

                if hasMoreComments {
                    Button {
                        Task { await loadMoreComments() }
                    } label: {
                        if isLoadingComments {
                            ProgressView()
                                .controlSize(.small)
                                .frame(maxWidth: .infinity)
                        } else if loadMoreFailed {
                            Text("加载失败，点击重试")
                                .frame(maxWidth: .infinity)
                                .foregroundStyle(.orange)
                        } else {
                            Text("加载更多评论")
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
                }
            }
        }
    }

    private func commentCountText(_ item: DynamicItem) -> String {
        let count = stat(item)?.comment?.count ?? 0
        return count > 0 ? Formatters.count(count) : ""
    }

    /// 评论定位：优先用接口下发的 basic 信息；缺失时按动态类型兜底。
    private var commentTarget: (type: Int, oid: String)? {
        guard let item else { return nil }
        if let basic = item.basic,
           let type = basic.commentType, type > 0,
           let oid = basic.commentIdStr, !oid.isEmpty {
            return (type, oid)
        }
        let major = item.modules.moduleDynamic?.major
        if let aid = major?.archive?.aid, !aid.isEmpty {
            return (1, aid)
        }
        if let drawID = major?.draw?.id {
            return (11, "\(drawID)")
        }
        return (17, item.idStr)
    }

    // MARK: - 加载

    private func load() async {
        guard !isDetailLoadInFlight else { return }
        isDetailLoadInFlight = true
        isLoading = true
        errorMessage = nil
        do {
            let data = try await service.detail(id: id)
            item = data.item
            if item == nil {
                errorMessage = "动态不存在或已删除"
            }
            commentPage = 1
            comments = []
            hasMoreComments = true
            await loadFirstComments()
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
        isDetailLoadInFlight = false
    }

    private var commentComposerBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let target = replyTarget {
                HStack(spacing: 6) {
                    Text("回复 @\(target.member?.uname ?? "用户")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        replyTarget = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("取消回复")
                }
                .padding(.horizontal, 14)
                .padding(.top, 6)
            }
            HStack(spacing: 8) {
                TextField(replyTarget == nil ? "发一条友善的评论…" : "输入回复内容…",
                          text: $commentDraft,
                          axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                    )
                    .onSubmit {
                        Task { await submitComment() }
                    }

                Button {
                    Task { await submitComment() }
                } label: {
                    if isPostingComment {
                        ProgressView().controlSize(.small)
                            .frame(width: 44, height: 36)
                    } else {
                        Text("发送")
                            .font(.callout.weight(.semibold))
                            .padding(.horizontal, 12)
                            .frame(minHeight: 36)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isPostingComment || commentDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .frame(maxWidth: 860)
        .frame(maxWidth: .infinity)
    }

    private func submitComment() async {
        guard session.loggedIn else {
            showLogin = true
            return
        }
        guard let target = commentTarget else { return }
        let trimmed = commentDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isPostingComment else { return }
        isPostingComment = true
        defer { isPostingComment = false }
        let rootId = replyTarget?.rpid
        do {
            let created = try await commentService.post(type: target.type,
                                                        oid: target.oid,
                                                        message: trimmed,
                                                        root: rootId,
                                                        parent: rootId)
            commentDraft = ""
            replyTarget = nil
            if rootId == nil, let created {
                comments.insert(created, at: 0)
            } else {
                await loadFirstComments()
            }
        } catch {
            postError = error.localizedDescription
        }
    }

    private func loadFirstComments() async {
        guard let target = commentTarget else {
            hasMoreComments = false
            return
        }
        commentLoadToken &+= 1
        let token = commentLoadToken
        let sort = commentSort
        isLoadingComments = true
        commentError = nil
        do {
            let data = try await commentService.comments(type: target.type,
                                                         oid: target.oid,
                                                         page: 1,
                                                         sort: sort)
            guard token == commentLoadToken, !Task.isCancelled else { return }
            comments = []
            let fresh = comments.appendUnique(data.replies)
            hasMoreComments = !fresh.isEmpty
            commentPage = 2
        } catch is CancellationError {
            return
        } catch {
            guard token == commentLoadToken, !Task.isCancelled else { return }
            commentError = error.localizedDescription
        }
        if token == commentLoadToken {
            isLoadingComments = false
        }
    }

    private func loadMoreComments() async {
        guard let target = commentTarget, hasMoreComments, !isLoadingComments else { return }
        let token = commentLoadToken
        let sort = commentSort
        isLoadingComments = true
        loadMoreFailed = false
        do {
            let data = try await commentService.comments(type: target.type,
                                                         oid: target.oid,
                                                         page: commentPage,
                                                         pageSize: 20,
                                                         sort: sort)
            guard token == commentLoadToken, !Task.isCancelled else { return }
            let fresh = comments.appendUnique(data.replies)
            commentPage += 1
            // 空页或全重复即到底（/x/v2/reply 配合 nohot=1 单页可能少于 20 条，不能用 >= 20 过早截断）
            hasMoreComments = !fresh.isEmpty
        } catch {
            guard token == commentLoadToken, !Task.isCancelled else { return }
            if comments.isEmpty {
                commentError = error.localizedDescription
            } else {
                loadMoreFailed = true
            }
        }
        if token == commentLoadToken {
            isLoadingComments = false
        }
    }
}

/// 动态评论行（仅展示）。
struct DynamicCommentRowView: View {
    let comment: CommentItem

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Group {
                if let mid = Int(comment.member?.mid ?? "") {
                    BiliLink(value: UpRoute(mid: mid)) {
                        RemoteImage(url: Formatters.https(comment.member?.avatar ?? ""), variant: .avatar)
                            .frame(width: 32, height: 32)
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                } else {
                    RemoteImage(url: Formatters.https(comment.member?.avatar ?? ""), variant: .avatar)
                        .frame(width: 32, height: 32)
                        .clipShape(Circle())
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(comment.member?.uname ?? "匿名用户")
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Text(Formatters.timeAgo(comment.ctime ?? 0))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Spacer()
                }

                RichText(text: comment.content?.message ?? "",
                         font: .callout,
                         emotes: comment.content?.inlineEmotes ?? [:])

                HStack(spacing: 14) {
                    Label(Formatters.count(comment.like ?? 0), systemImage: "hand.thumbsup")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}
