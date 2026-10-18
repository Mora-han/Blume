import SwiftUI

/// 站内所有可推入页面的集中定义。
///
/// 动机：新系统用 `NavigationStack(path:)` + `navigationDestination`，iOS 15 只有
/// `NavigationView` + `NavigationLink(isActive:)`。两条路的 API 完全不同，但**路径语义
/// 必须一致**——详情页靠 `router.path.count` 判断「我上面又被推了一层」来暂停播放、
/// 返回时恢复；搜索提交、菜单栏卡片也靠它做程序化导航。
///
/// 所以这里把六种页面收进一个 `RouteKey`：两档共用同一份「路由 → 页面」映射，
/// 也共用同一个 `[AppRoute]` 路径。差别只在渲染器：
///
/// - 新系统（iOS 16+）：`NavigationStack(path:)` + `navigationDestination(for:)`；
/// - iOS 15：`LegacyProgrammaticLink` + `BiliLink` 直连目的地（见文件末的说明）。
public enum RouteKey: Hashable {
    case video(bvid: String)
    case up(mid: Int)
    case partition(tid: Int, name: String)
    case search(query: String)
    case dynamic(id: String)
    case live(roomId: Int)

    /// 稳定的等值身份（`AppRoute` 的 `Hashable` 按它算），保证同一页面在两档里
    /// 都被认成「同一个」。
    public var id: String {
        switch self {
        case .video(let bvid): return "video:\(bvid)"
        case .up(let mid): return "up:\(mid)"
        case .partition(let tid, let name): return "partition:\(tid):\(name)"
        case .search(let query): return "search:\(query)"
        case .dynamic(let id): return "dynamic:\(id)"
        case .live(let roomId): return "live:\(roomId)"
        }
    }
}

/// 导航路径上的一个元素。
///
/// 包一层而不是直接用 `RouteKey`：日后要给某一页带额外信息（来源位置、转场来源卡片）时
/// 只改这里，两档的路径类型都不用动。
public struct AppRoute: Hashable {
    public let key: RouteKey

    public init(_ key: RouteKey) { self.key = key }
    public init(video bvid: String) { key = .video(bvid: bvid) }
    public init(up mid: Int) { key = .up(mid: mid) }
    public init(partition tid: Int, name: String) { key = .partition(tid: tid, name: name) }
    public init(search query: String) { key = .search(query: query) }
    public init(dynamic id: String) { key = .dynamic(id: id) }
    public init(live roomId: Int) { key = .live(roomId: roomId) }

    public func hash(into hasher: inout Hasher) { hasher.combine(key.id) }
    public static func == (lhs: AppRoute, rhs: AppRoute) -> Bool { lhs.key.id == rhs.key.id }
}

// MARK: - 路由 → 页面（两档共用）

extension RouteKey {
    /// `vis` 是本栈的可见性信号：必须**显式传参**再逐目的地 `environmentObject` 注入
    /// （实测写成自定义环境值时，push 出来的详情页上会静默失效，见 `biliNavDestinations`）。
    /// `heroNS` 是本栈专属的卡片 zoom 命名空间。
    @ViewBuilder
    func destination(vis: TabVisibility, heroNS: Namespace.ID) -> some View {
        Group {
        switch self {
        case .video(let bvid):
            VideoDetailView(bvid: bvid)
                .environmentObject(vis)
                .videoHeroDestination(bvid, in: heroNS)
        case .up(let mid):
            UpProfileView(mid: mid)
        case .partition(let tid, let name):
            PartitionVideosView(zone: BiliZone(id: tid, name: name, icon: "play.rectangle"))
        case .search(let query):
            SearchView(query: query)
        case .dynamic(let id):
            DynamicDetailView(id: id)
        case .live(let roomId):
            LiveDetailView(route: LiveRoute(roomId: roomId))
                .environmentObject(vis)
        }
        }
        // 统一压成 inline 标题：见 `InlineNavTitle`
        .modifier(InlineNavTitle())
    }
}

/// 把导航标题固定为 inline 模式。
///
/// iOS 15 的 `NavigationView` 默认 `.automatic`：只要页面调用了
/// `navigationTitle` 而没指定模式，就会按**大标题**排版，标题区高约 96pt，
/// 内容整体被压下去——也就是「每个页面顶部一大块空白」。
/// 本 App 的详情页（直播间 / UP 主页 / 动态详情 / 分区排行）都会设标题，
/// 所以在目的地这一层统一压成 inline（标准 44pt），两代系统观感一致。
struct InlineNavTitle: ViewModifier {
    func body(content: Content) -> some View {
        #if os(iOS)
        content.navigationBarTitleDisplayMode(.inline)
        #else
        content
        #endif
    }
}

