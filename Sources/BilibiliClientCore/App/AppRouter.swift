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

    /// 跳转到指定视频详情：激活主窗口（若被隐藏则一并唤回）并推入对应页面。
    public func openVideo(_ bvid: String) {
        path.append(AppRoute(video: bvid))
        openMain()
    }

    /// 跳转到指定 UP 主主页。
    public func openUp(_ mid: Int) {
        path.append(AppRoute(up: mid))
        openMain()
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
