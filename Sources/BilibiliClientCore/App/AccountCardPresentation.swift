import SwiftUI

#if os(iOS)
/// 账户卡的呈现开关（iOS）。
///
/// 为什么必须是全局单例、而不是 `RootTopBar` 里的 `@State`：
/// `biliRootTopBar()` 挂在**每个标签栈的根页**上（4 个标签常驻 keep-alive，见
/// `RootView.detailStack` 的同一策略），于是 `RootTopBar` 有 4 个实例。若各自
/// 持有一份 `showAccount` + 一套呈现器，点一次头像会让 4 个实例同时争抢呈现，
/// 系统会真的叠出两张卡（实测：一张账户卡 + 一张卡内的设置页同时挂在屏上）。
///
/// 所以状态与呈现器都收在这里，`biliAccountCard()` 只在 `RootView` 挂一份。
@MainActor
final class AccountCardPresentation: ObservableObject {
    static let shared = AccountCardPresentation()

    @Published var isPresented = false {
        didSet {
            // 每次从「关」到「开」都换一个世代号：`AccountCardSheet` 用它做 `.id`，
            // 于是重新打开时卡片回到账户首页、不会停在上次看的设置页。
            if isPresented, !oldValue { generation &+= 1 }
        }
    }

    /// 卡的世代号（见 `isPresented` 的 didSet）。
    @Published private(set) var generation = 0

    /// 卡内二级页的初始路径（`-accountSettings` 截图验证用）。
    ///
    /// **只在第一次弹卡时生效**：世代号 > 1 说明这是「关掉又打开」，
    /// 按产品要求必须回到账户首页，而不是还停在上次看的设置页。
    var initialRoute: AccountCardRoute? {
        guard generation <= 1, LaunchArgs.accountSettingsPreview else { return nil }
        return .settings
    }
}

extension View {
    /// 挂载账户卡（全局唯一一份，挂在 `RootView` 的 TabView 上）。
    ///
    /// 两档形态，与各自的平台惯例一致：
    /// - **iPad**：`formSheet` —— 屏幕正中一张卡，可上下拖、松手回弹，
    ///   与 App Store 点右上角头像那张卡同一种呈现；
    /// - **iPhone**：系统上滑 sheet（可下拉拖走）。
    ///
    /// 卡内的「设置」「关于」都是**这张卡里的二级页**（push），卡片本身不关。
    func biliAccountCard() -> some View {
        modifier(AccountCardHost())
    }
}

private struct AccountCardHost: ViewModifier {
    @ObservedObject private var presentation = AccountCardPresentation.shared
    @EnvironmentObject private var session: SessionStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    func body(content: Content) -> some View {
        content
            // iOS 26 原生 sheet：iPad 宽屏自动居中 formSheet，iPhone / Slide Over 自动底部大卡
            .sheet(isPresented: $presentation.isPresented) {
                Group {
                    if horizontalSizeClass == .regular {
                        cardContent.presentationSizing(.form)
                    } else {
                        cardContent.presentationSizing(.fitted)
                    }
                }
                .presentationCornerRadius(30)
                .presentationBackground(Color(uiColor: .systemGroupedBackground))
            }
            .task {
                guard LaunchArgs.accountPreview, !presentation.isPresented else { return }
                try? await Task.sleep(for: .milliseconds(600))
                presentation.isPresented = true
                await runReopenProbeIfNeeded()
            }
    }

    @MainActor
    private func runReopenProbeIfNeeded() async {
        #if DEBUG
        guard ProcessInfo.processInfo.arguments.contains("-accountReopen") else { return }
        try? await Task.sleep(for: .milliseconds(2500))
        presentation.isPresented = false
        try? await Task.sleep(for: .milliseconds(1200))
        presentation.isPresented = true
        #endif
    }

    /// 卡片内容：按世代号重建，保证「关掉再打开」总是回到账户首页。
    private var cardContent: some View {
        AccountCardSheet(startRoute: presentation.initialRoute)
            .id(presentation.generation)
            .environmentObject(session)
    }
}
#endif