// MARK: - 编程式导航通道

/// iOS 15 档里列表项要走 `Button`，需要拿到「往路径里 append」的能力。
/// 新档不用它（`NavigationLink(value:)` 自带），但环境值两档都注入，`BiliLink` 写得一致。
final class BiliRouteSink {
    var push: (RouteKey) -> Void = { _ in }
    /// 目的页消失（用户返回）时把镜像路径砍回一层。
    var pop: (RouteKey) -> Void = { _ in }
    /// 最近一次由「用户点按」写进路径的路由。导航容器据此判断某次路径变化是点按
    /// 产生的镜像（不该再触发程序化 push），还是代码发起的跳转（需要驱动 push）。
    var lastMirrored: RouteKey?
}

/// 旧档构造目的地时需要的导航上下文（可见性信号 + hero 命名空间）。
struct BiliNavContext {
    let vis: TabVisibility
    let heroNS: Namespace.ID
}

private struct BiliNavContextKey: EnvironmentKey {
    static let defaultValue: BiliNavContext? = nil
}

extension EnvironmentValues {
    var biliNavContext: BiliNavContext? {
        get { self[BiliNavContextKey.self] }
        set { self[BiliNavContextKey.self] = newValue }
    }
}

private struct BiliRouteSinkKey: EnvironmentKey {
    static let defaultValue: BiliRouteSink? = nil
}

extension EnvironmentValues {
    var biliRouteSink: BiliRouteSink? {
        get { self[BiliRouteSinkKey.self] }
        set { self[BiliRouteSinkKey.self] = newValue }
    }
}

// MARK: - 统一的「值型链接」

/// 列表项点一下进详情，替代 `NavigationLink(value:)`（iOS 16+）：
///
/// - 新系统：转成 `NavigationLink(value: AppRoute)`，照旧由 `navigationDestination` 分发，
///   路径、返回栈、hero 转场全都不变；
/// - iOS 15：转成 `NavigationLink(destination:)` 直连目的地，并在目的页生命周期里
///   维护 `path` 镜像（旧系统没有路径驱动的导航，直连是唯一可靠形态）。
///
/// 两档**路径语义完全一致**（同一份 `[AppRoute]`），所以详情页的「被盖住 / 返回」判定、
/// 程序化导航、标签切回重建都不用分档处理。
struct BiliLink<Label: View>: View {
    public let key: RouteKey
    @ViewBuilder var label: Label
    @Environment(\.biliRouteSink) private var sink
    @Environment(\.biliNavContext) private var navContext

    init(key: RouteKey, @ViewBuilder label: () -> Label) {
        self.key = key
        self.label = label()
    }

    /// iOS 15 档的目的地。`vis` / `heroNS` 从环境取（由 `BiliNavigationStack` 注入），
    /// 与新版 `navigationDestination` 里那份完全同源。
    @ViewBuilder
    private func deliverDestination() -> some View {
        if let navContext {
            key.destination(vis: navContext.vis, heroNS: navContext.heroNS)
        }
    }

    var body: some View {
        if #available(iOS 16.0, macOS 13.0, *), BiliCompat.hasModern(.navigationStack) {
            NavigationLink(value: AppRoute(key)) {
                label
                    .videoHeroSourceForRoute(key)
            }
        } else {
            // iOS 15：直连目的地。这是旧系统唯一可靠的 push 形态（见文件末的说明
            // 顶部关于 isActive 的说明）。目的页出现/消失时维护 path 镜像，让
            // `router.path.count` 的判定与新版完全一致。
            NavigationLink {
                deliverDestination()
                    .onAppear { sink?.push(key) }
                    .onDisappear { sink?.pop(key) }
            } label: {
                label
            }
        }
    }
}

extension View {
    /// 按路由值挂 hero 源端：只有视频详情参与 zoom 转场，其余原样返回。
    @ViewBuilder
    func videoHeroSourceForRoute(_ key: RouteKey) -> some View {
        switch key {
        case .video(let bvid):
            videoHeroSource(bvid)
        default:
            self
        }
    }
}

// MARK: - 既有路由值 → 统一路由

/// 原有六种路由值（`String` 代 bvid、`UpRoute` …）统一映射到 `RouteKey`。
///
/// 这样二十多处 `NavigationLink(value:)` 只把词换成 `BiliLink(value:)`，
/// 值本身不动；两档渲染器都由 `RouteKey` 驱动。
protocol BiliRoute {
    var routeKey: RouteKey { get }
}

