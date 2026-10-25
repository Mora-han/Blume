import SwiftUI

enum FavoriteBehavior: String, CaseIterable, Identifiable {
    case defaultFolder, ask
    var id: String { rawValue }
    var label: String { self == .defaultFolder ? "默认收藏夹" : "每次选择" }
}

struct FavoritePickerView: View {
    let folders: [FavFolder]
    let onSelect: (FavFolder) -> Void
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("选择收藏夹").font(.headline)
            // 收藏夹可以有几十个，必须能滚动，否则靠后的收藏夹和「取消」会被裁掉够不到
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(folders) { folder in
                        Button {
                            onSelect(folder)
                        } label: {
                            HStack {
                                Text(folder.title ?? "未命名")
                                Spacer()
                                if let count = folder.mediaCount {
                                    Text("\(count)").foregroundStyle(.secondary)
                                }
                            }
                            // 44pt 行高，手机上更好点
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 380)
            Button("取消") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(24)
        // 375pt 宽的机型上固定 360pt 会横向溢出
        .frame(maxWidth: 360)
    }
}

/// 视频展示模式（设置项）：卡片 / 单列列表 / 两列列表，全局统一生效。
enum VideoDisplayMode: String, CaseIterable, Identifiable {
    case card
    case list
    case list2

    var id: String { rawValue }

    var label: String {
        switch self {
        case .card: return "卡片"
        case .list: return "列表"
        case .list2: return "两列列表"
        }
    }
}

/// 按全局显示模式统一布局：卡片网格 / 单列列表 / 两列列表。
/// 各页面只需提供卡片与行两种内容，容器与切换逻辑统一由这里处理。
struct VideoFeedLayout<CardContent: View, RowContent: View>: View {
    var mode: VideoDisplayMode
    /// 强制单列卡片（编辑态用）：收藏 / 历史 / 稍后再看的「编辑」会在每项左侧插一个
    /// 44pt 删除按钮，双列下卡片只剩 ~117pt，标题会被压成竖条。编辑时先退回单列。
    var forceSingleColumnCards: Bool
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    /// 卡片一行一个 / 一行两个（设置项，见 `IOSSettingsView`）。
    @AppStorage(SettingsShared.cardTwoColumnKey) private var twoColumnCards = false
    @ViewBuilder var cardContent: CardContent
    @ViewBuilder var rowContent: RowContent

    init(mode: VideoDisplayMode,
         forceSingleColumnCards: Bool = false,
         @ViewBuilder cardContent: () -> CardContent,
         @ViewBuilder rowContent: () -> RowContent) {
        self.mode = mode
        self.forceSingleColumnCards = forceSingleColumnCards
        self.cardContent = cardContent()
        self.rowContent = rowContent()
    }

    /// 双列列表在 iPhone 宽度下放不下：`MediaListRow` 的封面本身固定 132pt，
    /// 加间距与内边距后每列需要 ~170pt，而 iPhone 竖屏减去页面 `padding(20)` 后
    /// 单列只剩 ~170pt、两列各 ~85pt —— 标题/UP 主/播放量会被压成一条竖线。
    /// 所以紧凑宽度下把 `.list2` 降级成单列，而不是照常渲染。
    private var effectiveMode: VideoDisplayMode {
        if mode == .list2, horizontalSizeClass == .compact { return .list }
        return mode
    }

    /// 是否按「一行两个」排卡片。
    ///
    /// 只在紧凑宽度生效：iPad / Mac 的 `adaptive` 网格本来就随窗口宽度给出 2~4 列，
    /// 锁成两列会让 980pt 的内容区只铺一半。iPhone 竖屏单列每张卡 ~335pt 宽、
    /// 一屏只放得下一张半，换成两列后每张 ~161pt，同样是 16:9 封面，一屏能看到 3~4 个。
    private var usesTwoColumnCards: Bool {
        !forceSingleColumnCards && twoColumnCards && horizontalSizeClass == .compact
    }

    /// 卡片网格列定义：两列时两张等宽卡，否则沿用按宽度自适应的原逻辑。
    private var cardColumns: [GridItem] {
        guard usesTwoColumnCards else {
            return [GridItem(.adaptive(minimum: 230), spacing: 16)]
        }
        return [GridItem(.flexible(), spacing: 12),
                GridItem(.flexible(), spacing: 12)]
    }

