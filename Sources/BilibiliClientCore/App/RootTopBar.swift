import SwiftUI
#if os(iOS)
import UIKit
#endif

/// iOS 根页面的统一顶栏动作：右上角**只有头像**。
///
/// - 点头像弹出**账户卡**（`AccountCardSheet`），设置是这张卡里的二级页：
///   卡内点「设置」push 进设置页，卡片本身不关。形态与 App Store 账户卡一致——
///   账户、设置、关于都在同一张卡里层层深入，而不是各弹一张卡。
/// - 搜索不在这里：它由标签栏里的放大镜标签承担（App Store / Apple Music 同款），
///   点击切到自带输入框的搜索页。刻意不用 `.searchable`：它会给顶栏再挂一颗
///   系统独立放大镜（实测）。
/// - 头像点击弹出账户卡，两档都是**系统原生 sheet**（无自绘）：
///   **iPad** 是居中的 form sheet（从屏幕底端滑上来、自带拖拽关闭与松手回弹），
///   与 App Store 点右上角头像那张卡同一形态；**iPhone** 是从底部滑入的大卡。
///   刻意不用 `.popover` 呈现 iPad 那一档：popover 会锚在头像旁展开、尺寸被箭头位挤小，
///   不是「屏幕中间的卡片」。
///
/// 只挂在导航栈的**根页面**上（见 `TabNavStack`）：推入详情页后顶栏动作自然收起。
/// macOS 走侧边栏搜索框与侧边栏底部账户卡，这里整体为空实现。
struct RootTopBar: ViewModifier {
    @EnvironmentObject private var session: SessionStore
    #if os(iOS)
    /// 呈现状态是全局单例：`RootTopBar` 有 4 个实例（每个标签栈的根页各一份），
    /// 各自持一份状态会同时争抢呈现、叠出两张卡（见 `AccountCardPresentation`）。
    @ObservedObject private var accountCard = AccountCardPresentation.shared
    #endif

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
                    Button { accountCard.isPresented = true } label: {
                        avatar(40)
                            .padding(2)
                            .biliToolbarGlass(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("账户")
                }
            })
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
}

#if os(iOS)
/// 点头像弹出的账户卡，内容是一份 **`Form`**（iOS 上渲染为系统分组列表）。
///
/// 分组、行高、分隔线缩进、圆角、按下高亮、深浅色、动态字体、VoiceOver 全部由系统负责，
/// 观感与系统「设置」里的账号页一致；宽度自适应（`Form` 天然铺满可用宽度）。
///
/// 内容组织成三组：账户 / 关于与设置 / 操作。没有自绘的几何常量，改文案不会破坏排版。
///
/// 「设置」与「关于」是**这张卡里的二级页**：`BiliSheetNavigation` 负责容器，
/// 点进去 push、用导航栏左侧的系统返回键回来；右侧「完成」随时收掉整张卡。
struct AccountCardSheet: View {
    /// 进卡时要不要直接停在某个二级页（`-accountSettings` 截图验证用，正常为 nil）。
    var startRoute: AccountCardRoute?

    @EnvironmentObject private var session: SessionStore
    @Environment(\.dismiss) private var dismiss
    @State private var showLogin = false
    @State private var cacheCleared = false
    /// 栈式导航的路径：点「设置」/「关于」推进来的是**这张卡里的二级页**，
    /// 卡片本身不关（与 App Store 账户卡同一套信息层级）。
    @State private var path: [AccountCardRoute]

    init(startRoute: AccountCardRoute? = nil) {
        self.startRoute = startRoute
        _path = State(initialValue: startRoute.map { [$0] } ?? [])
    }

    var body: some View {
        // iOS 15 没有 NavigationStack：用 NavigationView + 栈式样式，观感一致
        // （都是系统导航栏 + 分组列表）。
        BiliSheetNavigation(path: $path) {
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
            .navigationDestinationCompat(path: $path) { route in
                // 二级页也带「完成」：进了设置也随时能收掉整张卡（App Store 同一做法）。
                // 返回上一级用导航栏左侧的系统返回按钮，二者不冲突。
                route.destination
                    .toolbar {
                        ToolbarItem(placement: .biliTrailing) {
                            Button("完成") { dismiss() }
                        }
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
            AccountCardLink(route: .about) {
                Label("关于", systemImage: "info.circle")
            }
            // 设置是**这张卡里的二级页**：push 进去，卡片本身不关。
            // 形态与「关于」完全一致，也是 App Store 账户卡的惯例——
            // 账户、设置、关于都在同一张卡里层层深入，而不是再弹一张卡。
            AccountCardLink(route: .settings) {
                Label("设置", systemImage: "gearshape")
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
/// 账户卡里的二级页清单（账户 / 关于 / 设置）。
///
/// 用值型路由而不是 `NavigationLink { destination }`：这样二级页在 iOS 16+ 由
/// `navigationDestination` 分发，路径可读写，`-accountSettings` 参数才能直达设置页
/// 做截图验证；iOS 15 上退化成直连链接（见 `AccountCardLink`）。
enum AccountCardRoute: Hashable, Identifiable {
    case about
    case settings

    var id: String {
        switch self {
        case .about: return "about"
        case .settings: return "settings"
        }
    }

    @ViewBuilder
    var destination: some View {
        switch self {
        case .about:
            AboutDetailView()
        case .settings:
            IOSSettingsView()
                .navigationTitle("设置")
                .navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// 账户卡里的一行二级入口：iOS 16+ 走值型 `NavigationLink`，iOS 15 直连目的地。
private struct AccountCardLink<Label: View>: View {
    let route: AccountCardRoute
    @ViewBuilder var label: Label

    var body: some View {
        if #available(iOS 16.0, *) {
            NavigationLink(value: route) { label }
        } else {
            NavigationLink { route.destination } label: { label }
        }
    }
}

extension View {
    /// 账户卡的二级页分发：iOS 16+ 用 `navigationDestination`，iOS 15 由
    /// `AccountCardLink` 直连（这里不挂）。
    @ViewBuilder
    func navigationDestinationCompat(path: Binding<[AccountCardRoute]>,
                                     @ViewBuilder destination: @escaping (AccountCardRoute) -> some View) -> some View {
        if #available(iOS 16.0, *) {
            navigationDestination(for: AccountCardRoute.self, destination: destination)
        } else {
            self
        }
    }
}

/// 账户卡与设置页共用的导航容器：新系统 `NavigationStack`，iOS 15 用 `NavigationView`。
struct BiliSheetNavigation<Content: View>: View {
    @Binding var path: [AccountCardRoute]
    @ViewBuilder var content: Content

    var body: some View {
        if #available(iOS 16.0, *) {
            NavigationStack(path: $path) { content }
        } else {
            // iOS 15：`NavigationView` 没有路径绑定，二级页由 `NavigationLink` 直连，
            // 这里只负责栈式外观。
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
