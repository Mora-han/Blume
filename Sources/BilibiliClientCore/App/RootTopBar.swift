import SwiftUI
#if os(iOS)
import UIKit
#endif

/// iOS 根页面的统一顶栏动作：**右上角只有头像**。
///
/// - 搜索不在这里：它由标签栏里的放大镜标签承担（App Store / Apple Music 同款），
///   点击切到自带输入框的搜索页。刻意不用 `.searchable`：它会给顶栏再挂一颗
///   系统独立放大镜（实测）。
/// - 头像点击弹出账户卡，两端都用原生控件：
///   **iPhone** 是内容定尺的 `.sheet`（`presentationSizing(.fitted)`，从底部滑入、
///   可下拉拖走）；**iPad** 是锚在头像上的 `.popover`（尺寸 = 内容尺寸）。
///   不用「iPad 也 sheet」：`presentationSizing` 在 iPadOS 27 的这套层级里会被
///   系统忽略，卡片不是缩成极小一块、就是铺满整屏（实测）；popover 的尺寸由内容
///   决定，稳定且是 iPad 上的标准形态。
///
/// 只挂在导航栈的**根页面**上（见 `TabNavStack`）：推入详情页后顶栏动作自然收起。
/// macOS 走侧边栏搜索框与侧边栏底部账户卡，这里整体为空实现。
struct RootTopBar: ViewModifier {
    @EnvironmentObject private var session: SessionStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var showAccount = false

    /// iPad：账户卡用 popover 呈现（尺寸=内容尺寸）；iPhone：用内容定尺的 sheet。
    private var accountUsesPopover: Bool { horizontalSizeClass == .regular }

    private var accountSheetBinding: Binding<Bool> {
        Binding(get: { showAccount && !accountUsesPopover },
                set: { if !$0 { showAccount = false } })
    }

    private var accountPopoverBinding: Binding<Bool> {
        Binding(get: { showAccount && accountUsesPopover },
                set: { if !$0 { showAccount = false } })
    }