    var body: some View {
        switch effectiveMode {
        case .card:
            // 网格必须显式占满可用宽度：`GridItem(.adaptive)` 是按**提议宽度**算列数的，
            // 父容器若只给出「子视图自己想要的宽度」（比如 `VStack(alignment: .leading)`
            // 里放了横向 chips 的收藏页），列数就会比首页少一列——同一套卡片网格在
            // 「我的」比首页每行少几个，就是这么来的。首页的容器是 `VStack(spacing: 0)`
            // 能把全宽传下来，收藏/历史/稍后再看传不下来。
            // 另外原先 `maximum: 320` 把单列压到 320pt：iPhone 可用宽 362pt 时
            // 一行放不下两列（2×230+16 > 362），单列又被 320 封顶，于是右边空 42pt、
            // 一行「没铺满」。去掉上限后单列直接铺满整行；多列时列数仍由
            // `minimum: 230` 决定，宽度不受影响。
            LazyVGrid(columns: cardColumns, spacing: usesTwoColumnCards ? 12 : 16) {
                cardContent
            }
            .frame(maxWidth: .infinity)
            // 卡片据此收小字号与内边距（见 `VideoCardView`）：两列下只有 ~161pt 宽，
            // 沿用单列的 16pt 标题会把每行压到 6~7 个字。
            .environment(\.videoCardCompact, usesTwoColumnCards)
        case .list:
            LazyVStack(spacing: 12) {
                rowContent
            }
        case .list2:
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                                GridItem(.flexible(), spacing: 12)],
                      spacing: 12) {
                rowContent
            }
        }
    }
}

/// 列表项外层的「编辑」包装：编辑模式下在项首显示一个删除按钮，否则只是一个
/// 正常的 `NavigationLink`。
///
/// 收藏 / 历史 / 稍后再看这些页都是自定义 `ScrollView` + `LazyVStack`/`LazyVGrid`
/// 排版，塞不进 `List`，所以拿不到系统的 `.swipeActions`。这里用一个显式的
/// 「编辑」开关 + 项首删除按钮替代：比长按 `contextMenu` 可发现得多，
/// 而且卡片 / 单列 / 双列三种排版都能用。
struct EditableFeedItem<Content: View>: View {
    var isEditing: Bool
    var onDelete: () -> Void
    @ViewBuilder var content: Content

    init(isEditing: Bool, onDelete: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.isEditing = isEditing
        self.onDelete = onDelete
        self.content = content()
    }

    var body: some View {
        HStack(spacing: 0) {
            if isEditing {
                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "minus.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.red)
                        // 44pt 的点击热区，并让整块区域都可点
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            content
                // 编辑时禁用内部导航链接，避免误触进详情
                .disabled(isEditing)
        }
    }
}

/// 布局宽度基数：同一个数字被多处布局判据引用时，只留这一份出处。
enum LayoutMetrics {
    /// 内容区宽度上限，`contentWidth()` 的字面来源。
    /// 播放页判断「单栏两侧留白是否过多」（要不要切两栏）时也用它算画面实际宽度——
    /// 窗口够宽时画面是被这条上限卡住的，不减去它就会把留白算少、该切两栏时不切。
    static let contentMaxWidth: CGFloat = 980
}

/// 内容区统一宽度：上限 980pt、可用宽度内占满（居中），窄屏顶到边。
///
/// 这两行 frame 在 16 个页面里各写了一遍（`.frame(maxWidth: 980)` 紧跟
/// `.frame(maxWidth: .infinity)`），收口成一个修饰符；顺序不能反——先限宽
/// 再占满，否则限宽会被 `.infinity` 覆盖、内容区永远只有 980 而不居中。
extension View {
    func contentWidth(alignment: Alignment = .center) -> some View {
        frame(maxWidth: LayoutMetrics.contentMaxWidth)
            .frame(maxWidth: .infinity, alignment: alignment)
    }
}

/// 翻页「去重追加」：把新一页里与已有项重复的过滤掉再追加，返回真正新增的那批。
///
/// 这段 `Set(map(\.id))` + `filter` + `append` 的组合在 12 个列表页里各抄了一份
/// （推荐/热门/直播/动态/搜索/收藏/历史/稍后再看/UP 主页/菜单栏面板/两处评论列表），
/// 收口成一个方法，调用点只需一行，也顺带保证「有新增才算还有下一页」的判据一致。
extension Array where Element: Identifiable {
    @discardableResult
    mutating func appendUnique<S: Sequence>(_ newElements: S) -> [Element] where S.Element == Element {
        let seen = Set(map(\.id))
        let fresh = newElements.filter { !seen.contains($0.id) }
        append(contentsOf: fresh)
        return fresh
    }
}

/// 列表底部加载指示：只在真正请求时显示“加载中”，空闲时保持透明占位；
/// 没有更多内容时显示“没有更多内容了”作为到达末尾的反馈；
/// 翻页失败时显示可点的一行“加载失败，点按重试”。
///
/// `failed` 由调用方显式传入（各页在 catch 里置位、开始下一次请求时清掉）：
/// 之前这里对失败完全静默，只有一块透明占位，移动网络下用户只能靠反复下拉
/// 才发现「底部加载没反应了」。
struct LoadMoreFooter: View {
    var isBusy: Bool
    var hasMore: Bool
    var failed = false
    /// 「加载失败，点按重试」的回调。历史上这里曾有 `onLoad` 与 `onRetry` 两个闭包，
    /// 但 `onLoad` 自 v1.9.11 起已无任何调用方（翻页只走 `autoLoadMore` 或手动点按钮），
    /// 9 个调用点传的又是同一个闭包 —— 合并成一个 `action`。
    var action: () async -> Void

