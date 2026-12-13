#if os(iOS)
import SwiftUI
import UIKit

// MARK: - 纯图文动态判定

extension DynamicItem {
    /// 是否属于纯图文 / 纯文字动态（非视频投稿、非转发），适合用 App Store「Today」全屏放大卡片呈现。
    var isPureTextImagePost: Bool {
        let majorType = modules.moduleDynamic?.major?.type
        if majorType == "MAJOR_TYPE_ARCHIVE" { return false }
        if orig != nil { return false }
        return true
    }

    /// 提取本条动态的所有配图 URL（兼容 `MAJOR_TYPE_DRAW` 与 `MAJOR_TYPE_OPUS`）。
    var allImageURLs: [URL] {
        let major = modules.moduleDynamic?.major
        if let draw = major?.draw {
            return draw.imageURLs.compactMap { $0 }
        }
        if let opus = major?.opus {
            return opus.picsURLs.compactMap { $0 }
        }
        return []
    }

    /// 本条动态主文案（优先正文 desc，其次图文 opus 摘要）。
    var primaryText: String? {
        if let text = modules.moduleDynamic?.desc?.text, !text.isEmpty {
            return text
        }
        if modules.moduleDynamic?.major?.type == "MAJOR_TYPE_OPUS" {
            return modules.moduleDynamic?.major?.opus?.summary?.text
        }
        return nil
    }
}

// MARK: - App Store Today 按压微缩按钮样式

/// 1:1 复刻 App Store「Today」卡片按下瞬间的弹性蓄力微缩手感。
struct TodayCardPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.965 : 1.0)
            .animation(.spring(response: 0.28, dampingFraction: 0.72), value: configuration.isPressed)
    }
}

// MARK: - 列表中的 Today 卡片（源端）

/// 纯图文动态的 App Store「Today」风格大卡片：
/// - 22pt `.continuous` 连续大圆角 + 柔和环境投影；
/// - 有配图时顶部全宽出血主图（多图带液态玻璃角标），底部无缝承接作者、正文摘要与互动读数；
/// - 配合外层 `.matchedTransitionSource(id: item.idStr, in: namespace)`，点击时所有元素如关键帧般平滑放大至全屏。
struct DynamicTodayFeedCard: View {
    let item: DynamicItem
    let namespace: Namespace.ID
    let onOpen: (DynamicItem) -> Void

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var images: [URL] { item.allImageURLs }
    private var heroHeight: CGFloat { horizontalSizeClass == .regular ? 320 : 250 }

    var body: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            onOpen(item)
        } label: {
            cardSurface
        }
        .buttonStyle(TodayCardPressStyle())
        .matchedTransitionSource(id: item.idStr, in: namespace) { source in
            source
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        .accessibilityAddTraits(.isButton)
    }

    private var cardSurface: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let lead = images.first {
                ZStack(alignment: .bottomTrailing) {
                    RemoteImage(url: lead, variant: .keepAspect)
                        .frame(maxWidth: .infinity)
                        .frame(height: heroHeight)
                        .clipped()

                    // 底部柔和渐隐，让图片与下方文字区自然衔接
                    LinearGradient(
                        colors: [.clear, .black.opacity(0.28)],
                        startPoint: .center,
                        endPoint: .bottom
                    )
                    .frame(height: 72)
                    .allowsHitTesting(false)

                    if images.count > 1 {
                        Label("\(images.count) 张", systemImage: "photo.on.rectangle.angled")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(.ultraThinMaterial, in: Capsule())
                            .environment(\.colorScheme, .dark)
                            .padding(12)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    RemoteImage(url: Formatters.https(item.modules.moduleAuthor?.face ?? ""), variant: .avatar)
                        .frame(width: 34, height: 34)
                        .clipShape(Circle())

                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.modules.moduleAuthor?.name ?? "未知用户")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if let time = item.modules.moduleAuthor?.pubTime, !time.isEmpty {
                            Text(time)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer()

                    if images.isEmpty {
                        Text("图文")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.primary.opacity(0.07)))
                    }
                }

                if let text = item.primaryText, !text.isEmpty {
                    Text(text)
                        .font(images.isEmpty ? .body : .callout)
                        .foregroundStyle(.primary)
                        .lineSpacing(3)
                        .lineLimit(images.isEmpty ? 6 : 3)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 18) {
                    Label(Formatters.count(item.modules.moduleStat?.like?.count ?? 0),
                          systemImage: item.modules.moduleStat?.like?.status == true ? "hand.thumbsup.fill" : "hand.thumbsup")
                        .foregroundStyle(item.modules.moduleStat?.like?.status == true ? Color.pink : Color.secondary)
                    Label(Formatters.count(item.modules.moduleStat?.comment?.count ?? 0),
                          systemImage: "bubble.right")
                    Label(Formatters.count(item.modules.moduleStat?.forward?.count ?? 0),
                          systemImage: "arrowshape.turn.up.right")
                    Spacer()
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 2)
            }
            .padding(16)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .shadow(color: .black.opacity(0.12), radius: 14, y: 6)
    }
}

