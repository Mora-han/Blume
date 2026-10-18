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

    /// 用设备类型而不是 `horizontalSizeClass`：后者在首次布局前会短暂给出 `.compact`，
    /// 两档若各自据此判断，切换瞬间可能同时认为自己是当前形态。
    /// 设备类型在 App 生命周期内不变，是这里唯一稳定的判据。
    private var usesCard: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    func body(content: Content) -> some View {
        content
            // iPad：居中的可拖动卡片（跟手位移、松手弹簧回位，见 `biliCard`）。
            // 高度取 760pt：能放下设置页的大部分设置项，不必一进来就滚动；
            // 再高就会在 11 吋 iPad 竖屏上顶到状态栏，失去「一张卡」的比例。
            .biliCard(isPresented: cardBinding,
                      preferredSize: CGSize(width: 560, height: 760),
                      card: { cardContent })
            // iPhone：系统上滑 sheet。
            .sheet(isPresented: phoneBinding) { cardContent }
            .task {
                // `-account` / `-accountSettings`：等首帧布局完成再弹卡。
                // 真实点按发生在布局之后，而首帧就置位时呈现会错过时机（实测弹不出来）。
                guard LaunchArgs.accountPreview, !presentation.isPresented else { return }
                try? await Task.sleep(nanoseconds: 600_000_000)
                presentation.isPresented = true
                await runReopenProbeIfNeeded()
            }
    }

    /// `-accountReopen`：弹卡 → 收卡 → 再弹，验证「关掉再打开回到账户首页」。
    ///
    /// 模拟器无法注入触摸，所以用真实状态机把这两个来回跑一遍；`-accountSettings`
    /// 配合使用：第一次停在设置页，第二次必须回到账户首页（而不是还停在设置页）。
    @MainActor
    private func runReopenProbeIfNeeded() async {
        guard ProcessInfo.processInfo.arguments.contains("-accountReopen") else { return }
        try? await Task.sleep(nanoseconds: 2_500_000_000)
        presentation.isPresented = false
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        presentation.isPresented = true
    }

    /// 卡片内容：按世代号重建，保证「关掉再打开」总是回到账户首页。
    private var cardContent: some View {
        AccountCardSheet(startRoute: presentation.initialRoute)
            .id(presentation.generation)
            .environmentObject(session)
    }

    /// iPad 分支的开关。
    private var cardBinding: Binding<Bool> {
        Binding(get: { presentation.isPresented && usesCard },
                set: { if !$0 { presentation.isPresented = false } })
    }

    /// iPhone 分支的开关。
    private var phoneBinding: Binding<Bool> {
        Binding(get: { presentation.isPresented && !usesCard },
                set: { if !$0 { presentation.isPresented = false } })
    }
}
#endif