    var body: some View {
        if hasMore {
            if isBusy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("加载中…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
            } else if failed {
                Button {
                    Task { await action() }
                } label: {
                    Label("加载失败，点按重试", systemImage: "arrow.clockwise")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        // 一行也要有 44pt 的点击高度
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                // 透明占位，只撑高度。
                //
                // 这里曾经挂了 `.onAppear { onLoad() }`「兜底触发」——但加载中/加载完
                // 会让这个占位反复销毁重建，onAppear 于是自己循环：一次搜索能连翻几十页、
                // 推荐流每 400ms 打一个请求，正是把 B 站搜索撞进限流窗口的元凶。
                // 现在翻页只走 `autoLoadMore`（有「滚动过 + 单飞 + 配额」三道闸门），
                // 或用户手动点底部按钮。
                Color.clear
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
            }
        } else {
            Text("没有更多内容了")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
        }
    }
}

extension View {
    /// 滚动接近底部时自动加载下一页：剩余可滚动距离不足 threshold 即触发。
    ///
    /// 三道闸门缺一不可（曾经的实现只有 `remaining < threshold`，实测一次搜索能
    /// 连翻 50 页、推荐流每 400ms 打一个请求——请求风暴正是把 B 站搜索限流撞开的
    /// 直接原因）：
    ///
    /// 1. **必须滚动过**（offset > 0）：停在顶部时 `remaining` 天然偏小，不设这道
    ///    闸门就会在首屏加载完后不停预取；
    /// 2. **单飞**：一次只允许一个加载在途，几何变化连发也不会排队堆请求；
    /// 3. **配额**：一次连续贴底最多自动补 5 页，翻页成功会把这一格还回去。
    ///
    /// 第 3 道的重置判据曾经是「remaining 回到阈值以上」——这正是「下拉到一定程度
    /// 就到头了」的根因：一路拖到底、不往回滚时，每翻一页追加的内容又把 remaining
    /// 推高到阈值以上，于是配额永远清不掉，补满 5 页后闸门**永久**关闭；底部随即
    /// 显示「没有更多内容了」，其实后面还有几十页。现在改成：
    /// - 只在**真正离开底部**（remaining 超过阈值 + 一屏）才整体清零；
    /// - 翻页有结果就把预算还回去，用户还在底部就继续补，请求风暴由「单飞」挡住。
    /// - Parameter enabled: 传 `false` 时完全不挂（同一个评论区可能同时存在两个
    ///   滚动容器，比如单栏左列与两栏右栏；只让真正装着评论的那个去翻页）。
    func autoLoadMore(threshold: CGFloat = 2000,
                      enabled: Bool = true,
                      load: @escaping () async -> Void) -> some View {
        modifier(AutoLoadMoreModifier(threshold: threshold, enabled: enabled, load: load))
    }
}

private struct AutoLoadMoreModifier: ViewModifier {
    let threshold: CGFloat
    let enabled: Bool
    let load: () async -> Void

    /// 一次连续贴底最多自动补几页（`contentSize` 报错时的兜底闸门）。
    private static let autoBudget = 5

    @State private var inFlight = false
    /// 本轮连续贴底已经用掉的预算格数。
    @State private var autoCount = 0
    /// 在途那一页发起时的内容高度。`nil` = 当前没有待核对的翻页。
    @State private var pendingContent: CGFloat?

    private struct Signal: Equatable {
        let remaining: CGFloat
        let offset: CGFloat
        let content: CGFloat
        let container: CGFloat
    }

