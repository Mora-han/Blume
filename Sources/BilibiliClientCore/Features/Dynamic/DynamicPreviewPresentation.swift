import SwiftUI

/// 动态卡片 → 详情页的「App Store 式」展开呈现。
///
/// **为什么不用 `navigationTransition(.zoom)`**：那是 iOS 18 才有的 API，iOS 15~17 直接
/// 退化成横向 push。App Store 自己的 Today 卡片转场是 UIKit 的自定义转场
/// （`UIViewControllerAnimatedTransitioning` 意义上的「卡片原地放大 + 交互式返回」），
/// 不是 SwiftUI 的导航转场。SwiftUI 里能在 **iOS 15** 上复现同一观感的公开 API 是
/// `matchedGeometryEffect`（iOS 14+）：把同一个几何 id 挂在卡片和整屏容器上，
/// 容器出现时从卡片的 frame 连续插值到整屏，退出时反向插值回卡片。
///
/// 所以这里不是 push，而是一个**盖在 TabView 之上**的整屏呈现层（与 App Store 一致：
/// 详情页盖住标签栏、左上角关闭回列表）。图层挂在 `RootView` 的 iOS 分支末尾，
/// 卡片通过 `DynamicPreviewStore` 发起展开（见 `DynamicCardView`）。
///
/// 只服务纯图文动态：视频投稿动态点卡片是直接起播，不走这里。
@MainActor
final class DynamicPreviewStore: ObservableObject {
    /// 当前展开的动态 id；nil 表示呈现层收起。
    @Published private(set) var openID: String?

    /// 展开时的曲线：略带回弹，接近 App Store 卡片放大的手感。
    private let openAnimation = Animation.spring(response: 0.46, dampingFraction: 0.86)
    private let closeAnimation = Animation.spring(response: 0.36, dampingFraction: 0.92)

    func open(_ id: String) {
        guard !id.isEmpty, openID == nil else { return }
        withAnimation(openAnimation) { openID = id }
    }

    func close() {
        guard openID != nil else { return }
        withAnimation(closeAnimation) { openID = nil }
    }
}

/// 几何配对的 id：区分「哪一条动态」，避免同一命名空间里不同卡片互相认领。
struct DynamicPreviewID: Hashable {
    let dynamicID: String
}

private struct DynamicPreviewNSKey: EnvironmentKey {
    static let defaultValue: Namespace.ID? = nil
}

/// 发起端要用的存储。用普通环境值（而不是 `@EnvironmentObject`）：
/// 卡片只负责「叫一声展开」，不需要订阅它的状态；拿不到时静默不展开，
/// 比 EnvironmentObject 缺失直接崩掉安全得多（见 `DynamicCardView`）。
private struct DynamicPreviewStoreKey: EnvironmentKey {
    static let defaultValue: DynamicPreviewStore? = nil
}

extension EnvironmentValues {
    /// 呈现层与卡片共用的几何命名空间；由 `RootView` 注入（一份就够，全局唯一呈现层）。
    var dynamicPreviewNS: Namespace.ID? {
        get { self[DynamicPreviewNSKey.self] }
        set { self[DynamicPreviewNSKey.self] = newValue }
    }

    /// 动态卡片展开的发起端；由 `RootView` 注入。
    var dynamicPreviewStore: DynamicPreviewStore? {
        get { self[DynamicPreviewStoreKey.self] }
        set { self[DynamicPreviewStoreKey.self] = newValue }
    }
}

extension View {
    /// 源端：挂在动态卡片上，声明「放大从这张卡片出发」。
    ///
    /// 空 id / 没有命名空间（理论不会发生）时原样返回，绝不影响卡片本身的可点性。
    func dynamicPreviewSource(_ id: String) -> some View {
        modifier(DynamicPreviewSource(id: id))
    }
}

private struct DynamicPreviewSource: ViewModifier {
    let id: String
    @Environment(\.dynamicPreviewNS) private var ns

    @ViewBuilder
    func body(content: Content) -> some View {
        if let ns, !id.isEmpty {
            content.matchedGeometryEffect(id: DynamicPreviewID(dynamicID: id), in: ns)
        } else {
            content
        }
    }
}

#if os(iOS)
/// 整屏呈现层：盖在 TabView 之上，内容是一套**独立导航栈**，
/// 这样详情页里的「查看原动态」、作者主页等 push 仍然在层内完成，不会串到标签栈里。
///
/// `store` / `namespace` 用**显式参数**而不是环境注入：`.overlay` 里的内容在
/// 某些层级下拿不到外层刚注入的 `EnvironmentObject`（实测启动即崩：
/// "No ObservableObject of type DynamicPreviewStore found"），显式传值最稳。
struct DynamicPreviewHost: View {
    @ObservedObject var store: DynamicPreviewStore
    let namespace: Namespace.ID

    var body: some View {
        ZStack {
            if let id = store.openID {
                // 底色与页面分开：底色整屏淡入，页面本身做几何放大，
                // 避免「整屏白闪一下再把卡片放大」的割裂感。
                Color(.systemBackground)
                    .ignoresSafeArea()
                    .transition(.opacity)
                DynamicPreviewPage(id: id, onClose: store.close)
                    .matchedGeometryEffect(id: DynamicPreviewID(dynamicID: id),
                                           in: namespace,
                                           isSource: false)
                    .zIndex(1)
            }
        }
        // 打开时吃掉所有点击，不穿透到下面的信息流
        .zIndex(1000)
    }
}

/// 呈现层里的详情页：独立导航栈 + 左上角关闭。
private struct DynamicPreviewPage: View {
    let id: String
    let onClose: () -> Void

    @State private var path: [AppRoute] = []
    @State private var programmatic: AppRoute?
    @StateObject private var visibility = TabVisibility()
    @Namespace private var navHeroNS
    /// 卡片是圆角矩形，放大到整屏时圆角要收成 0，不然整页会像一张浮窗。
    @State private var cornerRadius: CGFloat = 20

    var body: some View {
        BiliNavigationStack(path: $path,
                            programmatic: $programmatic,
                            vis: visibility,
                            heroNS: navHeroNS) {
            DynamicDetailView(id: id)
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button(action: onClose) {
                            Image(systemName: "xmark")
                        }
                        .accessibilityLabel("关闭")
                    }
                }
        }
        .environmentObject(visibility)
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .onAppear {
            withAnimation(.easeOut(duration: 0.26)) { cornerRadius = 0 }
        }
        .onDisappear { cornerRadius = 20 }
        .accessibilityAddTraits(.isModal)
    }
}
#endif