extension String: BiliRoute {
    /// 裸 `String` 在导航里一律表示视频 bvid（历史遗留约定）。
    var routeKey: RouteKey { .video(bvid: self) }
}

extension UpRoute: BiliRoute {
    var routeKey: RouteKey { .up(mid: mid) }
}

extension PartitionRoute: BiliRoute {
    var routeKey: RouteKey { .partition(tid: tid, name: name) }
}

extension SearchRoute: BiliRoute {
    var routeKey: RouteKey { .search(query: query) }
}

extension DynamicRoute: BiliRoute {
    var routeKey: RouteKey { .dynamic(id: id) }
}

extension LiveRoute: BiliRoute {
    var routeKey: RouteKey { .live(roomId: roomId) }
}

extension AppRoute: BiliRoute {
    var routeKey: RouteKey { key }
}

extension BiliLink {
    /// 用既有路由值构造（`BiliLink(value: bvid)` / `BiliLink(value: UpRoute(mid:))`）。
    init<Value: BiliRoute>(value: Value, @ViewBuilder label: () -> Label) {
        self.init(key: value.routeKey, label: label)
    }
}

// MARK: - 统一导航容器

/// 导航容器统一入口：新系统 `NavigationStack`，iOS 15 `NavigationView` + 直连链接。
///
/// 两档共用同一个 `[AppRoute]` 路径与同一份「路由 → 页面」映射，所以上层（`TabNavStack`）
/// 完全不用分档。`routeSink` 在这里注入：iOS 15 的 `BiliLink` 靠它把点击变成 push；
/// 新档给了也无害（`NavigationLink(value:)` 自己会走 `navigationDestination`）。
struct BiliNavigationStack<Root: View>: View {
    @Binding var path: [AppRoute]
    /// 旧档的「开屏直达」通道（`-openVideo` / `-openSearch` / `-openLive` / 搜索提交）。
    ///
    /// iOS 15 上不能用 `path` 驱动多层展开（视图树重建会让已 push 的层塌回根页），
    /// 所以程序化 push 单独走这一条**单层**链接；用户点按产生的层由 `BiliLink`
    /// 直连目的地推出来，同样只维持一层镜像。两套互不干扰。
    @Binding var programmatic: AppRoute?
    let vis: TabVisibility
    let heroNS: Namespace.ID
    @ViewBuilder var root: Root

    var body: some View {
        #if os(iOS)
        if #available(iOS 16.0, *), BiliCompat.hasModern(.navigationStack) {
            NavigationStack(path: $path) {
                // 这里**不**挂 hero 转场代理：SwiftUI 自己的 `NavigationStack` 不走
                // `UINavigationControllerDelegate` 的转场回调（实测 push/pop 全程不询问
                // animator），挂了也只能原样透传，白担一层代理的风险。
                // iOS 16/17 保留系统 push；iOS 15 的 `NavigationView` 才走自建 hero
                // （见下面那个分支）；iOS 18+ 有系统 zoom。
                root.biliNavDestinationsTable(vis: vis, heroNS: heroNS)
            }
            .environment(\.biliRouteSink, sink)
            .environment(\.biliNavContext, BiliNavContext(vis: vis, heroNS: heroNS))
        } else {
            NavigationView {
                root
                    // 卡片 → 详情页的 hero 转场（iOS 15 没有系统 zoom，见 `HeroZoomTransition`）。
                    // 挂在根页：零尺寸、不可见，只负责给本栈的 UINavigationController 装代理。
                    .biliHeroTransitionHost()
                    // **强制 inline 标题模式**。
                    //
                    // iOS 15 的 `NavigationView` 默认走 `.automatic`，在没有标题时
                    // 仍会按「大标题」预留一整块高度（约 52pt）——面板上就是页面
                    // 顶部一条很大的空白，内容被整体压低。新系统的 `NavigationStack`
                    // 没有这个行为，所以只有旧档看起来"顶上多一大截"。
                    // inline 模式把导航栏固定成标准 44pt：返回按钮、标题都照常显示。
                    .navigationBarTitleDisplayMode(.inline)
                    .background {
                        LegacyProgrammaticLink(active: $programmatic, vis: vis, heroNS: heroNS)
                    }
                    .navigationViewStyle(.stack)
            }
            .navigationViewStyle(.stack)
            .environment(\.biliRouteSink, sink)
            .environment(\.biliNavContext, BiliNavContext(vis: vis, heroNS: heroNS))
            // 旧档里 `path` 只是镜像 + 意图：用户点按产生的镜像已经在屏上了，跳过；
            // 由代码写入的（开屏参数、搜索提交、菜单栏卡片）则驱动程序化 push。
            .biliOnChange(of: path) { _, newPath in
                guard let target = newPath.last else {
                    programmatic = nil
                    return
                }
                if sink.lastMirrored == target.key {
                    sink.lastMirrored = nil
                    return
                }
                programmatic = target
            }
        }
        #else
        NavigationStack(path: $path) {
            root.biliNavDestinationsTable(vis: vis, heroNS: heroNS)
        }
        .environment(\.biliRouteSink, sink)
        .environment(\.biliNavContext, BiliNavContext(vis: vis, heroNS: heroNS))
        #endif
    }

    /// 把「append 一层」暴露给旧档的 `BiliLink`。
    @State private var sinkStorage = BiliRouteSink()

    private var sink: BiliRouteSink {
        let sink = sinkStorage
        sink.push = { key in
            // 只镜像一层：旧档用户点按产生的层由系统维护返回栈
            sinkStorage.lastMirrored = key
            path = [AppRoute(key)]
        }
        sink.pop = { _ in path = [] }
        return sink
    }
}

