import SwiftUI

struct CommentCardView: View {
    let comment: CommentItem
    let oid: String
    let commentType: Int
    var onReply: ((CommentItem) -> Void)?

    @State private var isExpanded = false
    @State private var replies: [CommentItem] = []
    @State private var replyPage = 0
    @State private var isLoadingReplies = false
    @State private var hasMoreReplies = true
    @State private var replyError: String?
    @State private var lightbox: ImageLightboxItem?

    init(comment: CommentItem,
         oid: String,
         commentType: Int = 1,
         onReply: ((CommentItem) -> Void)? = nil) {
        self.comment = comment
        self.oid = oid
        self.commentType = commentType
        self.onReply = onReply
    }

    init(comment: CommentItem,
         aid: Int,
         onReply: ((CommentItem) -> Void)? = nil) {
        self.init(comment: comment, oid: "\(aid)", commentType: 1, onReply: onReply)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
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

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(comment.member?.uname ?? "匿名用户")
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                        if let level = comment.member?.levelInfo?.currentLevel {
                            Text("Lv.\(level)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if comment.upAction?.like == true {
                            Label("UP 赞了", systemImage: "hand.thumbsup.fill")
                                .font(.caption2)
                                .foregroundStyle(.pink)
                        }
                    }

                    let message = comment.content?.message ?? ""
                    let inlineEmotes = comment.content?.inlineEmotes ?? [:]
                    RichText(text: message, font: .callout, emotes: inlineEmotes)

                    // 仅对正文中未出现的残留表情做底部补充预览，正常行内表情不重复展示
                    let unmatchedEmotes = RichText.unmatchedEmotes(in: message, emotes: inlineEmotes)
                    if !unmatchedEmotes.isEmpty {
                        CommentEmoteStrip(emotes: unmatchedEmotes)
                    }

                    // 若评论含真正多帧动态的大表情贴纸（size >= 2），轻量播放动图
                    AnimatedLargeEmoteStrip(emotes: inlineEmotes)

                    // 评论配图缩略图网格
                    if let pictures = comment.content?.pictures, !pictures.isEmpty {
                        let urls = pictures.prefix(9).compactMap { Formatters.https($0.imgSrc) }
                        CommentPictureGrid(pictures: pictures) { url in
                            let idx = urls.firstIndex(of: url) ?? 0
                            lightbox = ImageLightboxItem(urls: urls.isEmpty ? [url] : urls, initialIndex: idx)
                        }
                    }

                    HStack(spacing: 16) {
                        Text(Formatters.timeAgo(comment.ctime ?? 0))
                        CommentLikeButton(commentType: commentType,
                                          oid: oid,
                                          rpid: comment.rpid,
                                          liked: (comment.action ?? 0) == 1,
                                          likeCount: comment.like ?? 0)
                        if let onReply {
                            Button {
                                onReply(comment)
                            } label: {
                                Label("回复", systemImage: "bubble.right")
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("回复评论")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            if let rcount = comment.rcount, rcount > 0 {
                Button {
                    toggleReplies()
                } label: {
                    Label(isExpanded ? "收起回复" : "\(rcount) 条回复",
                          systemImage: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.leading, 42)
            }

            if isExpanded {
                replyList
            }
        }
        .padding(.vertical, 10)
        .imageLightbox($lightbox)
    }

    @ViewBuilder
    private var replyList: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(replies) { reply in
                ReplyRowView(reply: reply, oid: oid, commentType: commentType, onReply: onReply)
            }

            if isLoadingReplies && replies.isEmpty {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
            } else if let replyError {
                Text(replyError)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("点击重试") {
                    Task { await loadReplies() }
                }
                .font(.caption)
                .buttonStyle(.plain)
            } else if replies.isEmpty {
                Text("暂无回复")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if hasMoreReplies {
                Button {
                    Task { await loadReplies() }
                } label: {
                    if isLoadingReplies {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text("加载更多回复")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.leading, 42)
        .padding(.top, 6)
    }

    private func toggleReplies() {
        withAnimation(.snappy(duration: 0.22)) {
            isExpanded.toggle()
        }
        guard isExpanded else { return }
        if replies.isEmpty {
            // 先用接口返回的内嵌回复预览，立即展示；随后拉取完整列表
            replies = comment.replies ?? []
            replyPage = 0
        }
        if replyPage == 0 && !isLoadingReplies {
            Task { await loadReplies() }
        }
    }

    private func loadReplies() async {
        guard !isLoadingReplies else { return }
        isLoadingReplies = true
        replyError = nil
        do {
            let data = try await CommentService().replies(type: commentType,
                                                          oid: oid,
                                                          root: comment.rpid,
                                                          page: replyPage + 1)
            replies.appendUnique(data.replies)
            replyPage += 1
            let total = data.page?.count ?? comment.rcount ?? 0
            hasMoreReplies = !data.replies.isEmpty && (total > 0 ? replies.count < total : data.replies.count >= 20)
        } catch {
            replyError = error.localizedDescription
        }
        isLoadingReplies = false
    }
}

/// 评论表情条：兜底展示正文中未直接引用的自定义表情贴纸。
private struct CommentEmoteStrip: View {
    let emotes: [InlineEmote]

    var body: some View {
        if !emotes.isEmpty {
            HStack(spacing: 6) {
                ForEach(Array(emotes.prefix(6).enumerated()), id: \.offset) { _, item in
                    let side: CGFloat = item.isLarge ? 36 : 24
                    RemoteImage(url: item.url, variant: .avatar)
                        .frame(width: side, height: side)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .accessibilityLabel(item.text)
                }
            }
        }
    }
}

/// 评论配图缩略图网格：自适应列宽与换行（窄栏自动缩小不溢出），点按看大图。
private struct CommentPictureGrid: View {
    let pictures: [CommentItem.Content.Picture]
    let onTap: (URL) -> Void

    private var columns: [GridItem] {
        // 窄栏（如 macOS/iPad 分栏缩到 280pt）自动缩图并换行，宽栏封顶 104pt 保持清爽比例
        [GridItem(.adaptive(minimum: 64, maximum: 104), spacing: 6)]
    }

    var body: some View {
        let items = Array(pictures.prefix(9))
        if items.count == 1, let single = items.first, let httpsURL = Formatters.https(single.imgSrc) {
            Button {
                onTap(httpsURL)
            } label: {
                RemoteImage(url: httpsURL, variant: .keepAspect)
                    .frame(maxWidth: 180, maxHeight: 140)
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("查看评论配图")
        } else {
            LazyVGrid(columns: columns, alignment: .leading, spacing: 6) {
                ForEach(items) { pic in
                    if let httpsURL = Formatters.https(pic.imgSrc) {
                        Button {
                            onTap(httpsURL)
                        } label: {
                            Color.clear
                                .aspectRatio(1, contentMode: .fit)
                                .overlay {
                                    RemoteImage(url: httpsURL, variant: .keepAspect)
                                }
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("查看评论配图")
                    }
                }
            }
            .frame(maxWidth: 330, alignment: .leading)
        }
    }
}

private struct CommentPicturePreviewSheet: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        BiliModalNavigation {
            ZStack {
                Color.black.ignoresSafeArea()
                RemoteImage(url: url, variant: .keepAspect, contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 420)
        #endif
    }
}

struct ReplyRowView: View {
    let reply: CommentItem
    let oid: String
    let commentType: Int
    var onReply: ((CommentItem) -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            RemoteImage(url: Formatters.https(reply.member?.avatar ?? ""), variant: .avatar)
                .frame(width: 24, height: 24)
                .clipShape(Circle())

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(reply.member?.uname ?? "匿名用户")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    if reply.upAction?.like == true {
                        Label("UP 赞了", systemImage: "hand.thumbsup.fill")
                            .font(.caption2)
                            .foregroundStyle(.pink)
                    }
                    Spacer()
                }

                RichText(text: reply.content?.message ?? "",
                         font: .caption,
                         emotes: reply.content?.inlineEmotes ?? [:])

                HStack(spacing: 12) {
                    Text(Formatters.timeAgo(reply.ctime ?? 0))
                    CommentLikeButton(commentType: commentType,
                                      oid: oid,
                                      rpid: reply.rpid,
                                      liked: (reply.action ?? 0) == 1,
                                      likeCount: reply.like ?? 0)
                    if let onReply {
                        Button("回复") { onReply(reply) }
                            .buttonStyle(.plain)
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
        }
    }
}

/// 评论/回复的点赞按钮：未登录点击唤起登录，登录后乐观更新计数。
struct CommentLikeButton: View {
    let commentType: Int
    let oid: String
    let rpid: Int
    let liked: Bool
    let likeCount: Int

    @EnvironmentObject private var session: SessionStore
    @State private var isLiked: Bool
    @State private var count: Int
    @State private var isBusy = false
    @State private var showLogin = false

    init(commentType: Int = 1, oid: String, rpid: Int, liked: Bool, likeCount: Int) {
        self.commentType = commentType
        self.oid = oid
        self.rpid = rpid
        self.liked = liked
        self.likeCount = likeCount
        _isLiked = State(initialValue: liked)
        _count = State(initialValue: likeCount)
    }

    init(aid: Int, rpid: Int, liked: Bool, likeCount: Int) {
        self.init(commentType: 1, oid: "\(aid)", rpid: rpid, liked: liked, likeCount: likeCount)
    }

    var body: some View {
        Button {
            Task { await toggleLike() }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isLiked ? "hand.thumbsup.fill" : "hand.thumbsup")
                Text(Formatters.count(count))
                    .monospacedDigit()
            }
            .foregroundStyle(isLiked ? Color.pink : Color.secondary)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isLiked ? "取消点赞" : "点赞")
        .accessibilityLabel(isLiked ? "取消点赞评论" : "点赞评论")
        #if os(iOS)
        .biliSensoryFeedback(.impactLight, trigger: isLiked)
        #endif
        .opacity(isBusy ? 0.5 : 1)
        .biliOnChange(of: liked) { _, newValue in
            if !isBusy { isLiked = newValue }
        }
        .biliOnChange(of: likeCount) { _, newValue in
            if !isBusy { count = newValue }
        }
        .sheet(isPresented: $showLogin) { LoginView() }
    }

    private func toggleLike() async {
        guard session.loggedIn else {
            showLogin = true
            return
        }
        guard !isBusy else { return }
        isBusy = true
        let wasLiked = isLiked
        let oldCount = count
        isLiked.toggle()
        count = max(0, oldCount + (isLiked ? 1 : -1))
        do {
            try await CommentService().like(type: commentType, oid: oid, rpid: rpid, liked: isLiked)
        } catch {
            isLiked = wasLiked
            count = oldCount
        }
        isBusy = false
    }
}
