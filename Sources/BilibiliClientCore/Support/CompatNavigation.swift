import SwiftUI

/// 站内所有可推入页面的集中定义（纯原生 `NavigationStack` + `navigationDestination`）。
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

extension RouteKey {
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
                    .upHeroDestination(mid, in: heroNS)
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

    init(key: RouteKey, @ViewBuilder label: () -> Label) {
        self.key = key
        self.label = label()
    }

    init<Value: BiliRoute>(value: Value, @ViewBuilder label: () -> Label) {
        self.init(key: value.routeKey, label: label)
    }

    var body: some View {
        NavigationLink(value: AppRoute(key)) {
            label
        }
    }
}

// MARK: - 纯原生 NavigationStack 容器

struct BiliNavigationStack<Content: View>: View {
    @Binding var path: [AppRoute]
    let vis: TabVisibility
    let heroNS: Namespace.ID
    @ViewBuilder var content: () -> Content

    var body: some View {
        NavigationStack(path: $path) {
            content()
                .navigationDestination(for: AppRoute.self) { route in
                    route.key.destination(vis: vis, heroNS: heroNS)
                }
        }
    }
}