    func body(content: Content) -> some View {
        #if os(iOS)
        content
            .modifier(BiliTopBarContent {
                ToolbarItem(placement: .biliTrailing) {
                    // 顶栏条目默认自带一层**共享玻璃**：那层玻璃按顶栏槽位（实测 71×71pt）算，
                    // 跟内容大小无关——34pt 头像裹在 71pt 玻璃里，头像只占 48%，
                    // 这就是「头像偏小、没占满玻璃、跟 App Store 不一样」的根因。
                    //
                    // 两步修掉（都用 iOS 26 原生 API）：
                    // 1. `sharedBackgroundVisibility(.hidden)`：关掉系统那层共享玻璃。
                    //    实测：20pt 探针关掉后，无论多松的阈值都量不到任何玻璃——
                    //    说明这层确实被摘干净了（没关时是一颗 71pt 的圆）。
                    // 2. 玻璃自己画：`glassEffect(.regular.interactive(), in: .circle)`。
                    //    **必须挂在 Button 的 label 上**：挂 Button 上会按顶栏槽位定形，
                    //    又变回 67pt 的大玻璃。`.interactive()` 给系统原生的按下弹性反馈。
                    //
                    // 实测（3x 像素）：40pt 头像 + 2pt 内边距 → 玻璃 44pt，
                    // 头像占约 90%；旧版 34pt 头像裹 71pt 玻璃，只占 48%。
                    Button { showAccount = true } label: {
                        avatar(40)
                            .padding(2)
                            .biliToolbarGlass(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("账户")
                    // iPad（规则宽度）用**原生 popover** 呈现账户卡：
                    // sheet 的 presentationSizing 在这套层级里会被系统忽略，
                    // 卡片不是缩成极小一块就是铺满整屏（iOS 27 实测）。
                    // popover 的尺寸就是内容尺寸，稳定、且是 iPad 上的标准形态。
                    .popover(isPresented: accountPopoverBinding, arrowEdge: .top) {
                        AccountCardSheet()
                            .frame(width: 420, height: 620)
                            .environmentObject(session)
                    }
                }
            })
            .task {
                // `-account`：等首帧布局完成再弹卡。真实点按发生在布局之后，
                // 而首帧就置位时 popover 会错过呈现时机（实测弹不出来）。
                guard LaunchArgs.accountPreview, !showAccount else { return }
                try? await Task.sleep(nanoseconds: 600_000_000)
                showAccount = true
            }
            .sheet(isPresented: accountSheetBinding) {
                AccountCardSheet()
                    // iPhone（紧凑宽度）：内容定尺的小卡。
                    .biliPresentationSizingFitted()
                    .biliPresentationCorner(30)
                    .biliPresentationBackground(Color(uiColor: .systemGroupedBackground))
                    .environmentObject(session)
            }
        #else
        content
        #endif
    }

    #if os(iOS)
    /// 头像本体（`diameter` = 内容框边长，玻璃按这个框画）。
    ///
    /// 头像**铺满整个内容框**（不再留 2pt 内缩）：玻璃只比内容大一点点，
    /// 头像/玻璃 ≈ 0.9，与 App Store 右上角那颗一致——之前 34pt 内容裹 71pt 玻璃，
    /// 头像只占 48%，看着就是「小小一颗缩在大玻璃里」。
    private func avatar(_ diameter: CGFloat) -> some View {
        Group {
            if session.loggedIn, let user = session.user {
                RemoteImage(url: Formatters.https(user.face), variant: .avatar)
                    .frame(width: diameter, height: diameter)
                    .clipShape(Circle())
            } else {
                Image(systemName: "person.crop.circle")
                    .font(.system(size: diameter - 6))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: diameter, height: diameter)
        .clipShape(Circle())
        .contentShape(Circle())
    }
    #endif
}

extension View {
    /// 挂载根页顶栏动作（macOS 空实现）。
    func biliRootTopBar() -> some View {
        modifier(RootTopBar())
    }

    #if os(iOS)
    /// iOS 27：把 sheet 变成**居中浮动的卡片**（`preferredPlacement = .center`）——
    /// App Store 账户卡、Apple Music 的一些卡都是这个形态：居中出现、上下拖拽带
    /// 系统弹性反馈。iOS 26 上没有这个 API，原样返回（走系统默认的居中 form sheet）。
    @ViewBuilder
    func biliPresentationCenteredIfAvailable() -> some View {
        if #available(iOS 27.0, *) {
            presentationPlacement(.center)
        } else {
            self
        }
    }
    #endif
}

#if os(iOS)
/// 点头像弹出的账户卡（**完全由系统控件呈现**）。
///
/// ## 为什么重写
///
/// 之前是自绘：固定 498pt 宽、手写行高/间距/分隔线缩进、`RoundedRectangle` 自己画
/// 行卡底。问题一串——iPhone 上 498pt 超出屏宽被裁、旧系统 sheet 撑满整屏、
/// 圆角与分组灰和系统不一致。
///
/// 现在整张卡就是一份 **`Form`**（iOS 上渲染为系统分组列表）：
///
/// - 分组、行高、分隔线缩进、圆角、按下高亮、深浅色、动态字体、VoiceOver——
///   全部由系统负责，观感与「设置」里的账号页一致；
/// - 宽度自适应：`Form` 天然铺满可用宽度，不再有固定宽度被裁的问题；
/// - sheet 的高度由系统按内容给（`presentationDetents` 在旧系统的兜底见
///   `CompactSheetHeight`）。
///
/// 内容组织成三组：账户 / 关于 / 操作。没有自绘的几何常量，改文案不会破坏排版。
struct AccountCardSheet: View {
    @EnvironmentObject private var session: SessionStore
    @Environment(\.dismiss) private var dismiss
    @State private var showLogin = false
    @State private var cacheCleared = false

    var body: some View {
        // iOS 15 没有 NavigationStack：用 NavigationView + 栈式样式，观感一致
        // （都是系统导航栏 + 分组列表）。
        AccountCardNavigation {
            Form {
                accountSection
                aboutSection
                actionSection
            }
            .navigationTitle("账户")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .biliTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    // MARK: - 账户

    @ViewBuilder
    private var accountSection: some View {
        Section {
            if session.loggedIn, let user = session.user {
                HStack(spacing: 14) {
                    RemoteImage(url: Formatters.https(user.face), variant: .avatar)
                        .frame(width: 44, height: 44)
                        .clipShape(Circle())
                    VStack(alignment: .leading, spacing: 3) {
                        Text(user.name)
                            .font(.body.weight(.semibold))
                            .lineLimit(1)
                        Text("Lv.\(user.level) · 关注 \(Formatters.count(user.following)) · 粉丝 \(Formatters.count(user.follower))")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(.vertical, 4)
            } else {
                Button {
                    showLogin = true
                } label: {
                    Label("扫码登录", systemImage: "qrcode")
                }
            }
        }
        .sheet(isPresented: $showLogin) {
            LoginView().environmentObject(session)
        }
    }

    // MARK: - 关于

    private var aboutSection: some View {
        Section {
            NavigationLink {
                AboutDetailView()
            } label: {
                Label("关于", systemImage: "info.circle")
            }
            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            } label: {
                Label("软件设置", systemImage: "gearshape")
            }
        }
    }

    // MARK: - 操作

    @ViewBuilder
    private var actionSection: some View {
        Section {
            Button {
                URLCache.shared.removeAllCachedResponses()
                BiliImages.clearCaches()
                cacheCleared = true
                Task {
                    await Task.biliSleep(seconds: 1.4)
                    cacheCleared = false
                }
            } label: {
                HStack {
                    Label("清除图片缓存", systemImage: "trash")
                    Spacer()
                    if cacheCleared {
                        Text("已清除").foregroundStyle(.secondary)
                    }
                }
            }

            if session.loggedIn {
                Button(role: .destructive) {
                    session.logout()
                    dismiss()
                } label: {
                    Label("退出登录", systemImage: "rectangle.portrait.and.arrow.right")
                }
            }
        } footer: {
            Text("版本 \(BuildInfo.version)（\(BuildInfo.build)）")
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.top, 8)
        }
    }
}
#endif

#if os(iOS)
/// 账户卡用的导航容器：新系统 `NavigationStack`，iOS 15 用 `NavigationView`。
private struct AccountCardNavigation<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        if #available(iOS 16.0, *) {
            NavigationStack { content }
        } else {
            NavigationView { content }
                .navigationViewStyle(.stack)
        }
    }
}
#endif

/// 「关于」详情页（账户卡里的二级页，系统导航栏负责返回）。
private struct AboutDetailView: View {
    var body: some View {
        Form {
            Section {
                // `LabeledContent` 从 iOS 16 才有；用 HStack 写同样的「标签左、值右」
                HStack {
                    Text("版本")
                    Spacer()
                    Text("\(BuildInfo.version)（\(BuildInfo.build)）")
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Text("接口")
                    Spacer()
                    Text("bilibili-API-collect")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("本 App")
            }

            Section {
                Button {
                    if let url = URL(string: "https://github.com/Mora-han/BilibiliClient") {
                        AppPlatform.openExternally(url)
                    }
                } label: {
                    HStack {
                        Label("GitHub 项目主页", systemImage: "link")
                        Spacer()
                        Image(systemName: "arrow.up.right")
                            .foregroundStyle(.tertiary)
                    }
                }
            } header: {
                Text("链接")
            }

            Section {
                Text("原生 SwiftUI 客户端，数据接口来自社区整理的 bilibili-API-collect，仅用于个人学习研究。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("关于")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}
