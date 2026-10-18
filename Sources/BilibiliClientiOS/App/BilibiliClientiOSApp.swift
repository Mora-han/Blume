import SwiftUI
import BilibiliClientCore
#if canImport(UIKit)
import UIKit
#endif

/// iOS（iPhone / iPad）App 入口。
///
/// 与 macOS 入口（`Sources/BilibiliClient/App/BilibiliClientApp.swift`）的区别都是
/// 平台能力差异，不是功能取舍：
/// - 没有 `Window` / `MenuBarExtra` / `Commands`，改用 `WindowGroup`
/// - 没有 Sparkle：iOS 不做应用内自动更新入口
/// - 没有「关闭窗口行为」（菜单栏常驻 / 询问）：iOS 无菜单栏
/// 其余业务全部走共享层 `BilibiliClientCore`。
@main
struct BilibiliClientiOSApp: App {
    @StateObject private var session = SessionStore.shared
    @StateObject private var router = AppRouter.shared
    /// 场景阶段监听：回到前台时补一次登录态恢复。
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // 日志后端必须在任何 AppLog 调用之前装好
        AppLog.bootstrap()
        AppLog.app.info("启动 iOS", metadata: ["version": "\(BuildInfo.version)", "build": "\(BuildInfo.build)"])
        URLCache.shared = URLCache(memoryCapacity: 8 * 1024 * 1024,
                                   diskCapacity: 128 * 1024 * 1024)
        BiliImages.install()
        // 系统「正在播放」与耳机/控制中心媒体键
        SystemMediaCenter.shared.install()
        if LaunchArgs.actionProbe {
            Task { await UserActionProbe.run(bvid: LaunchArgs.actionProbeBvid) }
        }
        // `-setIcon light|primary`：验证用，换图标走与设置页相同的生产代码路径。
        Task { await AppIconStore.shared.runLaunchProbeIfNeeded() }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(session)
                .environmentObject(router)
                // 冷启动时钥匙串可能还没解锁（或读失败），进前台/首帧各补一次恢复。
                // 这是「清后台再进就完全掉登录」的兜底：读不到不等于登出。
                .onAppear { session.bootstrap() }
                .biliOnChange(of: scenePhase) { _, phase in
                    if phase == .active { session.retryRestoreIfNeeded() }
                }
                // 冷启动开屏遮罩：首屏第一页有结果就淡出（见 LaunchOverlay）。
                // 用 overlay 而不是替换 RootView：首屏在遮罩底下照常发起请求，遮罩只负责
                // 盖住骨架屏那段时间，不参与任何加载编排。
                .overlay { LaunchOverlay() }
        }
    }
}