extension View {
    /// 全部导航目的地（新版 `NavigationStack` 用这一份）。
    ///
    /// `vis`（本栈可见性信号）必须**显式传参**再逐目的地 `environmentObject` 注入：
    /// 实测把注入写在链外或链尾，push 出来的详情页都拿不到（缺 EnvironmentObject 直接
    /// 崩溃；自定义环境值则静默失效、onChange 永不触发）。
    ///
    /// `heroNS` 是本栈 hero 命名空间：视频详情页用它接上卡片 zoom 转场。
    func biliNavDestinationsTable(vis: TabVisibility, heroNS: Namespace.ID) -> some View {
        modifier(NavDestinationsTable(vis: vis, heroNS: heroNS))
    }
}

private struct NavDestinationsTable: ViewModifier {
    let vis: TabVisibility
    let heroNS: Namespace.ID

    func body(content: Content) -> some View {
        if #available(iOS 16.0, macOS 13.0, *), BiliCompat.hasModern(.navigationStack) {
            content
                .navigationDestination(for: AppRoute.self) { route in
                    route.key.destination(vis: vis, heroNS: heroNS)
                }
                // 直接推 `String`（bvid）的旧调用点仍然有效：原生与 AppRoute 等价
                .navigationDestination(for: String.self) { bvid in
                    RouteKey.video(bvid: bvid).destination(vis: vis, heroNS: heroNS)
                }
        } else {
            // iOS 15：目的地由 `BiliLink` 直连，这里无需再挂
            content
        }
    }
}

#if os(iOS)
/// 旧档的「程序化直达」单层链接（开屏参数、搜索提交等由代码发起的 push）。
///
/// 与 `BiliLink` 的区别：`BiliLink` 是用户点按（系统允许直接开），这一条是**代码**发起。
/// iOS 15 对待 `isActive` 初始为 true 的链接会忽略，所以这里先用内部 false、
/// 在根页出现后的下一帧再置 true——单层场景下这个时序是可靠的（多层不可靠，
/// 故本容器只支持一层程序化 push，更深的层由用户继续点按产生）。
@available(iOS, deprecated: 16.0, message: "iOS 15 档的程序化 push 载体")
struct LegacyProgrammaticLink: View {
    @Binding var active: AppRoute?
    let vis: TabVisibility
    let heroNS: Namespace.ID

    @State private var isShowing = false

    var body: some View {
        NavigationLink(isActive: $isShowing) {
            if let active {
                active.key.destination(vis: vis, heroNS: heroNS)
            }
        } label: {
            EmptyView()
        }
        .frame(width: 0, height: 0)
        .hidden()
        .onAppear { sync(animated: false) }
        .biliOnChange(of: active) { _, _ in sync(animated: true) }
        .biliOnChange(of: isShowing) { _, showing in
            // 用户返回：清空通道（不碰 path 镜像，那由 BiliLink 自己维护）
            if !showing, active != nil { active = nil }
        }
    }

    private func sync(animated: Bool) {
        guard active != nil else {
            isShowing = false
            return
        }
        // 下一帧再激活：本链接那时才真正挂进导航栈
        DispatchQueue.main.async { isShowing = true }
    }
}
#endif
