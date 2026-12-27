#if os(macOS)
import AppKit
#endif
import SwiftUI

private struct TabVisibilityKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    /// 当前页面所在的标签页是否正被选中（可见）。
    ///
    /// iOS 的每个标签页有各自独立的导航栈（见 `RootView.tabStack(_:)`），但 `AppRouter.path`
    /// 是**全局**的、只跟着当前选中的标签镜像。详情页若拿它来判断"我是不是栈顶"，
    /// 隐藏标签里的那个页面也会跟着响应 —— 表现为切回来发现视频/直播被重新拉起来了。
    /// 所以详情页的导航计数判断必须先过这道闸。
    ///
    /// macOS 的侧边栏同样是「一页一栈」（见 `RootView.detailStack`），页面切走时
    /// 只藏不删，隐藏页里的播放器靠这个值在 `onChange` 里收尾/恢复。
    var isTabVisible: Bool {
        get { self[TabVisibilityKey.self] }
        set { self[TabVisibilityKey.self] = newValue }
    }
}

/// 每个导航栈一份的可见性信号：详情页用它判断「我所在的标签还可见吗」。
///
/// 为什么不用自定义 Environment 值：实测 `.environment(\.isTabVisible, ...)` 的值变化
/// 不会触发 push 出来的详情页的 `onChange`（恢复播放的钩子因此从不执行），
/// 而 EnvironmentObject 驱动的 onChange 在本项目里一直可靠（`router.path` 就是这么工作的）。
/// 每栈一份实例，`TabNavStack` 负责同步 `isSelected` 并注入栈内容。
final class TabVisibility: ObservableObject {
    @Published var isVisible = true
}

public struct UpRoute: Hashable {
    let mid: Int
}

public struct PartitionRoute: Hashable {
    let tid: Int
    let name: String
}

public struct SearchRoute: Hashable {
    let query: String
}

public struct DynamicRoute: Hashable {
    let id: String
}

public struct RootView: View {
    public init() {}

    @EnvironmentObject private var session: SessionStore
    @EnvironmentObject private var router: AppRouter
    @AppStorage("appearance") private var appearance = AppearanceMode.system.rawValue
    @State private var selection: SidebarItem? = LaunchArgs.initialTab() ?? .home
    @State private var showLogin = false
    @State private var showAccountPanel = false
    @State private var searchText = ""
    @State private var submittedQuery = ""
    #if os(macOS)
    @ObservedObject private var downloadManager = DownloadManager.shared
    @AppStorage(HomeFeedGridMetrics.customColumnsKey) private var homeCustomColumns = 0
    /// 已访问过的根页面（keep-alive 名单）：访问过就常驻，切走只藏不删。
    @State private var visited: [SidebarItem] = [LaunchArgs.initialTab() ?? .home]
    /// 搜索推荐词（App Store 搜索框那种边打边出）。
    @State private var searchSuggestions: [String] = []
    /// 推荐词的防抖任务。
    @State private var suggestTask: Task<Void, Never>?
    /// 搜索框的回车监视器：`.searchable` 的 onSubmit 在本机收不到，见安装处的说明。
    @State private var searchKeyMonitor: NSEventMonitor?
    #endif

    enum SidebarItem: String, CaseIterable, Identifiable {
        case home = "推荐"
        case zones = "分区"
        case popular = "热门"
        case live = "直播"
        case dynamics = "动态"
        case favorites = "收藏"
        case history = "历史"
        case watchLater = "稍后再看"
        case downloads = "下载"
        case settings = "设置"
        // 「我的」聚合页：iOS 上用顶部分段胶囊切收藏/历史/稍后再看（见 MineView）
        case mine = "我的"
        // 搜索仅由顶部搜索框进入，不出现在侧边栏
        case search = "搜索"

        var id: String { rawValue }

        var icon: String {
            switch self {
            case .home: return "house.fill"
            case .zones: return "square.grid.2x2"
            case .popular: return "flame.fill"
            case .live: return "dot.radiowaves.left.and.right"
            case .dynamics: return "sparkles"
            case .favorites: return "bookmark"
            case .history: return "clock.arrow.circlepath"
            case .watchLater: return "clock.badge.checkmark"
            case .downloads: return "arrow.down.circle"
            case .settings: return "gearshape"
            case .mine: return "person.crop.circle"
            case .search: return "magnifyingglass"
            }
        }
    }

    private var colorScheme: ColorScheme? {
        switch appearance {
        case AppearanceMode.light.rawValue: return .light
        case AppearanceMode.dark.rawValue: return .dark
        default: return nil
        }
    }