// MARK: - App Store Today 全屏展开详情页（目的端）

/// 1:1 App Store「Today」全屏展开页：
/// - 首帧直接渲染传入的 `initialItem`（零骨架闪烁），使 zoom 放大过程所有元素连续无缝衔接；
/// - 顶部主图全出血延伸至状态栏，带弹性下拉拉伸（stretchy header）；
/// - 右上角悬浮圆形液态玻璃关闭按钮，支持下拉/捏合/点按交互式缩回原卡片位置；
/// - 下方完整承接全文、剩余多图网格、互动栏与完整评论区（热度/时间排序 + 发表/回复评论）。
struct DynamicTodayFullScreenView: View {
    let initialItem: DynamicItem
    let namespace: Namespace.ID

    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @EnvironmentObject private var session: SessionStore

    @State private var item: DynamicItem
    @State private var comments: [CommentItem] = []
    @State private var commentPage = 1
    @State private var commentSort: CommentService.Sort = .hot
    @State private var isLoadingComments = false
    @State private var hasMoreComments = true
    @State private var commentError: String?
    @State private var commentDraft = ""
    @State private var replyTarget: CommentItem?
    @State private var isPostingComment = false
    @State private var showLogin = false
    @State private var postError: String?
    @State private var previewImageURL: URL?
    @State private var bodyRevealed = false

    private let service = DynamicService()
    private let commentService = CommentService()

    init(initialItem: DynamicItem, namespace: Namespace.ID) {
        self.initialItem = initialItem
        self.namespace = namespace
        _item = State(initialValue: initialItem)
    }