    func body(content: Content) -> some View {
        content
            // 新系统走原生 `onScrollGeometryChange`；iOS 15~17 由兼容层观察最近的
            // UIScrollView 给出同一份几何（见 `Support/Compatibility.swift`）。
            .biliOnScrollGeometry(of: Signal.self) { geometry in
                Signal(
                    remaining: geometry.contentSize.height - geometry.contentOffset.y - geometry.containerSize.height,
                    offset: geometry.contentOffset.y,
                    content: geometry.contentSize.height,
                    container: geometry.containerSize.height
                )
            } action: { _, signal in
                guard enabled else { return }
                // 核对上一页：真的翻出了内容就把那一格预算还回去。
                //
                // 必须在几何回调里核对，不能在 `Task` 里 `await load()` 之后读
                // `@State`：那样读到的是闭包捕获的旧值，归还从不生效（实测
                // `autoCount` 一路涨到 5，第 6 页起静默停住）。几何回调与
                // `inFlight` 走同一套状态读写，可靠。
                if let before = pendingContent {
                    pendingContent = nil
                    if signal.content > before + 1 { autoCount = max(0, autoCount - 1) }
                }
                // 真离开底部（往回滚出一屏以上）才把配额整体清零。
                // 绝不能用「remaining 变大」当判据：翻页成功本身就会让它变大，
                // 那样配额永远清不掉——正是「下拉到一定程度就到头了」的根因。
                if signal.remaining >= threshold + signal.container {
                    autoCount = 0
                }
                // 「贴近底部」= 用户滚动过，或内容整个塞得下视口（最后几条不足一屏时
                // 也能自然补页）。停在顶部且内容比视口长时绝不触发——那正是风暴入口。
                let nearBottom = signal.offset > 0 || signal.content <= signal.container + 1
                guard signal.remaining < threshold,
                      nearBottom,
                      !inFlight,
                      autoCount < Self.autoBudget else { return }
                inFlight = true
                autoCount += 1
                // 记下发起时的内容高度，下一次几何回调据此判断这页是否成功。
                // 失败的页会真的消耗一格预算：绝不在失败后立刻重试，那会对着
                // 限流中的接口打连环请求（本模块历史上最严重的问题）。
                pendingContent = signal.content
                Task {
                    await load()
                    inFlight = false
                }
            }
    }
}

/// 统一的“需要登录”占位视图。
struct LoginRequiredView: View {
    let title: String
    let systemImage: String
    let message: String
    @Binding var showLogin: Bool

    var body: some View {
        BiliContentUnavailable(title: title,
                               systemImage: systemImage,
                               message: message,
                               actionTitle: "扫码登录") {
            showLogin = true
        }
    }
}

/// 统一的「空」占位视图。
///
/// 各列表页原先各写各的：裸 `Text("暂无…")` + `frame(minHeight:)`（高度还各不相同），
/// 或自拼一份 `Image + Text`。这里收口成与 `LoadErrorView` / `LoginRequiredView`
/// 同一套占位版式（新系统 `ContentUnavailableView`，旧系统同版式自绘）——图标 + 标题
/// + 可选说明，两端一致。
struct EmptyStateView: View {
    let title: String
    var systemImage = "tray"
    var message: String?

    var body: some View {
        BiliContentUnavailable(title: title, systemImage: systemImage, message: message)
    }
}

/// 统一的列表加载失败占位视图（带重试）。
struct LoadErrorView: View {
    let message: String
    var retry: () async -> Void

    var body: some View {
        BiliContentUnavailable(title: "加载失败",
                               systemImage: "wifi.exclamationmark",
                               message: message,
                               actionTitle: "重试") {
            Task { await retry() }
        }
    }
}

/// 流式换行布局：子视图自左向右排布，超出可用宽度自动换行。
///
/// 两档实现，调用点（标签 chips、最近搜索）完全不用改：
/// - iOS 16+ / macOS：走 `Layout` 协议（原生、参与布局、无需回写状态）；
/// - iOS 15：`Layout` 协议不存在，改用 `_VariadicView` 逐子视图测量后按行重排，
///   排版规则与原生版逐条一致（同样的 `spacing` 与「放不下就换行」）。
struct FlowLayout: View {
    var spacing: CGFloat = 8
    @ViewBuilder var content: () -> AnyView

    init<Content: View>(spacing: CGFloat = 8, @ViewBuilder content: @escaping () -> Content) {
        self.spacing = spacing
        self.content = { AnyView(content()) }
    }

