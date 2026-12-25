#if os(macOS)
import AppKit
#endif
import SwiftUI

/// 全局导航路由：供菜单栏卡片等“主界面之外”的位置触发主窗口跳转。
@MainActor
public final class AppRouter: ObservableObject {
    public static let shared = AppRouter()

    /// 主窗口详情区的导航路径。
    ///
    /// 用 `[AppRoute]` 而不是 `NavigationPath`：后者从 iOS 16 才有，而路径语义两档必须
    /// 完全一致（详情页靠 `path.count` 判断「被盖住 / 返回」，搜索提交与菜单栏卡片也靠
    /// 它做程序化导航）。`[AppRoute]` 在两端都能用，`NavigationStack` 也直接接受它。
    @Published public internal(set) var path: [AppRoute] = []

    public static let viewVideoActivityType = "com.mora.blume.viewVideo"

    /// 跳转到指定视频详情：激活主窗口（若被隐藏则一并唤回）并推入对应页面。
    public func openVideo(_ bvid: String) {
        guard !bvid.isEmpty else { return }
        let route = AppRoute(video: bvid)
        if path.last != route {
            path.append(route)
        }
        #if os(iOS)
        AccountCardPresentation.shared.isPresented = false
        #endif
        openMain()
    }

    /// 跳转到指定 UP 主主页。
    public func openUp(_ mid: Int) {
        guard mid > 0 else { return }
        let route = AppRoute(up: mid)
        if path.last != route {
            path.append(route)
        }
        #if os(iOS)
        AccountCardPresentation.shared.isPresented = false
        #endif
        openMain()
    }

    /// 跳转到指定直播间。
    public func openLive(_ roomId: Int) {
        guard roomId > 0 else { return }
        let route = AppRoute(live: roomId)
        if path.last != route {
            path.append(route)
        }
        #if os(iOS)
        AccountCardPresentation.shared.isPresented = false
        #endif
        openMain()
    }

    /// 解析外部传入的 B 站链接与自定义协议（`blume://`、`bilibiliclient://`、`bilibili://`、
    /// `https://www.bilibili.com/video/BV...`、`https://live.bilibili.com/<roomId>`、`https://space.bilibili.com/<mid>`）。
    @discardableResult
    public func handleIncomingURL(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        let host = url.host?.lowercased() ?? ""
        let comps = url.pathComponents.filter { $0 != "/" }
        let isCustomScheme = scheme == "blume" || scheme == "bilibiliclient" || scheme == "bilibili"
        let isWebBili = (scheme == "https" || scheme == "http") && (host == "bilibili.com" || host.hasSuffix(".bilibili.com"))

        guard isCustomScheme || isWebBili else { return false }

        // 1. 路径段中的 BV 号或 av 号
        if isCustomScheme, host == "video", let first = comps.first {
            if first.range(of: #"^BV[0-9A-Za-z]{10}$"#, options: .regularExpression) != nil {
                openVideo(first)
                return true
            }
            if first.lowercased().hasPrefix("av"),
               let aid = Int(first.dropFirst(2)),
               let bvid = BVid.from(aid: aid) {
                openVideo(bvid)
                return true
            }
            if let aid = Int(first), let bvid = BVid.from(aid: aid) {
                openVideo(bvid)
                return true
            }
        }

        if isWebBili,
           comps.count >= 2,
           comps[0].lowercased() == "video" {
            let segment = comps[1]
            if segment.range(of: #"^BV[0-9A-Za-z]{10}$"#, options: .regularExpression) != nil {
                openVideo(segment)
                return true
            }
            if segment.lowercased().hasPrefix("av"),
               let aid = Int(segment.dropFirst(2)),
               let bvid = BVid.from(aid: aid) {
                openVideo(bvid)
                return true
            }
        }

        // 2. 直播间 live.bilibili.com/<roomId> 或 <customScheme>://live/<roomId>
        if (isWebBili && host == "live.bilibili.com") || (isCustomScheme && host == "live") {
            if let first = comps.first, let roomId = Int(first), roomId > 0 {
                openLive(roomId)
                return true
            }
        }

        // 3. UP 主主页 space.bilibili.com/<mid> 或 <customScheme>://space/<mid>
        if (isWebBili && host == "space.bilibili.com") || (isCustomScheme && host == "space") {
            if let first = comps.first, let mid = Int(first), mid > 0 {
                openUp(mid)
                return true
            }
        }
        return false
    }

    /// 处理 Apple Handoff 续接活动。
    public func handleUserActivity(_ activity: NSUserActivity) {
        if let bvid = activity.userInfo?["bvid"] as? String, !bvid.isEmpty {
            openVideo(bvid)
        } else if let url = activity.webpageURL {
            _ = handleIncomingURL(url)
        }
    }

    /// 回到主界面：激活并前置主窗口。
    public func openMain() {
        // 始终唤回同一个主窗口（排除菜单栏 popover 面板）
        #if os(macOS)
        AppDelegate.shared?.showDockIcon()
        AppDelegate.mainWindow()?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        #endif
    }
}
