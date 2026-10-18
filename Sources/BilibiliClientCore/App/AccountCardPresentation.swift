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
    private var usesFormSheet: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    func body(content: Content) -> some View {
        content
            // iPad：系统**原生 formSheet**（居中、从屏幕底端滑上来、自带拖拽关闭与回弹）。
            // 尺寸由 preferredContentSize 给；转场与手势全部由系统提供，无自绘。
            .biliNativeSheet(isPresented: formSheetBinding,
                             preferredSize: CGSize(width: 560, height: 760),
                             card: { cardContent })
            // iPhone：也是系统原生 sheet（紧凑宽度下呈现为从底部滑入的大卡）。
            .sheet(isPresented: phoneBinding) {
                cardContent
                    .biliPresentationSizingFitted()
                    .biliPresentationCorner(30)
                    .biliPresentationBackground(Color(uiColor: .systemGroupedBackground))
            }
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

    /// iPad（formSheet 分支）的开关。
    private var formSheetBinding: Binding<Bool> {
        Binding(get: { presentation.isPresented && usesFormSheet },
                set: { if !$0 { presentation.isPresented = false } })
    }

    /// iPhone（紧凑宽度 sheet 分支）的开关。
    private var phoneBinding: Binding<Bool> {
        Binding(get: { presentation.isPresented && !usesFormSheet },
                set: { if !$0 { presentation.isPresented = false } })
    }
}
#endif
