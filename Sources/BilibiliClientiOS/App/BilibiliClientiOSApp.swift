import SwiftUI
import BilibiliClientCore
#if canImport(UIKit)
import UIKit
#endif

/// iOS / iPadOS App 入口（100% 原生 iOS 26，零第三方依赖，无假开屏遮罩）。
@main
struct BilibiliClientiOSApp: App {
    @StateObject private var session = SessionStore.shared
    @StateObject private var router = AppRouter.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        AppLog.bootstrap()
        AppLog.app.info("启动 iOS", metadata: ["version": "\(BuildInfo.version)", "build": "\(BuildInfo.build)"])
        BiliImages.install()
        SystemMediaCenter.shared.install()
        SessionStore.shared.bootstrap()
        AppWarmup.start()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(session)
                .environmentObject(router)
                .onAppear { session.bootstrap() }
                .onOpenURL { router.handleIncomingURL($0) }
                .onContinueUserActivity(AppRouter.viewVideoActivityType) { activity in
                    router.handleUserActivity(activity)
                }
                .biliOnChange(of: scenePhase) { _, phase in
                    if phase == .active { session.retryRestoreIfNeeded() }
                }
        }
    }
}
