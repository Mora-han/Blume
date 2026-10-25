import SwiftUI

/// 卡片 → 详情页的「App Store 式」zoom 转场（仅 iOS）。
///
/// 现象与动机：点卡片时，系统 `NavigationStack` 的默认 push 是「详情页从右侧滑入」，
/// 与 App Store「封面从卡片原地放大铺满、退出时缩回卡片」的观感不同。
/// 用 iOS 18 的 `matchedTransitionSource`（源端：卡片）+ `navigationTransition(.zoom)`
/// （目的端：详情页）即可让进入与退出共用同一个缩放动画 —— 返回按钮与侧滑都自动反播。
///
/// 参与的两类卡片：
/// - 视频卡片 → 视频详情（`VideoHeroID`，按 bvid 认源）；
/// - 纯图文动态卡片 → 动态详情（`DynamicHeroID`，按动态 id 认源）。
///   视频投稿动态点卡片是直接起播、卡片本体不是链接，本来就不走这条转场。
///
/// **iOS 15~17 自动降级**：这套 API 不存在时两处都退化为空操作，走系统默认的横向
/// push/返回动画。功能不受影响（照样进得去、回得来），只是少了那一段缩放。
///
/// 关键约束：
/// - **命名空间按导航栈一份**（`RootView.TabNavStack` 注入）：keep-alive 下多个标签栈同时
///   存活，同一个视频可能同时出现在「推荐」与「热门」里，共用一个 namespace 会产生
///   重复的源 id，动画会认错源。
/// - 两类卡片的 id 类型不同（`VideoHeroID` / `DynamicHeroID`）：同一个命名空间里
///   即使字符串相同也不会互相认领。
/// - 源端拿不到 namespace（理论上不会发生）就退回原样 push，绝不因此崩或静默吃掉跳转。
/// - 空 id 不参与（部分列表项可能缺 id），否则多个空 id 会在同一命名空间里撞车。
/// - macOS 与旧系统不参与：全部是空实现。
struct VideoHeroID: Hashable {
    let bvid: String
}

/// 纯图文动态卡片的 zoom 源 id（与视频 bvid 分属不同类型）。
struct DynamicHeroID: Hashable {
    let id: String
}

#if os(iOS)
private struct CardHeroNSKey: EnvironmentKey {
    static let defaultValue: Namespace.ID? = nil
}

extension EnvironmentValues {
    /// 本导航栈专属的卡片 zoom 命名空间；由 `RootView.TabNavStack` 注入。
    var cardHeroNS: Namespace.ID? {
        get { self[CardHeroNSKey.self] }
        set { self[CardHeroNSKey.self] = newValue }
    }
}

extension View {
    /// 源端：挂在承载 bvid 的 `NavigationLink` 上，声明「zoom 从这张卡片出发」。
    func videoHeroSource(_ bvid: String) -> some View {
        modifier(CardHeroSource(id: bvid.isEmpty ? nil : VideoHeroID(bvid: bvid)))
    }

    /// 源端（纯图文动态）：挂在动态卡片的 `NavigationLink` 上。
    func dynamicHeroSource(_ id: String) -> some View {
        modifier(CardHeroSource(id: id.isEmpty ? nil : DynamicHeroID(id: id)))
    }

    /// 目的端：挂在 `navigationDestination` 里的详情页上，声明「zoom 落到这里」。
    @ViewBuilder
    func videoHeroDestination(_ bvid: String, in ns: Namespace.ID) -> some View {
        if #available(iOS 18.0, *) {
            navigationTransition(.zoom(sourceID: VideoHeroID(bvid: bvid), in: ns))
        } else {
            // iOS 15~17：没有 zoom 转场，保留系统默认 push（功能不变）
            self
        }
    }

    /// 目的端（动态详情）：源端没有对应卡片时，系统自动退回默认 push。
    @ViewBuilder
    func dynamicHeroDestination(_ id: String, in ns: Namespace.ID) -> some View {
        if #available(iOS 18.0, *), !id.isEmpty {
            navigationTransition(.zoom(sourceID: DynamicHeroID(id: id), in: ns))
        } else {
            self
        }
    }
}

/// 两类卡片共用的源端实现：差别只在 id 的具体类型。
private struct CardHeroSource<ID: Hashable>: ViewModifier {
    /// `nil` 表示这个列表项不参与转场（id 为空）。
    let id: ID?
    @Environment(\.cardHeroNS) private var ns

    @ViewBuilder
    func body(content: Content) -> some View {
        // 空 id、无 namespace、或系统不支持 zoom 都退回原样 push。
        if #available(iOS 18.0, *), let ns, let id {
            content.matchedTransitionSource(id: id, in: ns)
        } else {
            content
        }
    }
}
#else
extension EnvironmentValues {
    /// macOS 上无意义，但 `TabNavStack` 两端共用注入语句，给个可写的空壳。
    var cardHeroNS: Namespace.ID? {
        get { nil }
        set {}
    }
}

extension View {
    func videoHeroSource(_ bvid: String) -> some View { self }
    func dynamicHeroSource(_ id: String) -> some View { self }
    func videoHeroDestination(_ bvid: String, in ns: Namespace.ID) -> some View { self }
    func dynamicHeroDestination(_ id: String, in ns: Namespace.ID) -> some View { self }
}
#endif