    var body: some View {
        if #available(iOS 16.0, macOS 13.0, *), BiliCompat.hasModern(.modernLayout) {
            NativeFlowLayout(spacing: spacing, content: content)
        } else {
            LegacyFlowLayout(spacing: spacing, content: content)
        }
    }
}

/// iOS 16+ / macOS：原生 `Layout` 实现。
@available(iOS 16.0, macOS 13.0, *)
private struct NativeFlowLayout: View {
    var spacing: CGFloat = 8
    let content: () -> AnyView

    var body: some View {
        NativeFlowLayoutRep(spacing: spacing) { content() }
    }
}

@available(iOS 16.0, macOS 13.0, *)
private struct NativeFlowLayoutRep: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxWidth.isFinite ? maxWidth : 0, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

/// iOS 15：`_VariadicView` 版换行布局。
///
/// 每个子视图先用一个隐藏的量尺测出自身尺寸（`fixedSize` 后取宽度），再按同一套
/// 规则分行。量尺与渲染是同一批子视图实例，`@State`/`@Environment` 都跟着走，
/// 不会出现「量的是 A、画的是 B」。
///
/// **可用宽度必须用 `.background` 里的量尺取，不能套一层 `GeometryReader`**：
/// `GeometryReader` 没有内在尺寸，它会把父级给的可用高度整块吃掉——放在
/// `ScrollView` 的内容里就是「标签下面拖出整整一屏空白」，而且它连宽度都不上报给
/// 排版，首帧分行必然算错。`.background` 不参与父级的尺寸提议，量到宽度却不撑高度。
private struct LegacyFlowLayout: View {
    var spacing: CGFloat = 8
    let content: () -> AnyView

    /// 测出来的内容高度。`GeometryReader` 自己没有内在高度，会吃掉父级给的**全部**
    /// 可用高度——放在 `ScrollView` 里就是标签下面拖出整整一屏空白，同时把后面的
    /// 评论挤出可视区、压成一行（「简介区域一大段空白」「评论只显示一行」两个
    /// 现象是同一个根因）。所以这里把真实高度量回来再写进 `frame(height:)`。
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        GeometryReader { proxy in
            // 宽度取 `GeometryReader` 的提议宽度：它由父级给出，与内容是否溢出无关。
            _VariadicView.Tree(LegacyFlowRoot(spacing: spacing, available: proxy.size.width)) {
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                // 这里量的是**行堆栈自身**的高度，正是我们要的那一维；
                // 宽度不参与，所以不存在「越量越宽」的自我循环。
                GeometryReader { inner in
                    Color.clear.preference(key: LegacyFlowHeightKey.self, value: inner.size.height)
                }
            }
        }
        // 首帧还没有测量值时先占 1pt：绝不占用整屏，测到后立刻长到真实高度。
        .frame(height: contentHeight > 0 ? contentHeight : 1)
        .onPreferenceChange(LegacyFlowHeightKey.self) { contentHeight = $0 }
    }
}

private struct LegacyFlowHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct LegacyFlowRoot: _VariadicView.MultiViewRoot {
    var spacing: CGFloat
    var available: CGFloat

    func body(children: _VariadicView.Children) -> some View {
        let items = Array(children)
        // 行高按内容自撑：每行用 HStack 排，整体套 VStack，宽度约束来自父级。
        return LegacyFlowRows(spacing: spacing, available: available, items: items)
    }
}

/// 逐条测量宽度后分行。宽度用「放在 10000pt 宽度里量」的方式取得，
/// 与 `sizeThatFits(.unspecified)` 语义一致（不受父级挤压）。
private struct LegacyFlowRows: View {
    var spacing: CGFloat
    var available: CGFloat
    let items: [_VariadicView.Children.Element]

