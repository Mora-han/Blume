import SwiftUI

/// 视频卡片 → 详情页的「App Store 式」zoom 转场（仅 iOS）。
///
/// 现象与动机：点视频卡片时，系统 `NavigationStack` 的默认 push 是「详情页从右侧滑入」，
/// 与 App Store「封面从卡片原地放大铺满、退出时缩回卡片」的观感不同。
/// 用 iOS 18 的 `matchedTransitionSource`（源端：卡片）+ `navigationTransition(.zoom)`
/// （目的端：详情页）即可让进入与退出共用同一个缩放动画 —— 返回按钮与侧滑都自动反播。
///
/// **iOS 15~17 自动降级**：这套 API 不存在时两处都退化为空操作，走系统默认的横向
/// push/返回动画。功能不受影响（照样进得去、回得来），只是少了那一段缩放。
///
/// 关键约束：
/// - **命名空间按导航栈一份**（`RootView.TabNavStack` 注入）：keep-alive 下多个标签栈同时
///   存活，同一个视频可能同时出现在「推荐」与「热门」里，共用一个 namespace 会产生
///   重复的源 id，动画会认错源。
/// - 源端拿不到 namespace（理论上不会发生）就退回原样 push，绝不因此崩或静默吃掉跳转。
/// - macOS 与旧系统不参与：全部是空实现。
struct VideoHeroID: Hashable {
    let bvid: String
}

struct UpHeroID: Hashable {
    let mid: Int
}

/// 轻量视频预览注册表（内存缓存 `bvid → 封面/标题/UP主`）：
/// 点击卡片进入 `VideoDetailView` 的第 0 毫秒（详情接口尚未返回前），即可在 16:9 播放器内
/// 同步 0ms 铺出内存缓存封面与标题，彻底消除平滑放大转场后的空白骨架占位页。
enum VideoPreviewRegistry {
    final class Entry {
        let pic: String
        let title: String
        let ownerName: String

        init(pic: String, title: String, ownerName: String) {
            self.pic = pic
            self.title = title
            self.ownerName = ownerName
        }
    }

    private static let cache: NSCache<NSString, Entry> = {
        let c = NSCache<NSString, Entry>()
        c.countLimit = 300
        return c
    }()

    static func register(bvid: String, pic: String, title: String, ownerName: String) {
        guard !bvid.isEmpty, !pic.isEmpty else { return }
        cache.setObject(Entry(pic: pic, title: title, ownerName: ownerName), forKey: bvid as NSString)
    }

    static func lookup(_ bvid: String) -> Entry? {
        guard !bvid.isEmpty else { return nil }
        return cache.object(forKey: bvid as NSString)
    }
}

#if os(iOS)
private struct VideoHeroNSKey: EnvironmentKey {
    static let defaultValue: Namespace.ID? = nil
}

extension EnvironmentValues {
    /// 本导航栈专属的 hero 命名空间；由 `RootView.TabNavStack` 注入。
    var videoHeroNS: Namespace.ID? {
        get { self[VideoHeroNSKey.self] }
        set { self[VideoHeroNSKey.self] = newValue }
    }
}

extension View {
    /// 源端：挂在承载 bvid 的 `NavigationLink` 上，声明「zoom 从这张卡片出发」。
    func videoHeroSource(_ bvid: String) -> some View {
        modifier(VideoHeroSource(bvid: bvid))
    }

    /// 目的端：挂在 `navigationDestination` 里的详情页上，声明「zoom 落到这里」。
    func videoHeroDestination(_ bvid: String, in ns: Namespace.ID) -> some View {
        navigationTransition(.zoom(sourceID: VideoHeroID(bvid: bvid), in: ns))
    }

    /// UP 主页源端：挂在侧栏 UP 检视器面板或头像链接上，声明「全屏 UP 主页 zoom 从这里出发」。
    func upHeroSource(_ mid: Int) -> some View {
        modifier(UpHeroSource(mid: mid))
    }

    /// UP 主页目的端：挂在 `navigationDestination` 里的 `UpProfileView` 上，声明「zoom 落到这里」。
    func upHeroDestination(_ mid: Int, in ns: Namespace.ID) -> some View {
        navigationTransition(.zoom(sourceID: UpHeroID(mid: mid), in: ns))
    }
}

private struct VideoHeroSource: ViewModifier {
    let bvid: String
    @Environment(\.videoHeroNS) private var ns

    @ViewBuilder
    func body(content: Content) -> some View {
        if let ns, !bvid.isEmpty {
            content.matchedTransitionSource(id: VideoHeroID(bvid: bvid), in: ns)
        } else {
            content
        }
    }
}

private struct UpHeroSource: ViewModifier {
    let mid: Int
    @Environment(\.videoHeroNS) private var ns

    @ViewBuilder
    func body(content: Content) -> some View {
        if let ns, mid > 0 {
            content.matchedTransitionSource(id: UpHeroID(mid: mid), in: ns)
        } else {
            content
        }
    }
}
#else
extension EnvironmentValues {
    /// macOS 上无意义，但 `TabNavStack` 两端共用注入语句，给个可写的空壳。
    var videoHeroNS: Namespace.ID? {
        get { nil }
        set {}
    }
}

extension View {
    func videoHeroSource(_ bvid: String) -> some View { self }
    func videoHeroDestination(_ bvid: String, in ns: Namespace.ID) -> some View { self }
    func upHeroSource(_ mid: Int) -> some View { self }
    func upHeroDestination(_ mid: Int, in ns: Namespace.ID) -> some View { self }
}
#endif
