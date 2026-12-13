#if os(iOS)
import SwiftUI
import UIKit

// MARK: - 纯图文动态判定与数据模型

extension DynamicItem {
    /// 是否属于纯图文 / 纯文字动态（非视频投稿、非转发），适合用 App Store「Today」全屏关键帧卡片呈现。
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

/// 触发全屏关键帧展开的载荷：携带源动态与卡片在屏幕坐标系下的精确 `CGRect`。
struct TodayExpandRequest: Identifiable {
    let id: String
    let item: DynamicItem
    let sourceFrame: CGRect

    init(item: DynamicItem, sourceFrame: CGRect) {
        self.id = item.idStr
        self.item = item
        self.sourceFrame = sourceFrame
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

// MARK: - 列表中的 Today 海报卡片（源端）

/// 1:1 App Store「Today」风格动态卡片：
/// - 有配图时采用全出血海报形态（画面铺满整张 22pt 大圆角卡片，底部叠柔和深色渐变 + 标题摘要 + 作者条，与视频中 Royal Kingdom / COD 卡片一致）；
/// - 纯文字动态采用浅色大圆角编辑卡片形态（与视频中 Essential iPad games 卡片一致）；
/// - 点击时精确采集卡片在全局屏幕坐标系下的 `CGRect`，交由全屏关键帧覆盖层从该精确矩形无缝放大至全屏。
struct DynamicTodayFeedCard: View {
    let item: DynamicItem
    let isHiddenForExpansion: Bool
    let onOpen: (DynamicItem, CGRect) -> Void

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var cardFrame: CGRect = .zero

    private var images: [URL] { item.allImageURLs }
    private var posterHeight: CGFloat { horizontalSizeClass == .regular ? 360 : 300 }

    var body: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            onOpen(item, cardFrame)
        } label: {
            DynamicTodayPosterSurface(
                item: item,
                isExpanded: false,
                height: images.isEmpty ? nil : posterHeight
            )
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .shadow(color: .black.opacity(0.14), radius: 16, y: 8)
            .background(
                GeometryReader { geo in
                    Color.clear
                        .onAppear { cardFrame = geo.frame(in: .global) }
                        .onChange(of: geo.frame(in: .global)) { _, newFrame in
                            cardFrame = newFrame
                        }
                }
            )
        }
        .buttonStyle(TodayCardPressStyle())
        // 展开期间隐藏列表原位卡片，避免背后出现双影
        .opacity(isHiddenForExpansion ? 0 : 1)
        .accessibilityAddTraits(.isButton)
    }
}

/// 卡片态与全屏态共用的核心视觉面：确保首帧与末帧每一个元素（主图、渐变、角标、头像、作者、摘要）
/// 都在同一棵视图树里做真正的属性插值，而非生硬的截图淡入淡出。
private struct DynamicTodayPosterSurface: View {
    let item: DynamicItem
    let isExpanded: Bool
    let height: CGFloat?

    private var images: [URL] { item.allImageURLs }
    private var authorName: String { item.modules.moduleAuthor?.name ?? "未知用户" }
    private var pubTime: String { item.modules.moduleAuthor?.pubTime ?? "" }