    @State private var widths: [Int: CGFloat] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            ForEach(rows.indices, id: \.self) { rowIndex in
                HStack(spacing: spacing) {
                    ForEach(rows[rowIndex], id: \.self) { index in
                        items[index]
                            .fixedSize()
                            .background {
                                GeometryReader { geo in
                                    Color.clear
                                        .onAppear { record(index, geo.size.width) }
                                        .onChange(of: geo.size.width) { newWidth in
                                            record(index, newWidth)
                                        }
                                }
                            }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 分行：可用宽度还没量到（首帧）时先全部排进一行，量到后下一帧立刻重排。
    ///
    /// 这里不能用「宽度 0」硬算：0 宽的项会让 `x + width > available` 从第二项起
    /// 恒成立，首帧会渲染成一列（每个胶囊各占一行），随后再跳回收拢的排版——
    /// 视觉上就是标签区一进页面先拉高、再塌回去。所以宽度未知时明确走「单行」。
    private var rows: [[Int]] {
        guard available > 0 else {
            return items.isEmpty ? [] : [Array(items.indices)]
        }
        var result: [[Int]] = []
        var current: [Int] = []
        var x: CGFloat = 0
        for index in items.indices {
            // 单项宽度没量到（极少见）就按 0 处理：宁可先挤在一行，也不拆成两行
            let width = widths[index] ?? 0
            // 1pt 容差：宽度是四舍五入后的像素值，边界上「正好放得下」的那一项
            // 会被判成放不下而挤到下一行（表现为最后一个胶囊被裁、右边缘忽宽忽窄）。
            if x > 0, x + width > available + 1 {
                result.append(current)
                current = []
                x = 0
            }
            current.append(index)
            x += width + spacing
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    private func record(_ index: Int, _ width: CGFloat) {
        guard widths[index] != width else { return }
        widths[index] = width
    }
}

/// 播放画面的尺寸盒。
///
/// 职责：**在给定宽度下算出 16:9 的高度，并对可用高度设上限**。
///
/// 两端实现不同（原因见 `body` 里的注释）：
/// - iOS 用固定高度（屏幕宽 / 比例，再按屏高封顶）；
/// - macOS 直接用 `.aspectRatio(.fit)`，高度跟着窗口 / 两栏宽度走。
///
/// 为什么 iOS 不用 `.aspectRatio(16/9, contentMode: .fit)`：那个修饰符只是「建议按比例」，
/// 对没有内在尺寸的子视图（`UIViewControllerRepresentable` 就是）不产生实际限制——
/// 播放器会被撑到可用空间，于是视频一加载完画面就变高、两侧内容被顶出去。
///
/// 为什么不用 `GeometryReader` 的 `size.height` 当上限：它拿到的是**本块分到的
/// 剩余空间**，在 VStack 里会被后续内容挤压（实测只剩一百多点），算出来的高度
/// 会把画面压成一条扁带。所以上限必须取**真实屏幕高度**。
struct PlayerAspectBox: ViewModifier {
    /// 画面比例（B 站视频与直播都是 16:9）
    var aspect: CGFloat = 16.0 / 9.0
    /// 竖屏时画面最多占屏幕高度的比例；剩下的留给下方信息区
    var maxScreenHeightRatio: CGFloat = 0.62

    func body(content: Content) -> some View {
        #if os(iOS)
        // iOS 用**固定高度**：`UIViewControllerRepresentable` 没有内在尺寸，
        // `.aspectRatio(.fit)` 对它只是「建议」，画面会被撑满可用空间。
        content.frame(maxWidth: .infinity)
            .frame(height: resolvedHeight)
        #else
        // macOS 交给 `.aspectRatio(.fit)`：`NSViewRepresentable`（AVPlayerView）在它下面
        // 能按 16:9 正常排版，高度天然跟着窗口 / 两栏宽度走，窗口变矮时自己缩。
        //
        // 这里**绝不能**再套一个固定高度：`resolvedHeight` 曾经在 macOS 分支直接返回 0，
        // 结果 `AVPlayerView` 被压成 0 高——声音照常、画面整个消失（v1.12.2 的回归）。
        content.aspectRatio(aspect, contentMode: .fit)
        #endif
    }

    #if os(iOS)
    /// 由屏幕尺寸算出的固定高度。
    ///
    /// - 宽度取整屏宽（画面通栏），高度 = 宽 / 比例；
    /// - 再用「屏高 × 比例」封顶，横屏/小屏上不至于占满；
    /// - 拿不到屏幕尺寸时退回固定 220pt，保证不会塌成 0。
    private var resolvedHeight: CGFloat {
        // 用 key window 的 bounds 而不是 UIScreen.main：多窗口/分屏下更准，
        // 且 iOS 15 上取不到时还能退到 UIScreen。
        let screen = Self.keyWindowSize ?? UIScreen.main.bounds.size
        guard screen.width > 0, screen.height > 0 else { return 220 }
        let ideal = screen.width / max(aspect, 0.1)
        let cap = screen.height * maxScreenHeightRatio
        return max(min(ideal, cap), 1)
    }
    #endif

    #if os(iOS)
    private static var keyWindowSize: CGSize? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow)
            ?? scenes.flatMap(\.windows).first
        return window?.bounds.size
    }
    #endif
}
