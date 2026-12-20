#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif
import SwiftUI

enum FavoriteBehavior: String, CaseIterable, Identifiable {
    case defaultFolder, ask
    var id: String { rawValue }
    var label: String { self == .defaultFolder ? "默认收藏夹" : "每次选择" }
}

struct FavoritePickerView: View {
    let folders: [FavFolder]
    /// 多选确认回调：传入 `(新增的收藏夹 ID, 移除的收藏夹 ID, 是否仍有至少一个收藏夹被选中)`。
    let onCommit: ([Int], [Int], Bool) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var selectedIds: Set<Int>
    private let initialIds: Set<Int>

    init(folders: [FavFolder], onCommit: @escaping ([Int], [Int], Bool) -> Void) {
        self.folders = folders
        self.onCommit = onCommit
        let initial = Set(folders.filter { ($0.favState ?? 0) == 1 }.map(\.id))
        self.initialIds = initial
        _selectedIds = State(initialValue: initial)
    }

    /// 兼容旧的单选调用方（自动转为多选勾选并提交）
    init(folders: [FavFolder], onSelect: @escaping (FavFolder) -> Void) {
        self.folders = folders
        let initial = Set(folders.filter { ($0.favState ?? 0) == 1 }.map(\.id))
        self.initialIds = initial
        _selectedIds = State(initialValue: initial)
        self.onCommit = { addIds, _, _ in
            if let first = addIds.first, let folder = folders.first(where: { $0.id == first }) {
                onSelect(folder)
            }
        }
    }