    public var body: some View {
        #if os(macOS)
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 190, ideal: 210, max: 270)
        } detail: {
            detailStack
        }
        .preferredColorScheme(colorScheme)
        .overlay(alignment: .bottom) { DownloadToastHost() }
        .onReceive(NotificationCenter.default.publisher(for: .biliSelectSidebarIndex)) { note in
            let order: [SidebarItem] = [.home, .zones, .popular, .live, .dynamics, .favorites, .history, .watchLater, .downloads]
            if let idx = note.object as? Int, order.indices.contains(idx) {
                selection = order[idx]
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .biliFocusSearch)) { _ in
            Self.focusSidebarSearchField()
        }
        .onReceive(NotificationCenter.default.publisher(for: .biliNavigateBack)) { _ in
            if !router.path.isEmpty {
                router.path.removeLast()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .biliAdjustCardColumns)) { note in
            guard let delta = note.object as? Int else { return }
            let winWidth = AppDelegate.mainWindow()?.contentView?.bounds.width ?? 1200
            let maxCols = HomeFeedGridMetrics.maxColumns(for: winWidth, isCompactSizeClass: false)
            let base = homeCustomColumns > 0
                ? homeCustomColumns
                : HomeFeedGridMetrics.defaultColumns(for: winWidth, isCompactSizeClass: false, twoColumnCards: false)
            let next = min(max(base + delta, HomeFeedGridMetrics.minColumns), maxCols)
            withAnimation(.snappy(duration: 0.22)) {
                homeCustomColumns = next
            }
        }
        .sheet(isPresented: $showLogin) {
            LoginView()
        }
        .onAppear(perform: bindMainWindow)
        #else
        // iOS 统一 4 个顶层标签：首页 / 分区 / 动态 / 我的（iPhone 底栏、iPad 顶栏，
        // iPad 上 `sidebarAdaptable` 可一键切成侧边栏）。
        // - 首页与「我的」各自再用顶部分段胶囊切二级板块（见 `SegmentedPages`），
        //   「推荐/热门/直播」「收藏/历史/稍后再看」不再占顶层标签；
        // - 设置是**应用内页面**（`IOSSettingsView`）：入口是账户卡（点右上角头像）里的
        //   「设置」行，push 进同一张卡；不再往系统「设置」塞面板（原 Settings.bundle 已删除）；
        // - 账户入口（原侧边栏底部头像）与搜索都收进右上角（见 `RootTopBar`），
        //   `tabViewSidebarFooter` 与常驻搜索框不再使用。
        // iOS 18+ 用新 Tab 语法（iPad 上 `sidebarAdaptable` 可一键切成侧边栏）；
        // iOS 15~17 用经典 `TabView { ... .tabItem }`。两档的选中值、页面栈、
        // 搜索标签位置完全一致，只是控件形态不同。
        RootTabView(selection: $selection, submittedQuery: submittedQuery,
                    tabStack: { tabStack($0) })
            // 账户卡（点右上角头像弹出）：全局唯一一份，挂在 TabView 这一层。
            .biliAccountCard()
            .overlay(alignment: .bottom) { DownloadToastHost() }
            .preferredColorScheme(colorScheme)
        #endif
    }

    #if os(macOS)
    /// 详情区：macOS 侧边栏切换只改可见性、不销毁已访问的页面（keep-alive）。
    ///
    /// 旧实现是「单 NavigationStack + 按 selection 换根页」：selection 一变，
    /// `rootPage(for:)` 返回的类型不同，整个子树被销毁，`@State`（已加载内容、
    /// `hasLoaded`、滚动位置）全部清零 —— 切回来就是骨架屏 + 重新请求。
    /// 现在每个访问过的根页各占一份独立导航栈（复用 iOS 已验证的 `TabNavStack`），
    /// 未选中的只藏不删：没手动刷新前内容一直保留，连推入的详情页栈也留着。
    private var detailStack: some View {
        ZStack {
            ForEach(keepAlivePages, id: \.id) { item in
                let isSelected = selection == item
                TabNavStack(item: item, query: submittedQuery, isSelected: isSelected)
                    .opacity(isSelected ? 1 : 0)
                    .allowsHitTesting(isSelected)
                    // 选中页用 zIndex 盖到最上面（=「正常覆盖在当前页面之上」）。
                    // 以前靠把选中页**插到数组最前**来实现覆盖+标题，但 ForEach 重排
                    // 会让 NavigationStack 在多个栈同时带推送路径时丢渲染：选中态、
                    // 标题都变了，画面和鼠标命中的还是旧页面（实测分区卡点击被推进
                    // 了隐藏的历史栈）。zIndex 只改叠放层级、不移动视图身份，稳定。
                    .zIndex(isSelected ? 1 : 0)
                    .accessibilityHidden(!isSelected)
            }
        }
        .biliOnChange(of: selection) { _, new in
            AppLog.app.debug("[SIDE] selection -> \(new?.rawValue ?? "nil") pages=\(keepAlivePages.map(\.rawValue))")
            guard let new, !visited.contains(new) else { return }
            visited.append(new)
        }
    }

    /// 常驻页清单：**固定顺序**（访问顺序，仅追加不重排），绝不动已存在的身份。
    /// 覆盖关系交给 `zIndex`（选中者置顶），窗口标题跟着实际渲染的顶层栈走。
    private var keepAlivePages: [SidebarItem] {
        let current = selection ?? .home
        var pages = visited
        if !pages.contains(current) { pages.append(current) }
        return pages
    }
    #endif

    #if os(iOS)
    /// 每个标签页一份**独立**导航栈。
    ///
    /// 千万别让多个标签页共用同一个 `$router.path`：那样推一个视频，
    /// 等于在每个已实例化的标签栈里各推一份，每份各建一个 `VideoDetailView` + 播放器，
    /// 于是「点进视频会同时播放好几个、暂停后后台还有一堆在响」。
    private func tabStack(_ item: SidebarItem) -> AnyView {
        AnyView(TabNavStack(item: item, query: submittedQuery, isSelected: selection == item))
    }
    #endif

    #if os(macOS)
    /// 绑定主窗口代理，用于“关闭窗口”行为（完全退出 / 菜单栏模式 / 询问）。
    private func bindMainWindow() {
        let candidate = NSApp.windows.first { $0.identifier?.rawValue == "main" }
            ?? NSApp.windows.first { $0.isVisible && !($0 is NSPanel) }
        if let window = candidate {
            AppDelegate.shared?.adoptMainWindow(window)
            // macOS 会把窗口内第一个输入框（顶部搜索框）自动设为焦点，
            // 启动时清掉，避免键盘快捷键被搜索框吞掉
            DispatchQueue.main.async {
                window.makeFirstResponder(nil)
            }
        }
    }
    #endif

    #if os(macOS)
    /// 侧边栏：AppKit source list（见 `SourceListSidebar`）+ 系统搜索框。
    ///
    /// 选中态由系统按 source list 材质绘制——访达 / App Store 那种中性半透明
    /// 覆盖层（不是强调色高亮），图标固定用强调色着色，与 coolapk 一致；
    /// 搜索框用 `.searchable(placement: .sidebar)`，观感与 App Store 一致。
    private var sidebar: some View {
        let base = VStack(spacing: 0) {
            if #unavailable(macOS 15.0) {
                LegacyMacSidebarSearchBar(
                    text: $searchText,
                    suggestions: searchSuggestions,
                    onSubmit: submitSearch,
                    onPickSuggestion: { word in
                        searchText = word
                        submitSearch()
                    }
                )
                .padding(.horizontal, 10)
                .padding(.top, 8)
                .padding(.bottom, 6)
            }
            SourceListSidebar(sections: sidebarSections, selection: selection) { item in
                AppLog.app.debug("[SIDE] onSelect -> \(item.rawValue) cur=\(selection?.rawValue ?? "-")")
                selection = item
            }
            accountBar
        }
        .biliOnChange(of: searchText) { oldValue, value in
            suggestTask?.cancel()
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                submittedQuery = ""
                searchSuggestions = []
                if selection == .search { selection = .home }
                return
            }
            let previous = oldValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count >= previous.count + 2,
               trimmed.hasPrefix(previous),
               searchSuggestions.contains(trimmed) {
                submitSearch()
                return
            }
            suggestTask = Task {
                await Task.biliSleep(milliseconds: 250)
                guard !Task.isCancelled else { return }
                let words = await SearchSuggestService().suggest(term: trimmed)
                guard !Task.isCancelled else { return }
                searchSuggestions = words
            }
        }
        .onAppear {
            installSearchKeyMonitor()
            Task { await APIClient.shared.ensureFingerprint() }
        }

        return Group {
            if #available(macOS 15.0, *) {
                base
                    .searchable(text: $searchText, placement: .sidebar, prompt: "搜索视频 / UP 主")
                    .onSubmit(of: .search) { submitSearch() }
                    .onSubmit(of: .text) { submitSearch() }
                    .searchSuggestions {
                        ForEach(searchSuggestions, id: \.self) { word in
                            HStack(spacing: 6) {
                                Image(systemName: "magnifyingglass")
                                Text(word)
                            }
                            .searchCompletion(word)
                        }
                    }
            } else {
                base
            }
        }
    }

    /// 搜索框的回车提交。
    ///
    /// `.searchable(placement: .sidebar)` 配自定义 AppKit 侧栏时，系统收不到
    /// `onSubmit(of: .search)`（coolapk 在同机同系统踩过同一个坑，见它的 0.17.0
    /// CHANGELOG），所以挂一个本地键盘监视器**旁听**回车：只在焦点确实落在搜索框
    /// （field editor 的宿主是 `NSSearchField`）时才提交。
    ///
    /// 两个细节决定了它是否「像原生一样」：
    /// - **输入法拼字期间（marked text）的回车不是提交**，而是「确认候选词/上屏」。
    ///   这时候必须把事件原样交还输入法，否则中文输入法下敲英文单词直接回车，
    ///   会跳过上屏、拿半截词去搜索；
    /// - 只旁听、不吞事件（返回原事件），系统自己的处理照走，不干扰 AppKit。
    private func installSearchKeyMonitor() {
        guard searchKeyMonitor == nil else { return }
        searchKeyMonitor = NSEventMonitor(context: .local, matching: .keyDown) { event in
            if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command, event.characters == "," {
                NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
                return nil
            }
            let isReturn = event.keyCode == 36 || event.keyCode == 76
            guard isReturn, let editor = Self.searchFieldEditor() else { return event }
            // 输入法还在拼字：交给输入法去上屏
            guard !editor.hasMarkedText() else { return event }
            submitSearch()
            return event
        }
    }

    private static func focusSidebarSearchField() {
        guard let root = NSApp.keyWindow?.contentView else { return }
        func findSearchField(in view: NSView) -> NSSearchField? {
            if let field = view as? NSSearchField { return field }
            for sub in view.subviews {
                if let hit = findSearchField(in: sub) { return hit }
            }
            return nil
        }
        if let field = findSearchField(in: root) {
            field.window?.makeFirstResponder(field)
        }
    }

    /// 搜索框背后的 field editor（`NSSearchField` 获得焦点时 first responder 就是它）。
    private static func searchFieldEditor() -> NSTextView? {
        guard let responder = NSApp.keyWindow?.firstResponder else { return nil }
        if let textView = responder as? NSTextView {
            if textView.delegate is NSSearchField { return textView }
            // 少数系统版本上 delegate 不是搜索框，沿视图链再认一次
            var view: NSView? = textView.superview
            while let current = view {
                if current is NSSearchField { return textView }
                view = current.superview
            }
            return nil
        }
        if let field = responder as? NSSearchField {
            return field.currentEditor() as? NSTextView
        }
        return nil
    }

    private var sidebarSections: [SourceListSidebar<SidebarItem>.Section] {
        [
            .init(id: "browse", title: "浏览", rows: [.home, .zones, .popular, .live, .dynamics].map(entry)),
            .init(id: "mine", title: "我的", rows: [.favorites, .history, .watchLater, .downloads].map(entry)),
            // 设置已移出侧边栏：macOS 用原生独立设置窗口（菜单「设置…」⌘, 唤起）；
            // iOS 仍在底部 Tab / 我的页面里。
        ]
    }

    private func entry(_ item: SidebarItem) -> SourceListSidebar<SidebarItem>.Row {
        let badge: String? = (item == .downloads && !downloadManager.activeTasks.isEmpty)
            ? "\(downloadManager.activeTasks.count)"
            : nil
        return .init(id: item.rawValue, value: item, title: item.rawValue, systemImage: item.icon, badge: badge)
    }
    #endif

    /// 侧边栏底部账户信息卡片：仅展示纯个人信息，点击可查看详情/退出登录。
    private var accountBar: some View {
        VStack(spacing: 0) {
            Divider()
            if session.loggedIn {
                Button {
                    showAccountPanel = true
                } label: {
                    HStack(spacing: 10) {
                        avatar(url: session.user?.face ?? "", size: 34)
                        Text(session.user?.name ?? "同步中…")
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                        Spacer()
                    }
                    .padding(10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    showLogin = true
                } label: {
                    Label("扫码登录", systemImage: "qrcode")
                        .font(.callout.weight(.medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                }
                .buttonStyle(.borderedProminent)
                .padding(10)
            }
        }
        .popover(isPresented: $showAccountPanel, arrowEdge: .bottom) {
            AccountPanelView(showLogin: $showLogin)
                .environmentObject(session)
                // iPhone 上 popover 默认会被拉成整屏 sheet（与播放页各弹层同一处理）
                .biliPresentationCompactPopover()
        }
    }

    private func submitSearch() {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        submittedQuery = trimmed
        guard !trimmed.isEmpty else { return }
        #if os(macOS)
        selection = .search
        // 收起推荐词浮层：把焦点从搜索框交还出去（App Store 搜完也是收起建议列表）
        DispatchQueue.main.async {
            NSApp.keyWindow?.makeFirstResponder(nil)
        }
        #else
        // iOS 的搜索不在标签栏里，直接推进导航栈（与点站内搜索结果同一条路径）。
        // 这里必须**替换**整条路径而不是 append：`router.path` 是全局的、会残留上一个
        // 标签栈里的内容，直接 append 会让当前标签继承「视频详情 → 搜索页」这样的
        // 整条旧栈，返回按钮于是指向一个毫不相干的视频页。
        router.path = [AppRoute(search: trimmed)]
        #endif
    }

    private func avatar(url: String, size: CGFloat) -> some View {
        RemoteImage(url: Formatters.https(url), variant: .avatar)
            .frame(width: size, height: size)
            .clipShape(Circle())
    }
}

// MARK: - 导航栈共用件

extension RootView {
    /// 详情区的根页面。macOS 的单一导航栈与 iOS 的每个标签栈共用这一份。
    @ViewBuilder
    static func rootPage(for item: SidebarItem?, query: String) -> some View {
        switch item {
        case .home:
            #if os(iOS)
            HomeView()
            #else
            RecommendView()
            #endif
        case .zones:
            ZonesView()
        case .popular:
            PopularView()
        case .live:
            LiveFeedView()
        case .search:
            SearchView(query: query)
        case .dynamics:
            DynamicFeedView()
        case .favorites:
            FavoritesView()
        case .history:
            HistoryView()
        case .watchLater:
            WatchLaterView()
        case .downloads:
            #if os(macOS)
            OfflineCacheView()
                .navigationTitle("下载中心")
            #else
            OfflineCacheView()
            #endif
        case .settings:
            #if os(iOS)
            // iOS 的设置是**账户卡里的二级页**（见 `AccountCardSheet` 的「设置」行），
            // 不是标签页里的一页；这里留空实现只为让 switch 两端都能编译。
            EmptyView()
            #else
            SettingsView()
            #endif
        case .mine:
            MineView()
        case nil:
            RecommendView()
        }
    }
}

#if os(iOS)
/// 「我的」：顶部分段胶囊切 收藏 / 历史 / 稍后再看。
///
/// 账户信息不在这一页：入口移到右上角头像（`RootTopBar`），形态对齐 App Store；
/// 分区也升级成了顶层标签，于是这一页只剩三个列表板块。
private struct MineView: View {
    @State private var selection = LaunchArgs.initialSegment() ?? 0

    var body: some View {
        SegmentedPages(titles: ["收藏", "历史", "稍后再看", "关注", "缓存"],
                       selection: $selection,
                       pages: [
                           AnyView(FavoritesView()),
                           AnyView(HistoryView()),
                           AnyView(WatchLaterView()),
                           AnyView(FollowingListView()),
                           AnyView(OfflineCacheView()),
                       ])
            .navigationBarTitleDisplayMode(.inline)
    }
}
#else
/// macOS 走侧边栏，不存在紧凑宽度下的「我的」聚合页。
/// 保留一个空实现，让 `RootView.rootPage` 的 switch 两端都能编译。
private struct MineView: View {
    var body: some View { EmptyView() }
}
#endif

private struct DownloadToastHost: View {
    @ObservedObject private var manager = DownloadManager.shared

    var body: some View {
        if let message = manager.toastMessage {
            Label(message, systemImage: "arrow.down.circle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .biliGlass(Capsule(), interactive: false)
                .padding(.bottom, 22)
                .allowsHitTesting(false)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

/// 启动参数（视觉回归用）。`-openVideo <bvid>` 让应用起来就落在视频详情页，
/// 免去模拟器无 GUI 时「点不进目标页面」的麻烦；正常启动不带参数，零影响。
public enum LaunchArgs {
    private static var consumed = false

    public static func takeOpenVideoBvid() -> String? {
        guard !consumed else { return nil }
        consumed = true
        let args = ProcessInfo.processInfo.arguments
        guard let idx = args.firstIndex(of: "-openVideo"), idx + 1 < args.count else { return nil }
        return args[idx + 1]
    }

    /// `-tab <rawValue>`：启动后直接选中该标签（截图验证用，如 `-tab 我的`）。
    static func initialTab() -> RootView.SidebarItem? {
        let args = ProcessInfo.processInfo.arguments
        guard let idx = args.firstIndex(of: "-tab"), idx + 1 < args.count else { return nil }
        return RootView.SidebarItem(rawValue: args[idx + 1])
    }

    /// `-segment <n>`：启动后首页/「我的」直接落在第 n 个分段（截图验证用，从 0 计）。
    public static func initialSegment() -> Int? {
        let args = ProcessInfo.processInfo.arguments
        guard let idx = args.firstIndex(of: "-segment"), idx + 1 < args.count else { return nil }
        return Int(args[idx + 1])
    }

    /// `-openSearch`：起来就推进空词搜索页（截图验证用；只被第一个标签栈消费一次）。
    private static var searchConsumed = false
    public static func takeOpenSearch() -> Bool {
        guard !searchConsumed else { return false }
        searchConsumed = true
        return ProcessInfo.processInfo.arguments.contains("-openSearch")
    }

    /// `-openUp <mid>`：起来就落进 UP 主主页（截图验证用，同 `-openVideo`）。
    private static var upConsumed = false
    public static func takeOpenUpMid() -> Int? {
        guard !upConsumed else { return nil }
        upConsumed = true
        let args = ProcessInfo.processInfo.arguments
        guard let idx = args.firstIndex(of: "-openUp"), idx + 1 < args.count,
              let mid = Int(args[idx + 1]) else { return nil }
        return mid
    }

    /// `-openLive <房间号>`：起来就落进直播间（截图验证用，同 `-openVideo`）。
    /// 直播播放器与视频播放器共用同一套自建呈现层，改完必须能单独验到。
    private static var liveConsumed = false
    public static func takeOpenLiveRoomId() -> Int? {
        guard !liveConsumed else { return nil }
        liveConsumed = true
        let args = ProcessInfo.processInfo.arguments
        guard let idx = args.firstIndex(of: "-openLive"), idx + 1 < args.count,
              let roomId = Int(args[idx + 1]) else { return nil }
        return roomId
    }

    /// `-account`：启动即展开右上角账户卡片（截图验证用）。
    public static var accountPreview: Bool {
        ProcessInfo.processInfo.arguments.contains("-account")
            || accountSettingsPreview
    }

    /// `-accountSettings`：启动即展开账户卡并停在其中的「设置」页（截图验证用）。
    public static var accountSettingsPreview: Bool {
        ProcessInfo.processInfo.arguments.contains("-accountSettings")
    }

    /// `-openDeep <bvid>`：起来就压两层栈（视频详情 → 搜索页）。
    /// 专门用来验证 iOS 15 档「链式 push」的多级渲染与返回（单层看不出问题）。
    private static var deepConsumed = false
    public static func takeOpenDeepBvid() -> String? {
        guard !deepConsumed else { return nil }
        deepConsumed = true
        let args = ProcessInfo.processInfo.arguments
        guard let idx = args.firstIndex(of: "-openDeep"), idx + 1 < args.count else { return nil }
        return args[idx + 1]
    }
}

/// 单个标签页自己的导航栈。动机见 `RootView.tabStack(_:)` 的说明。
private struct TabNavStack: View {
    let item: RootView.SidebarItem
    let query: String
    let isSelected: Bool
    @EnvironmentObject private var router: AppRouter
    @State private var path: [AppRoute] = []
    @State private var didInitialSync = false
    @StateObject private var tabVisibility = TabVisibility()
    /// 本栈专属的卡片 zoom 命名空间（见 `VideoHeroTransition.swift`）：
    /// keep-alive 下多栈并存，同名视频会同时出现在多个标签里，必须每栈一份。
    @Namespace private var heroNS

    var body: some View {
        return BiliNavigationStack(path: $path,
                                   vis: tabVisibility,
                                   heroNS: heroNS) {
            RootView.rootPage(for: item, query: query)
                // 顶栏动作（右上角头像）只挂在根页：推入详情后自然收起（App Store 同款）。
                // 账户卡里的「设置」是这张卡内的二级页，所以顶栏不再需要单独的设置入口。
                .biliRootTopBar()
        }
        // 卡片源端（列表里的 NavigationLink）从这里拿命名空间；目的端按上文显式传参。
        .environment(\.videoHeroNS, heroNS)
        // 详情页靠这个判断"我所在的标签还可见吗"，避免隐藏标签被全局 path 计数唤醒
        .environment(\.isTabVisible, isSelected)
        .onAppear {
            tabVisibility.isVisible = isSelected
        }
        // 新建即选中（首次访问某页）时 onChange(of: isSelected) 不会触发，router.path
        // 会停在上一个栈的路径上：这里补一次镜像，保证它始终等于**可见栈**的路径——
        // 切回时的 path 计数恢复（`newCount == navBaseCount`）全靠这个不变量。
        // （用 .task 而不是 .onAppear：实测后者的镜像没跑到。）
        .task {
            // 视觉回归用：`-openVideo <bvid>` 启动时直接把本栈落到视频详情页。
            // 模拟器没有 GUI、点不了屏，排版改动靠它直达目标页面截前后对比图。
            // 正常启动不带该参数，且只被第一个标签栈消费一次，行为零影响。
            if isSelected, let bvid = LaunchArgs.takeOpenVideoBvid(), path.isEmpty {
                path = [AppRoute(video: bvid)]
            }
            // `-openSearch`：直达空词搜索页（截图验证用）
            if isSelected, LaunchArgs.takeOpenSearch(), path.isEmpty {
                path = [AppRoute(search: "")]
            }
            // `-openDeep <bvid>`：压两层（视频详情 → 搜索页），验证多级 push/返回
            if isSelected, let bvid = LaunchArgs.takeOpenDeepBvid(), path.isEmpty {
                path = [AppRoute(video: bvid), AppRoute(search: "原神")]
            }
            // `-openLive <房间号>`：直达直播间（截图验证用）
            if isSelected, let roomId = LaunchArgs.takeOpenLiveRoomId(), path.isEmpty {
                path = [AppRoute(live: roomId)]
            }
            // `-openUp <mid>`：直达 UP 主主页（截图验证用）
            if isSelected, let mid = LaunchArgs.takeOpenUpMid(), path.isEmpty {
                path = [AppRoute(up: mid)]
            }
            if isSelected, path != router.path {
                // 冷启动通过 Deep Link / Handoff 唤起时 router.path 已有路由，
                // 首次同步应采纳它而不是被空 path 抹掉。
                if !didInitialSync && path.isEmpty && !router.path.isEmpty {
                    path = router.path
                } else {
                    router.path = path
                }
            }
            didInitialSync = true
        }
        // 两个对 `isSelected` 的响应合并成一处（原先挂了两个 onChange，读起来像遗漏）：
        // ① 分区切走清栈；② 切回时重建详情页并镜像路径。
        .biliOnChange(of: isSelected) { _, nowSelected in
            AppLog.app.debug("[TAB] \(item.rawValue) selected=\(nowSelected) path=\(path.count)")
            tabVisibility.isVisible = nowSelected
            // 分区页：从其他页面切走时清掉栈，下次回来落在分区首页
            if !nowSelected, item == .zones, !path.isEmpty {
                path = []
            }
            // 切回本标签时仅镜像路径，不再清空重建 path（保留详情页播放与滚动状态）
            guard nowSelected, path != router.path else { return }
            router.path = path
        }
        // 外部程序化导航（搜索、评论里点视频、菜单栏卡片…）落进**当前**标签的栈。
        .biliOnChange(of: router.path) { _, incoming in
            AppLog.app.debug("[RPATH] \(item) sel=\(isSelected) router -> \(incoming.count) local=\(path.count)")
            guard isSelected, incoming != path else { return }
            path = incoming
        }
        // 本栈变化时回写，让 `router.path` 始终等于当前可见标签的路径。
        .biliOnChange(of: path) { _, outgoing in
            AppLog.app.debug("[PATH] \(item) -> \(outgoing.count) sel=\(isSelected) router=\(router.path.count)")
            guard isSelected, outgoing != router.path else { return }
            router.path = outgoing
        }
    }
}


#if os(iOS)
/// iOS / iPadOS 标签栏：iOS 18+ 使用新 `Tab` + `sidebarAdaptable`（iPad 可切侧栏）；
/// iOS 15–17 统一降级为原生 `TabView` + `.tabItem`。
private struct RootTabView: View {
    @Binding var selection: RootView.SidebarItem?
    let submittedQuery: String
    let tabStack: (RootView.SidebarItem) -> AnyView

    var body: some View {
        if #available(iOS 18.0, *) {
            TabView(selection: $selection) {
                Tab("首页", systemImage: RootView.SidebarItem.home.icon, value: RootView.SidebarItem.home) {
                    tabStack(.home)
                }
                Tab("分区", systemImage: RootView.SidebarItem.zones.icon, value: RootView.SidebarItem.zones) {
                    tabStack(.zones)
                }
                Tab("动态", systemImage: RootView.SidebarItem.dynamics.icon, value: RootView.SidebarItem.dynamics) {
                    tabStack(.dynamics)
                }
                Tab("我的", systemImage: RootView.SidebarItem.mine.icon, value: RootView.SidebarItem.mine) {
                    tabStack(.mine)
                }
                Tab("搜索", systemImage: RootView.SidebarItem.search.icon, value: RootView.SidebarItem.search, role: .search) {
                    tabStack(.search)
                }
            }
            .tabViewStyle(.sidebarAdaptable)
            .biliSensoryFeedback(.selection, trigger: selection)
        } else {
            TabView(selection: $selection) {
                tabStack(.home)
                    .tabItem { Label("首页", systemImage: RootView.SidebarItem.home.icon) }
                    .tag(Optional(RootView.SidebarItem.home))
                tabStack(.zones)
                    .tabItem { Label("分区", systemImage: RootView.SidebarItem.zones.icon) }
                    .tag(Optional(RootView.SidebarItem.zones))
                tabStack(.dynamics)
                    .tabItem { Label("动态", systemImage: RootView.SidebarItem.dynamics.icon) }
                    .tag(Optional(RootView.SidebarItem.dynamics))
                tabStack(.mine)
                    .tabItem { Label("我的", systemImage: RootView.SidebarItem.mine.icon) }
                    .tag(Optional(RootView.SidebarItem.mine))
                tabStack(.search)
                    .tabItem { Label("搜索", systemImage: RootView.SidebarItem.search.icon) }
                    .tag(Optional(RootView.SidebarItem.search))
            }
            .biliSensoryFeedback(.selection, trigger: selection)
        }
    }
}
#elseif os(macOS)
/// macOS 13–14 原生侧边栏搜索框（直接桥接 AppKit `NSSearchField` + 推荐词浮层），
/// 彻底规避旧版 SwiftUI `.searchable(placement: .sidebar)` 搭配 `NSOutlineView` 时
/// 搜索框消失、无法回车或无法 `⌘F` 聚焦的问题。
private struct LegacyMacSidebarSearchBar: View {
    @Binding var text: String
    let suggestions: [String]
    let onSubmit: () -> Void
    let onPickSuggestion: (String) -> Void
    @State private var isFocused = false

    private var showSuggestions: Bool {
        isFocused
            && !suggestions.isEmpty
            && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        MacNativeSearchField(
            text: $text,
            placeholder: "搜索视频 / UP 主",
            onSubmit: onSubmit,
            onFocusChange: { isFocused = $0 }
        )
        .frame(height: 28)
        .popover(isPresented: Binding(
            get: { showSuggestions },
            set: { if !$0 { isFocused = false } }
        ), arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(suggestions.prefix(8), id: \.self) { word in
                    Button {
                        isFocused = false
                        onPickSuggestion(word)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(word)
                                .font(.callout)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer(minLength: 8)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 6)
            .frame(minWidth: 190, maxWidth: 260)
        }
    }
}

private struct MacNativeSearchField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let onSubmit: () -> Void
    let onFocusChange: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = placeholder
        field.sendsWholeSearchString = false
        field.sendsSearchStringImmediately = false
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.handleAction(_:))
        field.stringValue = text
        return field
    }

    func updateNSView(_ nsView: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
    }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: MacNativeSearchField

        init(_ parent: MacNativeSearchField) {
            self.parent = parent
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
            parent.onFocusChange(true)
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            // 延迟一拍关闭浮层，确保点击推荐词 popover 内的按钮时动作先触发
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self else { return }
                self.parent.onFocusChange(false)
            }
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSSearchField else { return }
            let next = field.stringValue
            if parent.text != next {
                parent.text = next
            }
            parent.onFocusChange(true)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                guard !textView.hasMarkedText() else { return false }
                parent.onFocusChange(false)
                parent.onSubmit()
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                parent.onFocusChange(false)
                return false
            }
            return false
        }

        @objc func handleAction(_ sender: NSSearchField) {
            let value = sender.stringValue
            if parent.text != value {
                parent.text = value
            }
            if value.isEmpty {
                parent.onFocusChange(false)
            }
        }
    }
}
#endif
