import SwiftUI
import BlumeCore

/// iOS / iPadOS App 入口（100% 原生 iOS 26，零第三方依赖，无假开屏遮罩）。
@main
struct BlumeiOSApp: App {
    @StateObject private var session = SessionStore.shared
    @StateObject private var router = AppRouter.shared
    @ObservedObject private var updateChecker = IOSUpdateChecker.shared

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
                .onOpenURL { router.handleIncomingURL($0) }
                .onContinueUserActivity(AppRouter.viewVideoActivityType) { activity in
                    router.handleUserActivity(activity)
                }
                .modifier(ScenePhaseRestoreModifier(session: session))
                .task {
                    await updateChecker.checkOnLaunchIfNeeded()
                }
                .sheet(item: $updateChecker.launchUpdate) { update in
                    IOSUpdateSheet(update: update)
                }
        }
    }
}

/// 将 `scenePhase` 监听下沉到子修饰符，避免每次切前后台都触发 `WindowGroup` 重算。
private struct ScenePhaseRestoreModifier: ViewModifier {
    let session: SessionStore
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .biliOnChange(of: scenePhase) { _, phase in
                if phase == .active { session.retryRestoreIfNeeded() }
            }
    }
}