    var body: some View {
        #if os(iOS)
        NavigationStack {
            List(folders) { folder in
                let isSelected = selectedIds.contains(folder.id)
                Button {
                    toggle(folder.id)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(folder.title ?? "未命名")
                                .foregroundStyle(.primary)
                            if let count = folder.mediaCount {
                                Text("\(count) 个内容")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .navigationTitle("选择收藏夹")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("确定") { commit() }
                        .fontWeight(.semibold)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .sensoryFeedback(.selection, trigger: selectedIds)
        #else
        VStack(alignment: .leading, spacing: 12) {
            Text("选择收藏夹").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(folders) { folder in
                        let isSelected = selectedIds.contains(folder.id)
                        Button {
                            toggle(folder.id)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                                Text(folder.title ?? "未命名")
                                Spacer()
                                if let count = folder.mediaCount {
                                    Text("\(count)").foregroundStyle(.secondary)
                                }
                            }
                            .frame(minHeight: 36)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 380)
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("确定") { commit() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(maxWidth: 380)
        #endif
    }

    private func toggle(_ id: Int) {
        if selectedIds.contains(id) {
            selectedIds.remove(id)
        } else {
            selectedIds.insert(id)
        }
    }

    private func commit() {
        let added = Array(selectedIds.subtracting(initialIds))
        let removed = Array(initialIds.subtracting(selectedIds))
        onCommit(added, removed, !selectedIds.isEmpty)
        dismiss()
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

/// 首页卡片流双指捏合缩放工具：统一计算当前屏幕视觉极限列数与持久化键。
enum HomeFeedGridMetrics {
    static let customColumnsKey = "homeFeedCustomColumns"
    static let minColumns = 1

    /// 根据容器可用宽度计算视觉上能容纳的最大列数极限：
    /// 单卡最小约 112pt + 10pt 间距（保证 16:9 封面、时长角标与 2 行标题清晰可读），
    /// iPhone 竖屏最多 3 列，iPad 竖屏最多 6 列，iPad 横屏 / Mac 封顶 8 列。
    static func maxColumns(for width: CGFloat, isCompactSizeClass: Bool) -> Int {
        guard width > 0 else { return isCompactSizeClass ? 3 : 6 }
        return min(8, max(2, Int(floor((width + 10) / 122))))
    }

    /// 未自定义时的默认列数（与原 `adaptive(minimum: 230)` / 紧凑两列开关完全一致）。
    static func defaultColumns(for width: CGFloat, isCompactSizeClass: Bool, twoColumnCards: Bool) -> Int {
        if isCompactSizeClass && twoColumnCards { return 2 }
        guard width > 0 else { return isCompactSizeClass ? 1 : 3 }
        return max(1, Int(floor((width + 16) / (230 + 16))))
    }
}

/// 非响应式手势追踪器：双指捏合期间 0 次触发 SwiftUI `body` 重算，
/// 仅在真正跨过列数阈值时才驱动一次网格动画，彻底消除 120Hz 掉帧。
private final class PinchGestureTracker {
    var viewportWidth: CGFloat = 0
    var anchorScale: CGFloat = 1.0
    var hitBoundInCurrentStep = false
}

/// 首页双指捏合缩放手势 + 顶部液态玻璃列数提示胶囊（支持 iOS 触屏与 macOS 触控板）。
private struct HomeFeedPinchZoomModifier: ViewModifier {
    var enabled: Bool
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @AppStorage(HomeFeedGridMetrics.customColumnsKey) private var customColumns = 0
    @AppStorage(SettingsShared.cardTwoColumnKey) private var twoColumnCards = false

    @State private var tracker = PinchGestureTracker()
    /// 实时跟手缩放因子（仅驱动 GPU 硬件缩放层；配合 `VideoCardView.equatable()` 跳过卡片子树 diff）
    @State private var pinchVisualScale: CGFloat = 1.0
    @State private var hudText: String?
    @State private var hudHideTask: Task<Void, Never>?
    @State private var stepFeedbackCount = 0
    @State private var boundFeedbackCount = 0

    private var isCompact: Bool { horizontalSizeClass == .compact }

    private var horizontalPaddingTotal: CGFloat {
        #if os(iOS)
        return 32
        #else
        return 40
        #endif
    }

    private var maxCols: Int {
        let contentWidth = max(0, tracker.viewportWidth - horizontalPaddingTotal)
        return HomeFeedGridMetrics.maxColumns(for: contentWidth, isCompactSizeClass: isCompact)
    }

    private var currentColumns: Int {
        let contentWidth = max(0, tracker.viewportWidth - horizontalPaddingTotal)
        if customColumns > 0 {
            return min(max(customColumns, HomeFeedGridMetrics.minColumns), maxCols)
        }
        return HomeFeedGridMetrics.defaultColumns(for: contentWidth,
                                                  isCompactSizeClass: isCompact,
                                                  twoColumnCards: twoColumnCards)
    }

    func body(content: Content) -> some View {
        content
            .scaleEffect(pinchVisualScale, anchor: .center)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
                tracker.viewportWidth = newWidth
            }
            .simultaneousGesture(
                MagnifyGesture(minimumScaleDelta: 0.015)
                    .onChanged { value in
                        guard enabled else { return }
                        let ratio = value.magnification / max(tracker.anchorScale, 0.01)
                        // 柔和阻尼跟手缩放（±5%），赋予实体物理张力，同时保持 120Hz GPU 丝滑变换
                        let delta = ratio - 1.0
                        let damped = 1.0 + max(-0.05, min(0.05, delta * 0.24))
                        pinchVisualScale = damped

                        let current = currentColumns
                        if ratio >= 1.20 {
                            // 双指张开：卡片放大 → 列数减 1
                            let next = max(HomeFeedGridMetrics.minColumns, current - 1)
                            tracker.anchorScale = value.magnification
                            applyColumnChange(from: current, to: next)
                        } else if ratio <= 0.83 {
                            // 双指捏合：卡片缩小 → 列数加 1
                            let next = min(maxCols, current + 1)
                            tracker.anchorScale = value.magnification
                            applyColumnChange(from: current, to: next)
                        }
                    }
                    .onEnded { _ in
                        tracker.anchorScale = 1.0
                        tracker.hitBoundInCurrentStep = false
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                            pinchVisualScale = 1.0
                        }
                    }
            )
            .overlay(alignment: .top) {
                if let hudText {
                    HStack(spacing: 6) {
                        Image(systemName: "square.grid.2x2")
                            .font(.caption.weight(.semibold))
                        Text(hudText)
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule(style: .continuous))
                    .overlay {
                        Capsule(style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                    }
                    .padding(.top, 12)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
                    .allowsHitTesting(false)
                }
            }
            #if os(iOS)
            .sensoryFeedback(.selection, trigger: stepFeedbackCount)
            .sensoryFeedback(.impact(flexibility: .rigid, intensity: 0.5), trigger: boundFeedbackCount)
            #endif
    }

    private func applyColumnChange(from current: Int, to next: Int) {
        if next != current {
            tracker.hitBoundInCurrentStep = false
            withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                customColumns = next
                pinchVisualScale = 1.0
            }
            stepFeedbackCount += 1
            showHUD(for: next)
        } else if !tracker.hitBoundInCurrentStep {
            tracker.hitBoundInCurrentStep = true
            boundFeedbackCount += 1
            showHUD(for: current)
        }
    }

    private func showHUD(for count: Int) {
        let label: String
        if count <= HomeFeedGridMetrics.minColumns {
            label = "每行 \(count) 个 · 最大卡片"
        } else if count >= maxCols {
            label = "每行 \(count) 个 · 已达最多"
        } else {
            label = "每行 \(count) 个"
        }
        withAnimation(.easeOut(duration: 0.16)) {
            hudText = label
        }
        hudHideTask?.cancel()
        hudHideTask = Task {
            try? await Task.sleep(for: .milliseconds(1100))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.22)) {
                hudText = nil
            }
        }
    }
}

extension View {
    /// 为首页视频卡片流启用双指捏合缩放列数手势（最少 1 列，最多自动适配当前屏幕视觉极限）。
    func homeFeedPinchZoom(enabled: Bool) -> some View {
        modifier(HomeFeedPinchZoomModifier(enabled: enabled))
    }
}

/// 按全局显示模式统一布局：卡片网格 / 单列列表 / 两列列表。
/// 各页面只需提供卡片与行两种内容，容器与切换逻辑统一由这里处理。
struct VideoFeedLayout<CardContent: View, RowContent: View>: View {
    var mode: VideoDisplayMode
    /// 强制单列卡片（编辑态用）：收藏 / 历史 / 稍后再看的「编辑」会在每项左侧插一个
    /// 44pt 删除按钮，双列下卡片只剩 ~117pt，标题会被压成竖条。编辑时先退回单列。
    var forceSingleColumnCards: Bool
    /// 是否响应首页双指捏合自定义的卡片列数（仅在首页推荐/热门/分区开启）。
    var usesHomeCustomColumns: Bool
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    /// 卡片一行一个 / 一行两个（设置项，见 `IOSSettingsView`）。
    @AppStorage(SettingsShared.cardTwoColumnKey) private var twoColumnCards = false
    /// 首页双指捏合自定义的列数（0 = 自动，1...maxCols = 自定义）。
    @AppStorage(HomeFeedGridMetrics.customColumnsKey) private var homeCustomColumns = 0
    @State private var containerWidth: CGFloat = 0
    @ViewBuilder var cardContent: CardContent
    @ViewBuilder var rowContent: RowContent

    init(mode: VideoDisplayMode,
         forceSingleColumnCards: Bool = false,
         usesHomeCustomColumns: Bool = false,
         @ViewBuilder cardContent: () -> CardContent,
         @ViewBuilder rowContent: () -> RowContent) {
        self.mode = mode
        self.forceSingleColumnCards = forceSingleColumnCards
        self.usesHomeCustomColumns = usesHomeCustomColumns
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

    /// 是否按「一行两个」排卡片（未启用首页自定义捏合列数时的默认紧凑双列开关）。
    private var usesTwoColumnCards: Bool {
        !forceSingleColumnCards && twoColumnCards && horizontalSizeClass == .compact
    }

    /// 首页捏合自定义生效时的实际列数（受限于当前容器宽度的视觉极限）。
    private var activeCustomColumnCount: Int? {
        guard usesHomeCustomColumns, !forceSingleColumnCards, homeCustomColumns > 0 else {
            return nil
        }
        let maxCols = HomeFeedGridMetrics.maxColumns(for: containerWidth,
                                                     isCompactSizeClass: horizontalSizeClass == .compact)
        return min(max(homeCustomColumns, HomeFeedGridMetrics.minColumns), maxCols)
    }

    /// 卡片间距：列数越多越紧凑，单列大卡留出更充裕呼吸感。
    private var cardSpacing: CGFloat {
        if let count = activeCustomColumnCount {
            if count == 1 { return 16 }
            if count >= 5 { return 10 }
            return 12
        }
        return usesTwoColumnCards ? 12 : 16
    }

    /// 单卡宽度低于 205pt 时自动启用紧凑字号与小圆角，避免窄卡标题换行过于局促。
    private var usesCompactCardStyle: Bool {
        if let count = activeCustomColumnCount {
            guard count > 1 else { return false }
            if containerWidth > 0 {
                let approxCardWidth = (containerWidth - cardSpacing * CGFloat(count - 1)) / CGFloat(count)
                return approxCardWidth < 205
            }
            return count >= 2
        }
        return usesTwoColumnCards
    }

    /// 卡片网格列定义：优先响应首页手势自定义列数，否则沿用原自适应/双列逻辑。
    private var cardColumns: [GridItem] {
        if let count = activeCustomColumnCount {
            return Array(repeating: GridItem(.flexible(), spacing: cardSpacing), count: count)
        }
        guard usesTwoColumnCards else {
            return [GridItem(.adaptive(minimum: 230), spacing: 16)]
        }
        return [GridItem(.flexible(), spacing: 12),
                GridItem(.flexible(), spacing: 12)]
    }

    var body: some View {
        switch effectiveMode {
        case .card:
            LazyVGrid(columns: cardColumns, spacing: cardSpacing) {
                cardContent
            }
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
                if abs(newWidth - containerWidth) > 2 {
                    containerWidth = newWidth
                }
            }
            // `@AppStorage` 跨视图同步不会携带外层 `withAnimation` 事务，
            // 必须挂在 `LazyVGrid` 本身，卡片才会沿弹簧曲线平滑飞移到新列位置。
            .animation(.spring(response: 0.32, dampingFraction: 0.86), value: activeCustomColumnCount)
            .environment(\.videoCardCompact, usesCompactCardStyle)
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
        var seen = Set(map(\.id))
        var fresh: [Element] = []
        for element in newElements where seen.insert(element.id).inserted {
            fresh.append(element)
        }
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

    /// 仅把粗粒度布尔阈值与内容高度放进 `Equatable` 信号：
    /// 避免在 120Hz 滚动期间把原始浮点 `offset` 每帧往外推送造成主线程空转。
    private struct Signal: Equatable {
        let nearBottom: Bool
        let farFromBottom: Bool
        let contentHeight: Int
    }

    func body(content: Content) -> some View {
        content
            // 新系统走原生 `onScrollGeometryChange`；iOS 15~17 由兼容层观察最近的
            // UIScrollView 给出同一份几何（见 `Support/Compatibility.swift`）。
            .biliOnScrollGeometry(of: Signal.self) { geometry in
                let content = geometry.contentSize.height
                let offset = geometry.contentOffset.y
                let container = geometry.containerSize.height
                let remaining = content - offset - container
                let scrolledOrFits = offset > 0 || content <= container + 1
                return Signal(
                    nearBottom: remaining < threshold && scrolledOrFits,
                    farFromBottom: remaining >= threshold + container,
                    contentHeight: Int(content.rounded())
                )
            } action: { _, signal in
                guard enabled else { return }
                // 核对上一页：真的翻出了内容就把那一格预算还回去。
                if let before = pendingContent {
                    pendingContent = nil
                    if CGFloat(signal.contentHeight) > before + 1 { autoCount = max(0, autoCount - 1) }
                }
                // 真离开底部（往回滚出一屏以上）才把配额整体清零。
                if signal.farFromBottom {
                    autoCount = 0
                }
                guard signal.nearBottom,
                      !inFlight,
                      autoCount < Self.autoBudget else { return }
                inFlight = true
                autoCount += 1
                pendingContent = CGFloat(signal.contentHeight)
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
/// 原生 SwiftUI `Layout` 自动换行流式布局（标签 chips、最近搜索通用）。
struct FlowLayout: Layout {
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
    var aspect: CGFloat = 16.0 / 9.0
    var maxScreenHeightRatio: CGFloat = 0.72
    var explicitMaxHeight: CGFloat? = nil

    func body(content: Content) -> some View {
        #if os(iOS)
        // 用 `Color.clear.aspectRatio(.fit)` 根据实际容器宽度自动算出精确比例高度，
        // 零 UIScreen.main 废弃调用，同时彻底告别两侧黑边。
        Color.clear
            .aspectRatio(aspect, contentMode: .fit)
            .overlay { content }
            .frame(maxHeight: explicitMaxHeight ?? maxWindowHeight)
        #else
        // 与 iPad 一致：优先采用外层 GeometryReader 的实时高度上限，先按真实比例拟合，
        // 再把播放器 overlay 与圆角直接贴合在真实视频尺寸上，外层居中且垂直紧凑抱紧。
        Color.clear
            .aspectRatio(aspect, contentMode: .fit)
            .overlay { content }
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(.white.opacity(0.08), lineWidth: 0.75)
                    .allowsHitTesting(false)
            }
            .frame(maxHeight: explicitMaxHeight ?? maxMacWindowHeight)
            .frame(maxWidth: .infinity)
        #endif
    }

    #if os(macOS)
    private var maxMacWindowHeight: CGFloat? {
        guard let screenHeight = NSApp.keyWindow?.contentLayoutRect.height ?? NSScreen.main?.visibleFrame.height else {
            return nil
        }
        return screenHeight * maxScreenHeightRatio
    }
    #endif

    #if os(iOS)
    private var maxWindowHeight: CGFloat? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow)
            ?? scenes.flatMap(\.windows).first
        guard let height = window?.bounds.height, height > 0 else { return nil }
        return height * maxScreenHeightRatio
    }
    #endif
}


// MARK: - 原生视频长按/右键快捷菜单

extension View {
    /// 为视频卡片/列表行附加原生快捷菜单（加入稍后再看、查看 UP 主、复制链接/BV 号、系统分享）。
    func videoContextMenu(bvid: String,
                          aid: Int? = nil,
                          title: String? = nil,
                          upMid: Int? = nil,
                          upName: String? = nil) -> some View {
        modifier(VideoContextMenuModifier(bvid: bvid, aid: aid, title: title, upMid: upMid, upName: upName))
    }
}

private struct VideoContextMenuModifier: ViewModifier {
    let bvid: String
    let aid: Int?
    let title: String?
    let upMid: Int?
    let upName: String?

    @EnvironmentObject private var session: SessionStore

    private var videoURL: URL? {
        URL(string: "https://www.bilibili.com/video/\(bvid)")
    }

    func body(content: Content) -> some View {
        content.contextMenu {
            if session.loggedIn, let aid {
                Button {
                    Task {
                        try? await LibraryService().addToWatchLater(aid: aid, bvid: bvid)
                    }
                } label: {
                    Label("加入稍后再看", systemImage: "clock")
                }
            }

            if let upMid, upMid > 0 {
                Button {
                    AppRouter.shared.openUp(upMid)
                } label: {
                    Label(upName.map { "查看 UP 主 · \($0)" } ?? "查看 UP 主主页",
                          systemImage: "person.crop.circle")
                }
            }

            if let videoURL {
                ShareLink(item: videoURL, subject: title.map { Text($0) }) {
                    Label("分享视频", systemImage: "square.and.arrow.up")
                }
            }

            Divider()

            Button {
                copyToPasteboard("https://www.bilibili.com/video/\(bvid)")
            } label: {
                Label("复制视频链接", systemImage: "link")
            }

            Button {
                copyToPasteboard(bvid)
            } label: {
                Label("复制 BV 号", systemImage: "doc.on.doc")
            }
        }
    }

    private func copyToPasteboard(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}