    var body: some View {
        if let lead = images.first {
            // 有图：App Store Today 全出血海报卡片（底部渐变 + 标题 + 作者条）
            ZStack(alignment: .bottomLeading) {
                RemoteImage(url: lead, variant: .keepAspect)
                    .frame(maxWidth: .infinity)
                    .frame(height: height)
                    .frame(maxHeight: height == nil ? .infinity : nil)
                    .clipped()

                // 上下柔和渐隐：顶部保角标/状态栏可读，底部保白字摘要高对比
                VStack(spacing: 0) {
                    LinearGradient(
                        colors: [.black.opacity(0.32), .clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 90)
                    Spacer(minLength: 0)
                    LinearGradient(
                        colors: [.clear, .black.opacity(0.55), .black.opacity(0.84)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: isExpanded ? 240 : 175)
                }
                .allowsHitTesting(false)

                // 左上角张数 / 栏目胶囊（对齐视频左上角「进行中」毛玻璃标签）
                VStack {
                    HStack {
                        Label(images.count > 1 ? "图文 · \(images.count) 张" : "图文动态",
                              systemImage: images.count > 1 ? "photo.on.rectangle.angled" : "sparkles")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(.ultraThinMaterial, in: Capsule())
                            .environment(\.colorScheme, .dark)
                        Spacer()
                    }
                    .padding(.top, isExpanded ? 54 : 14)
                    .padding(.horizontal, isExpanded ? 22 : 16)
                    Spacer()
                }
                .allowsHitTesting(false)

                // 底部文字与作者条
                VStack(alignment: .leading, spacing: 10) {
                    if let text = item.primaryText, !text.isEmpty {
                        Text(text)
                            .font(isExpanded ? .title3.bold() : .headline.bold())
                            .foregroundStyle(.white)
                            .lineLimit(isExpanded ? 3 : 2)
                            .multilineTextAlignment(.leading)
                            .shadow(color: .black.opacity(0.35), radius: 4, y: 1)
                    }

                    HStack(spacing: 10) {
                        RemoteImage(url: Formatters.https(item.modules.moduleAuthor?.face ?? ""), variant: .avatar)
                            .frame(width: isExpanded ? 40 : 34, height: isExpanded ? 40 : 34)
                            .clipShape(Circle())
                            .overlay(Circle().strokeBorder(.white.opacity(0.35), lineWidth: 1))

                        VStack(alignment: .leading, spacing: 2) {
                            Text(authorName)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            if !pubTime.isEmpty {
                                Text(pubTime)
                                    .font(.caption2)
                                    .foregroundStyle(.white.opacity(0.78))
                            }
                        }

                        Spacer()

                        HStack(spacing: 12) {
                            Label(Formatters.count(item.modules.moduleStat?.like?.count ?? 0),
                                  systemImage: item.modules.moduleStat?.like?.status == true ? "hand.thumbsup.fill" : "hand.thumbsup")
                            Label(Formatters.count(item.modules.moduleStat?.comment?.count ?? 0),
                                  systemImage: "bubble.right")
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.ultraThinMaterial, in: Capsule())
                        .environment(\.colorScheme, .dark)
                    }
                }
                .padding(.horizontal, isExpanded ? 24 : 16)
                .padding(.bottom, isExpanded ? 26 : 16)
            }
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .background(Color.black)
        } else {
            // 纯文字动态：App Store 浅色编辑大卡片形态（类似视频里的 Essential iPad games 卡片）
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    RemoteImage(url: Formatters.https(item.modules.moduleAuthor?.face ?? ""), variant: .avatar)
                        .frame(width: 38, height: 38)
                        .clipShape(Circle())
                    VStack(alignment: .leading, spacing: 2) {
                        Text(authorName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        if !pubTime.isEmpty {
                            Text(pubTime)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Text("动态")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                }

                if let text = item.primaryText, !text.isEmpty {
                    Text(text)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineSpacing(4)
                        .lineLimit(6)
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
                .padding(.top, 4)
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemGroupedBackground))
        }
    }
}

// MARK: - 1:1 关键帧全屏展开覆盖层（iPad 左右分栏 / iPhone 竖屏）

/// 1:1 复刻视频中的 App Store「Today」全屏关键帧展开效果：
/// - 透明 `.fullScreenCover` 承载，完全盖住导航栏与标签栏；
/// - 背景实时同步淡入暗化 + 毛玻璃（对应视频 00:02）；
/// - 卡片从列表中的精确 `sourceFrame`（22pt 圆角）沿着同一条弹簧关键帧曲线平滑放大至全屏（0pt 圆角）；
/// - **iPad 横/宽屏（regular）**：有图动态自动展开为 1:1 App Store 左右 50/50 分栏（左栏固定全出血海报、右栏独立滚动全文 + 多图 + 评论区，完全复刻视频 00:00）；
/// - **iPhone / 窄屏**：顶部全出血海报 + 下方滚动全文与评论区；
/// - 支持右上角悬浮圆形 `×` 按钮与下拉手势交互式缩回原卡片精确位置。
struct DynamicTodayHeroOverlay: View {
    let request: TodayExpandRequest
    let onDismissComplete: () -> Void

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @EnvironmentObject private var session: SessionStore

    @State private var item: DynamicItem
    @State private var isExpanded = false
    @State private var isDismissing = false
    @State private var dragOffset: CGFloat = 0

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

    private let service = DynamicService()
    private let commentService = CommentService()

    private static let openSpring = Animation.spring(response: 0.48, dampingFraction: 0.84)
    private static let closeSpring = Animation.spring(response: 0.42, dampingFraction: 0.88)

    init(request: TodayExpandRequest, onDismissComplete: @escaping () -> Void) {
        self.request = request
        self.onDismissComplete = onDismissComplete
        _item = State(initialValue: request.item)
    }

    private var images: [URL] { item.allImageURLs }
    private var hasHeroImage: Bool { !images.isEmpty }

    var body: some View {
        GeometryReader { screen in
            let fullSize = screen.size
            let useSplit = horizontalSizeClass == .regular && fullSize.width >= 760 && hasHeroImage

            let validSource: CGRect = {
                if request.sourceFrame.width > 40, request.sourceFrame.height > 40 {
                    return request.sourceFrame
                }
                let w = min(fullSize.width - 32, 420)
                return CGRect(x: (fullSize.width - w) / 2, y: fullSize.height * 0.25, width: w, height: 300)
            }()

            let pullProgress = min(max(dragOffset / 240, 0), 1)
            let interactiveScale = isExpanded ? (1 - pullProgress * 0.14) : 1.0
            let currentWidth = isExpanded ? fullSize.width : validSource.width
            let currentHeight = isExpanded ? fullSize.height : validSource.height
            let currentX = isExpanded ? fullSize.width / 2 : validSource.midX
            let currentY = isExpanded ? (fullSize.height / 2 + dragOffset * 0.35) : validSource.midY
            let currentCorner: CGFloat = isExpanded ? (pullProgress * 28) : 22

            ZStack {
                // 1. 背景同步毛玻璃 + 暗化遮罩（复刻视频 00:02 背景虚化过渡）
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .overlay(Color.black.opacity(0.28))
                    .opacity(isExpanded ? Double(1 - pullProgress * 0.7) : 0)
                    .ignoresSafeArea()
                    .onTapGesture {
                        animateClose()
                    }

                // 2. 关键帧变形卡片本体（从精确 sourceFrame 平滑放大到全屏）
                NavigationStack {
                    ZStack(alignment: .topTrailing) {
                        if useSplit {
                            iPadSplitContent(totalWidth: currentWidth,
                                             totalHeight: currentHeight)
                        } else {
                            verticalContent(totalHeight: currentHeight)
                        }

                        // 右上角 App Store 同款圆形关闭按钮
                        Button {
                            animateClose()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(.primary)
                                .frame(width: 34, height: 34)
                                .background(.regularMaterial, in: Circle())
                                .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
                                .frame(width: 44, height: 44)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("关闭")
                        .padding(.top, max(screen.safeAreaInsets.top, 16) + 4)
                        .padding(.trailing, 16)
                        .opacity(isExpanded ? Double(1 - pullProgress) : 0)
                        .scaleEffect(isExpanded ? 1 : 0.6)
                    }
                    .toolbar(.hidden, for: .navigationBar)
                    .navigationDestination(for: UpRoute.self) { route in
                        UpProfileView(mid: route.mid)
                    }
                }
                .frame(width: currentWidth, height: currentHeight)
                .background(Color(uiColor: .systemBackground))
                .clipShape(RoundedRectangle(cornerRadius: currentCorner, style: .continuous))
                .shadow(color: .black.opacity(isExpanded ? 0.22 : 0.14),
                        radius: isExpanded ? 24 : 16,
                        y: isExpanded ? 10 : 8)
                .scaleEffect(interactiveScale)
                .position(x: currentX, y: currentY)
                .gesture(dismissDragGesture)
            }
            .ignoresSafeArea()
        }
        .ignoresSafeArea()
        .onAppear {
            // 下一帧立刻以弹簧关键帧展开至全屏
            withAnimation(Self.openSpring) {
                isExpanded = true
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

    // MARK: - iPad 50/50 分栏全屏（复刻视频 00:00）

    private func iPadSplitContent(totalWidth: CGFloat, totalHeight: CGFloat) -> some View {
        HStack(spacing: 0) {
            // 左半屏：源卡片海报平滑撑满左半屏（固定不动）
            Button {
                if let lead = images.first {
                    previewImageURL = lead
                }
            } label: {
                DynamicTodayPosterSurface(
                    item: item,
                    isExpanded: isExpanded,
                    height: totalHeight
                )
            }
            .buttonStyle(.plain)
            .frame(width: isExpanded ? totalWidth * 0.5 : totalWidth,
                   height: totalHeight)
            .clipped()

            // 右半屏：展开时平滑滑入的独立滚动正文 + 多图 + 完整评论区
            if isExpanded {
                VStack(spacing: 0) {
                    ScrollView {
                        articleDetails(includeTopAuthor: false)
                            .padding(.horizontal, 28)
                            .padding(.top, 56)
                            .padding(.bottom, 28)
                    }
                    .autoLoadMore { await loadMoreComments() }

                    if commentTarget != nil {
                        Divider()
                        commentComposerBar
                    }
                }
                .frame(width: totalWidth * 0.5, height: totalHeight)
                .background(Color(uiColor: .systemBackground))
                .transition(.opacity.combined(with: .move(edge: .trailing)))
            }
        }
    }

    // MARK: - iPhone / 纯文字动态竖向全屏（复刻视频 00:02 → 00:03）

    private func verticalContent(totalHeight: CGFloat) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if hasHeroImage {
                        Button {
                            if let lead = images.first {
                                previewImageURL = lead
                            }
                        } label: {
                            DynamicTodayPosterSurface(
                                item: item,
                                isExpanded: isExpanded,
                                height: isExpanded ? 360 : totalHeight
                            )
                        }
                        .buttonStyle(.plain)
                    } else {
                        Color.clear.frame(height: isExpanded ? 54 : 0)
                    }

                    articleDetails(includeTopAuthor: !hasHeroImage)
                        .frame(maxWidth: 780)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 20)
                        .padding(.top, 20)
                        .padding(.bottom, 28)
                        .opacity(isExpanded ? 1 : 0)
                        .offset(y: isExpanded ? 0 : 18)
                }
            }
            .scrollDisabled(!isExpanded)
            .autoLoadMore { await loadMoreComments() }

            if isExpanded, commentTarget != nil {
                Divider()
                commentComposerBar
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
    }

    // MARK: - 正文、多图网格与评论区

    private func articleDetails(includeTopAuthor: Bool) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            if includeTopAuthor {
                HStack(spacing: 12) {
                    if let mid = item.modules.moduleAuthor?.mid {
                        NavigationLink(value: UpRoute(mid: mid)) {
                            authorHeaderRow
                        }
                        .buttonStyle(.plain)
                    } else {
                        authorHeaderRow
                    }
                    Spacer()
                }
            }

            if let text = item.primaryText, !text.isEmpty {
                RichText(text: text, font: .body, lineSpacing: 5)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if images.count > 1 {
                let rest = Array(images.dropFirst())
                let cols = [GridItem(.adaptive(minimum: 140, maximum: 240), spacing: 10)]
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
            }

            HStack(spacing: 24) {
                DynamicLikeButton(dynamicID: item.idStr,
                                  initialLiked: item.modules.moduleStat?.like?.status ?? false,
                                  initialCount: item.modules.moduleStat?.like?.count ?? 0)
                Label(Formatters.count(item.modules.moduleStat?.comment?.count ?? 0), systemImage: "bubble.right")
                    .foregroundStyle(.secondary)
                Label(Formatters.count(item.modules.moduleStat?.forward?.count ?? 0), systemImage: "arrowshape.turn.up.right")
                    .foregroundStyle(.secondary)
                Spacer()
                if let mid = item.modules.moduleAuthor?.mid, hasHeroImage {
                    NavigationLink(value: UpRoute(mid: mid)) {
                        Label("TA 的主页", systemImage: "person.crop.circle")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                }
            }
            .font(.callout)

            Divider()

            commentSection
        }
    }

    private var authorHeaderRow: some View {
        HStack(spacing: 12) {
            RemoteImage(url: Formatters.https(item.modules.moduleAuthor?.face ?? ""), variant: .avatar)
                .frame(width: 46, height: 46)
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

    // MARK: - 交互式下拉关闭与反向关键帧缩回

    private var dismissDragGesture: some Gesture {
        DragGesture(minimumDistance: 20)
            .onChanged { value in
                guard isExpanded, !isDismissing else { return }
                // 仅响应明显的向下拖拽（不抢水平滑动与向上滚动）
                guard value.translation.height > 0,
                      abs(value.translation.height) > abs(value.translation.width) * 1.4 else {
                    return
                }
                dragOffset = value.translation.height
            }
            .onEnded { value in
                guard isExpanded, !isDismissing else { return }
                if value.translation.height > 110 || value.predictedEndTranslation.height > 260 {
                    animateClose()
                } else {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
                        dragOffset = 0
                    }
                }
            }
    }

    private func animateClose() {
        guard !isDismissing else { return }
        isDismissing = true
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        withAnimation(Self.closeSpring) {
            dragOffset = 0
            isExpanded = false
        }
        // 等反向关键帧精准落回原卡片槽位后再无动画移除透明容器
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(380))
            onDismissComplete()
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
