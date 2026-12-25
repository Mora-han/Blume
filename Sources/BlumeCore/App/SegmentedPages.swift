#if os(iOS)
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// 分段页面容器：顶栏左上角的分段切换 + 板块内容。
///
/// **懒加载 + keep-alive**：选中的板块首次才实例化（不一上来三个信息流全打请求），
/// 之后切走只藏不删（opacity），滚动位置与已加载内容都保留——与 macOS 侧边栏
/// 「访问过就常驻」同一策略。
///
/// 左上角不再放页面标题（产品要求：去掉「推荐 / 热门 / 直播」这类页面名，
/// 内容直接呈现），那一格改放分段切换控件（`TopSegmentBar`）。
/// 首页与「我的」共用这一套，于是两页的形态完全一致。
struct SegmentedPages: View {
    let titles: [String]
    @Binding var selection: Int
    /// 各板块页面（用 AnyView 擦除类型：三个子页是不同类型，数组要一个统一元素类型）
    let pages: [AnyView]
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    /// 已访问过的板块（keep-alive 名单）。初始值必须包含 `selection`：
    /// 启动参数可能直接指定某个板块，而 `onChange` 不会为初始值触发，
    /// 只写 `[0]` 会让初始板块根本没有实例（内容全空）。
    @State private var visited: Set<Int>

    init(titles: [String], selection: Binding<Int>, pages: [AnyView]) {
        self.titles = titles
        self._selection = selection
        self.pages = pages
        let clamped = pages.isEmpty ? 0 : min(max(selection.wrappedValue, 0), pages.count - 1)
        _visited = State(initialValue: pages.isEmpty ? [] : [clamped])
    }

    var body: some View {
        ZStack {
            ForEach(visited.sorted(), id: \.self) { index in
                if pages.indices.contains(index) {
                    pages[index]
                        .opacity(selection == index ? 1 : 0)
                        .allowsHitTesting(selection == index)
                        .accessibilityHidden(selection != index)
                        .zIndex(selection == index ? 1 : 0)
                }
            }
        }
        .animation(.easeOut(duration: 0.16), value: selection)
        .sensoryFeedback(.selection, trigger: selection)
        .biliOnChange(of: selection) { _, newValue in
            guard pages.indices.contains(newValue) else { return }
            visited.insert(newValue)
        }
        .toolbar {
            // iPad（regular 宽度）：顶栏正中央是系统悬浮 Tab Bar，将二级分段放在左上角
            // `.topBarLeading`，与顶部 Tab Bar 和右上角头像处于同一水平高度，最大化垂直屏幕利用率；
            // iPhone（compact 宽度）：Tab Bar 在底部，二级分段保持 `.principal` 居中。
            // `.sharedBackgroundVisibility(.hidden)` 关闭 iOS 26 ToolbarItem 默认外包的那层
            // 共享玻璃底板，避免与 `Picker(.segmented)` 自带胶囊背景叠加产生重影。
            ToolbarItem(placement: horizontalSizeClass == .regular ? .topBarLeading : .principal) {
                TopSegmentBar(titles: titles, selection: $selection)
            }
            .sharedBackgroundVisibility(.hidden)
        }
    }
}

/// 顶栏左上角的分段切换（首页 推荐/热门/直播、「我的」收藏/历史/稍后再看）。
///
/// **改用系统原生分段控件**（`UISegmentedControl`，见 `NativeSegmentedControl`）：
/// 原先这里是一条自绘胶囊 + `matchedGeometryEffect` 滑块 + 手写拖拽吸附与触感反馈，
/// 颜色/内边距/按下态全靠手调，跟系统其它控件总差一点。换成原生控件后：
///
/// - 手感、按下态、动态字体、VoiceOver 全部由 UIKit 负责；
/// - iOS 15 上是经典灰底胶囊，iOS 26 上系统自己按新设计语言（液态玻璃）重绘——
///   同一个控件两套外观，不需要我们分档；
/// - 不再有「量宽 → 写 state → 重新布局」的循环，也不会在顶栏槽位里被横向撑变形。
struct TopSegmentBar: View {
    let titles: [String]
    @Binding var selection: Int

    var body: some View {
        Picker("", selection: $selection) {
            ForEach(Array(titles.enumerated()), id: \.offset) { index, title in
                Text(title).tag(index)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
    }
}

/// 「首页」：顶栏左上角分段切 推荐 / 热门 / 直播。
struct HomeView: View {
    @State private var selection = LaunchArgs.initialSegment() ?? BrowseStateStore.lastHomeSegment()

    private static let segmentTitles = ["推荐", "热门", "直播"]

    var body: some View {
        SegmentedPages(titles: Self.segmentTitles,
                       selection: $selection,
                       pages: [AnyView(RecommendView()), AnyView(PopularView()), AnyView(LiveFeedView())])
            .navigationBarTitleDisplayMode(.inline)
            .biliOnChange(of: selection) { _, new in
                BrowseStateStore.saveLastHomeSegment(new)
            }
    }
}
#endif
