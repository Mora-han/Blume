import SwiftUI

/// 站内所有可推入页面的集中定义（iOS 16+ / macOS 13+ 走原生 `NavigationStack`，iOS 15 走原生 `NavigationView(.stack)`）。
public enum RouteKey: Hashable {
    case video(bvid: String)
    case up(mid: Int)
    case partition(tid: Int, name: String)
    case search(query: String)
    case dynamic(id: String)
    case live(roomId: Int)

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

// MARK: - 路由 → 页面

private struct BiliTabVisibilityKey: EnvironmentKey {
    static let defaultValue: TabVisibility? = nil
}

extension EnvironmentValues {
    var biliTabVisibility: TabVisibility? {
        get { self[BiliTabVisibilityKey.self] }
        set { self[BiliTabVisibilityKey.self] = newValue }
    }
}

extension RouteKey {
    @ViewBuilder
    func destination(vis: TabVisibility, heroNS: Namespace.ID?) -> some View {
        Group {
            switch self {
            case .video(let bvid):
                if let heroNS {
                    VideoDetailView(bvid: bvid)
                        .environmentObject(vis)
                        .videoHeroDestination(bvid, in: heroNS)
                } else {
                    VideoDetailView(bvid: bvid)
                        .environmentObject(vis)
                }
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
        .modifier(InlineNavTitle())
    }
}

struct InlineNavTitle: ViewModifier {
    func body(content: Content) -> some View {
        #if os(iOS)
        content.navigationBarTitleDisplayMode(.inline)
        #else
        content
        #endif
    }
}

// MARK: - 值型导航链接

protocol BiliRoute {
    var routeKey: RouteKey { get }
}

extension String: BiliRoute {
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

struct BiliLink<Label: View>: View {
    public let key: RouteKey
    @ViewBuilder var label: Label
    @Environment(\.biliTabVisibility) private var envVis
    @Environment(\.videoHeroNS) private var envHeroNS

    init(key: RouteKey, @ViewBuilder label: () -> Label) {
        self.key = key
        self.label = label()
    }

    init<Value: BiliRoute>(value: Value, @ViewBuilder label: () -> Label) {
        self.init(key: value.routeKey, label: label)
    }

    @ViewBuilder
    var body: some View {
        if #available(iOS 16.0, macOS 13.0, *) {
            NavigationLink(value: AppRoute(key)) {
                label
            }
            .modifier(VideoPrewarmModifier(key: key))
        } else {
            NavigationLink {
                key.destination(vis: envVis ?? TabVisibility(), heroNS: envHeroNS)
                    .environment(\.biliTabVisibility, envVis)
                    .environment(\.videoHeroNS, envHeroNS)
            } label: {
                label
            }
            .modifier(VideoPrewarmModifier(key: key))
        }
    }
}

/// 统一在所有视频入口链接上挂起播预热：
/// - **iOS / iPadOS**：手指点下瞬间与系统缩放推入转场并行预拉详情、playurl 与 `init+sidx`；
/// - **macOS**：鼠标悬停 180ms 后静默预热，点击时几乎 0ms 命中有数据直接起播。
private struct VideoPrewarmModifier: ViewModifier {
    let key: RouteKey
    #if os(macOS)
    @State private var hoverTask: Task<Void, Never>?
    #endif

    @ViewBuilder
    func body(content: Content) -> some View {
        if case .video(let bvid) = key, !bvid.isEmpty {
            #if os(macOS)
            content
                .onHover { hovering in
                    hoverTask?.cancel()
                    hoverTask = nil
                    guard hovering else { return }
                    hoverTask = Task {
                        await Task.biliSleep(milliseconds: 180)
                        guard !Task.isCancelled else { return }
                        VideoStartupPreloader.shared.prewarm(bvid: bvid)
                    }
                }
                .simultaneousGesture(
                    TapGesture().onEnded {
                        VideoStartupPreloader.shared.prewarm(bvid: bvid)
                    }
                )
            #else
            content
                .simultaneousGesture(
                    TapGesture().onEnded {
                        VideoStartupPreloader.shared.prewarm(bvid: bvid)
                    }
                )
            #endif
        } else {
            content
        }
    }
}

// MARK: - 弹窗内轻量导航容器（iOS 16+ / macOS 13+ 用 NavigationStack，iOS 15 用 NavigationView(.stack)）

struct BiliModalNavigation<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        if #available(iOS 16.0, macOS 13.0, *) {
            NavigationStack {
                content()
            }
        } else {
            #if os(iOS)
            NavigationView {
                content()
            }
            .navigationViewStyle(.stack)
            #else
            NavigationView {
                content()
            }
            #endif
        }
    }
}

// MARK: - 主标签导航栈容器（iOS 16+ / macOS 13+ 用 NavigationStack，iOS 15 用原生 NavigationView(.stack)）

struct BiliNavigationStack<Content: View>: View {
    @Binding var path: [AppRoute]
    let vis: TabVisibility
    let heroNS: Namespace.ID
    @ViewBuilder var content: () -> Content

    var body: some View {
        if #available(iOS 16.0, macOS 13.0, *) {
            NavigationStack(path: $path) {
                content()
                    .navigationDestination(for: AppRoute.self) { route in
                        route.key.destination(vis: vis, heroNS: heroNS)
                            .environment(\.biliTabVisibility, vis)
                            .environment(\.videoHeroNS, heroNS)
                    }
            }
            .environment(\.biliTabVisibility, vis)
            .environment(\.videoHeroNS, heroNS)
        } else {
            #if os(iOS)
            NavigationView {
                content()
            }
            .navigationViewStyle(.stack)
            .environment(\.biliTabVisibility, vis)
            .environment(\.videoHeroNS, heroNS)
            #else
            NavigationView {
                content()
            }
            .environment(\.biliTabVisibility, vis)
            .environment(\.videoHeroNS, heroNS)
            #endif
        }
    }
}