    private var images: [URL] { item.allImageURLs }
    private var heroHeight: CGFloat { horizontalSizeClass == .regular ? 440 : 340 }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .topTrailing) {
                VStack(spacing: 0) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            if let lead = images.first {
                                stretchyHeroHeader(url: lead)
                            } else {
                                Color.clear.frame(height: 60)
                            }

                            articleBody
                                .frame(maxWidth: 780)
                                .frame(maxWidth: .infinity)
                                .padding(.horizontal, 18)
                                .padding(.top, 18)
                                .padding(.bottom, 28)
                        }
                    }
                    .ignoresSafeArea(edges: images.isEmpty ? [] : .top)
                    .autoLoadMore { await loadMoreComments() }

                    if commentTarget != nil {
                        Divider()
                        commentComposerBar
                    }
                }
                .background(Color(uiColor: .systemBackground))

                // 右上角 App Store 同款悬浮圆形液态玻璃关闭按钮
                closeButton
                    .padding(.top, 12)
                    .padding(.trailing, 16)
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: UpRoute.self) { route in
                UpProfileView(mid: route.mid)
            }
        }
        .navigationTransition(.zoom(sourceID: initialItem.idStr, in: namespace))
        .onAppear {
            withAnimation(.spring(response: 0.42, dampingFraction: 0.86).delay(0.06)) {
                bodyRevealed = true
            }
        }
        .task {
            await refreshDetailAndComments()
        }
        .sheet(isPresented: Binding(
            get: { previewImageURL != nil },
            set: { if !$0 { previewImageURL = nil } }
        )) {
            if let url = previewImageURL {
                DynamicImagePreview(url: url)
            }
        }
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

    // MARK: - 顶部全出血弹性主图

    private func stretchyHeroHeader(url: URL) -> some View {
        Button {
            previewImageURL = url
        } label: {
            GeometryReader { geo in
                let minY = geo.frame(in: .global).minY
                let extra = max(minY, 0)
                ZStack(alignment: .top) {
                    RemoteImage(url: url, variant: .keepAspect)
                        .frame(width: geo.size.width, height: heroHeight + extra)
                        .clipped()
                        .offset(y: -extra)

                    // 顶部轻暗角：保证状态栏与关闭按钮清晰可读
                    LinearGradient(
                        colors: [.black.opacity(0.36), .clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 110)
                    .offset(y: -extra)
                    .allowsHitTesting(false)
                }
            }
            .frame(height: heroHeight)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("查看大图")
    }

    private var closeButton: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            dismiss()
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(.primary)
                .frame(width: 36, height: 36)
                .glassEffect(.regular.interactive(), in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("关闭")
    }

    // MARK: - 正文、多图与评论区

    private var articleBody: some View {
        VStack(alignment: .leading, spacing: 18) {
            // 作者栏
            HStack(spacing: 12) {
                if let mid = item.modules.moduleAuthor?.mid {
                    NavigationLink(value: UpRoute(mid: mid)) {
                        authorInfoRow
                    }
                    .buttonStyle(.plain)
                } else {
                    authorInfoRow
                }
                Spacer()
            }

            // 正文全文
            if let text = item.primaryText, !text.isEmpty {
                RichText(text: text, font: .body, lineSpacing: 5)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // 其余配图（第 2 张起）以整洁圆角网格呈现
            if images.count > 1 {
                let rest = Array(images.dropFirst())
                let cols = [GridItem(.adaptive(minimum: 150, maximum: 260), spacing: 10)]
                LazyVGrid(columns: cols, spacing: 10) {
                    ForEach(Array(rest.enumerated()), id: \.offset) { _, url in
                        Button {
                            previewImageURL = url
                        } label: {
                            RemoteImage(url: url, variant: .keepAspect)
                                .aspectRatio(4 / 3, contentMode: .fill)
                                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("查看配图")
                    }
                }
                .opacity(bodyRevealed ? 1 : 0)
                .offset(y: bodyRevealed ? 0 : 12)
            }

            // 互动统计栏
            HStack(spacing: 24) {
                DynamicLikeButton(dynamicID: item.idStr,
                                  initialLiked: item.modules.moduleStat?.like?.status ?? false,
                                  initialCount: item.modules.moduleStat?.like?.count ?? 0)
                Label(Formatters.count(item.modules.moduleStat?.comment?.count ?? 0), systemImage: "bubble.right")
                    .foregroundStyle(.secondary)
                Label(Formatters.count(item.modules.moduleStat?.forward?.count ?? 0), systemImage: "arrowshape.turn.up.right")
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .font(.callout)

            Divider()

            // 评论区（随展开柔和浮入）
            commentSection
                .opacity(bodyRevealed ? 1 : 0)
                .offset(y: bodyRevealed ? 0 : 14)
        }
    }

    private var authorInfoRow: some View {
        HStack(spacing: 12) {
            RemoteImage(url: Formatters.https(item.modules.moduleAuthor?.face ?? ""), variant: .avatar)
                .frame(width: 44, height: 44)
                .clipShape(Circle())
            VStack(alignment: .leading, spacing: 3) {
                Text(item.modules.moduleAuthor?.name ?? "未知用户")
                    .font(.headline)
                    .foregroundStyle(.primary)
                if let time = item.modules.moduleAuthor?.pubTime, !time.isEmpty {
                    Text(time)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var commentSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                let count = item.modules.moduleStat?.comment?.count ?? 0
                Text(count > 0 ? "评论 \(Formatters.count(count))" : "评论")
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
                    .frame(maxWidth: .infinity, minHeight: 72)
            } else if let commentError, comments.isEmpty {
                VStack(spacing: 6) {
                    Text(commentError)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button("点击重试") {
                        Task { await loadFirstComments() }
                    }
                    .font(.caption)
                    .buttonStyle(.plain)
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
                        }
                        if comment.id != comments.last?.id {
                            Divider().opacity(0.45)
                        }
                    }
                }

                if hasMoreComments {
                    Button {
                        Task { await loadMoreComments() }
                    } label: {
                        if isLoadingComments {
                            ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                        } else {
                            Text("加载更多评论")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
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
                        ProgressView().controlSize(.small).frame(width: 44, height: 36)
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
    }

    // MARK: - 数据加载

    private var commentTarget: (type: Int, oid: String)? {
        if let basic = item.basic,
           let type = basic.commentType, type > 0,
           let oid = basic.commentIdStr, !oid.isEmpty {
            return (type, oid)
        }
        let major = item.modules.moduleDynamic?.major
        if let drawID = major?.draw?.id {
            return (11, "\(drawID)")
        }
        return (17, item.idStr)
    }

    private func refreshDetailAndComments() async {
        // 先立刻拉评论，同时静默刷新完整动态详情（补全可能被列表截断的长文本/高清图）
        async let detailTask: DynamicItem? = (try? await service.detail(id: item.idStr))?.item
        async let commentsTask: Void = loadFirstComments()
        let (freshItem, _) = await (detailTask, commentsTask)
        if let freshItem {
            item = freshItem
        }
    }

    private func loadFirstComments() async {
        guard let target = commentTarget else {
            hasMoreComments = false
            return
        }
        isLoadingComments = true
        defer { isLoadingComments = false }
        commentError = nil
        do {
            let data = try await commentService.comments(type: target.type,
                                                         oid: target.oid,
                                                         page: 1,
                                                         sort: commentSort)
            comments = []
            let fresh = comments.appendUnique(data.replies)
            hasMoreComments = !fresh.isEmpty
            commentPage = 2
        } catch {
            commentError = error.localizedDescription
        }
    }

    private func loadMoreComments() async {
        guard let target = commentTarget, hasMoreComments, !isLoadingComments else { return }
        isLoadingComments = true
        defer { isLoadingComments = false }
        do {
            let data = try await commentService.comments(type: target.type,
                                                         oid: target.oid,
                                                         page: commentPage,
                                                         pageSize: 20,
                                                         sort: commentSort)
            let fresh = comments.appendUnique(data.replies)
            commentPage += 1
            hasMoreComments = !fresh.isEmpty
        } catch {
            commentError = error.localizedDescription
        }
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
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            if rootId == nil, let created {
                comments.insert(created, at: 0)
            } else {
                await loadFirstComments()
            }
        } catch {
            postError = error.localizedDescription
        }
    }
}
#endif
