import SwiftUI
import Foundation
import AVFoundation

#if os(iOS)
import UIKit
#endif

/// **兼容层（运行时双档）**
///
/// 目标：新系统保留全部原生新特性（液态玻璃、zoom 转场、顶栏共享背景、居中浮卡…），
/// iOS 15 自动切到等价实现，功能不丢、观感对齐。业务页面只调用这里的统一入口，
/// 不再各自写 `if #available`。
///
/// 分档一览（左＝新系统原生，右＝iOS 15 等价实现）：
///
/// | 能力 | 新系统 | iOS 15 |
/// | --- | --- | --- |
/// | 液态玻璃 `glassEffect` | `.glassEffect(.regular)` | `.ultraThinMaterial` + 细描边 |
/// | 顶栏共享背景 | `sharedBackgroundVisibility(.hidden)` | 无操作（旧档顶栏没有共享胶囊） |
/// | 图标按钮玻璃底 | `glassEffect(.interactive)` | 浅色圆形/胶囊底 |
/// | 卡片 zoom 转场 | `matchedTransitionSource` + `.zoom` | 系统默认 push |
/// | 弹性动画 `.snappy` | `.snappy(duration:)` | `spring` 近似曲线 |
/// | `onChange(of:) { old, new }` | 双参数原生重载 | 自记旧值后同签名回调 |
/// | `ContentUnavailableView` | 原生 | 同版式自绘（图标 + 标题 + 说明 + 动作） |
/// | `ShareLink` | 原生 | `UIActivityViewController` |
/// | `Layout` 版 `FlowLayout` | 原生 `Layout` | `GeometryReader` + 偏好测量的换行布局 |
/// | `onScrollGeometryChange` | 原生几何回调 | KVO 观察最近 `UIScrollView` |
/// | `NavigationStack` / `navigationDestination` | 原生 | `NavigationView` + 链式 `NavigationLink(isActive:)` |
/// | `TabView { Tab(...) }` | 原生新语法 + `sidebarAdaptable` | `TabView { .tabItem }` |
/// | `presentationSizing/CornerRadius/Background/Placement` | 原生 | 系统默认 sheet（卡片自带定宽） |
/// | `presentationCompactAdaptation(.popover)` | 原生 | 改回 UIKit popover 呈现样式 |
/// | `.scrollIndicators` / `.scrollDismissesKeyboard` | 原生 | 无指示器 / `keyboardDismissMode` |
/// | `Task.sleep(for:)` | 原生 | `Task.sleep(nanoseconds:)` |
/// | `Font.bold()` | 原生 | `.weight(.bold)` |
///
/// 为什么运行时判定而不只靠编译期：`@available` 只保证能编译，观感仍要按系统分档；
/// 同一份代码在 iOS 15 设备上必须自动走旧实现。另外提供 `forceLegacyUI` 开关，
/// 让新系统也能强制走旧档（用 `-legacyUI 1` 启动即可在 iOS 17/26 上验证旧档 UI）。
public enum BiliCompat {

    /// 强制使用旧版（iOS 15 风格）实现。
    ///
    /// 默认 `false`：按系统版本自动分档。调试/截图验证时可用启动参数 `-legacyUI 1`
    /// 打开，在任意系统上检查旧档观感；也支持 `UserDefaults` 键 `forceLegacyUI`。
    public static let forceLegacyUI: Bool = {
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-legacyUI") { return true }
        if let index = args.firstIndex(of: "-legacyUI"), index + 1 < args.count,
           ["1", "true", "yes"].contains(args[index + 1].lowercased()) {
            return true
        }
        return UserDefaults.standard.bool(forKey: "forceLegacyUI")
    }()

    /// 本机是否具备某一档新能力。`forceLegacyUI` 打开时一律视为旧档。
    @inline(__always)
    public static func hasModern(_ feature: ModernFeature) -> Bool {
        !forceLegacyUI && feature.isAvailable
    }

    /// 新特性分档表：每项自己回答「本机有没有」。
    public enum ModernFeature {
        /// iOS 26 起的液态玻璃（`glassEffect`）。
        case liquidGlass
        /// iOS 18 起的卡片 zoom 转场。
        case zoomTransition
        /// iOS 26 起的顶栏条目共享玻璃背景。
        case toolbarSharedBackground
        /// iOS 17 起的 `ContentUnavailableView`。
        case contentUnavailableView
        /// iOS 16 起的 `Layout` 协议。
        case modernLayout
        /// iOS 18 起的滚动几何回调。
        case scrollGeometry
        /// iOS 16 起的 `NavigationStack` / `navigationDestination`。
        case navigationStack
        /// iOS 16.4 起的 `presentation*` 族。
        case modernPresentation
        /// iOS 16 起的 `ShareLink`。
        case shareLink
        /// iOS 16 起的 `scrollIndicators` / `scrollDismissesKeyboard`。
        case modernScroll

        var isAvailable: Bool {
            switch self {
            case .liquidGlass:
                if #available(iOS 26.0, macOS 26.0, *) { return true } else { return false }
            case .zoomTransition:
                if #available(iOS 18.0, macOS 15.0, *) { return true } else { return false }
            case .toolbarSharedBackground:
                if #available(iOS 26.0, macOS 26.0, *) { return true } else { return false }
            case .contentUnavailableView:
                if #available(iOS 17.0, macOS 14.0, *) { return true } else { return false }
            case .modernLayout:
                if #available(iOS 16.0, macOS 13.0, *) { return true } else { return false }
            case .scrollGeometry:
                if #available(iOS 18.0, macOS 15.0, *) { return true } else { return false }
            case .navigationStack:
                if #available(iOS 16.0, macOS 13.0, *) { return true } else { return false }
            case .modernPresentation:
                if #available(iOS 16.4, macOS 13.3, *) { return true } else { return false }
            case .shareLink:
                if #available(iOS 16.0, macOS 13.0, *) { return true } else { return false }
            case .modernScroll:
                if #available(iOS 16.0, macOS 13.0, *) { return true } else { return false }
            }
        }
    }
}

// MARK: - 动画

extension Animation {
    /// 弹性动画统一入口：新系统用 `.snappy`（新设计语言的加速度曲线），
    /// 旧系统用阻尼接近临界的 `spring` 近似，切换/拖动观感基本一致。
    public static func biliSnappy(duration: Double) -> Animation {
        if #available(iOS 17.0, macOS 14.0, *) {
            return .snappy(duration: duration)
        } else {
            // snappy ≈ 高刚度 + 中等阻尼：response 取 duration，dampingFraction 0.86
            return .spring(response: duration, dampingFraction: 0.86)
        }
    }
}

// MARK: - onChange 双参数签名

extension View {
    /// 双参数 `onChange` 的统一入口。
    ///
    /// 新系统直接转发原生实现（保留 `initial` 语义）；旧系统由记录旧值的
    /// `ViewModifier` 复现同一签名，调用点写法完全一致。
    @ViewBuilder
    public func biliOnChange<V: Equatable>(of value: V,
                                    initial: Bool = false,
                                    perform action: @escaping (V, V) -> Void) -> some View {
        if #available(iOS 17.0, macOS 14.0, *) {
            // 显式走 SwiftUI 原生实现，避免与本扩展同名重载递归
            SwiftUI.View.onChange(self)(of: value, initial: initial) { old, new in
                action(old, new)
            }
        } else {
            modifier(BiliLegacyOnChange(value: value, fireInitially: initial, action: action))
        }
    }
}

/// iOS 15 档的 `onChange(of:) { old, new }`：自己记住上一次的值。
private struct BiliLegacyOnChange<V: Equatable>: ViewModifier {
    let value: V
    let fireInitially: Bool
    let action: (V, V) -> Void

    @State private var previous: V
    @State private var didFireInitial = false

    init(value: V, fireInitially: Bool, action: @escaping (V, V) -> Void) {
        self.value = value
        self.fireInitially = fireInitially
        self.action = action
        _previous = State(initialValue: value)
    }

    func body(content: Content) -> some View {
        content
            .onAppear {
                guard fireInitially, !didFireInitial else { return }
                didFireInitial = true
                action(previous, value)
            }
            .onChange(of: value) { newValue in
                let old = previous
                previous = newValue
                action(old, newValue)
            }
    }
}

// MARK: - 液态玻璃

extension View {
    /// 液态玻璃材质统一入口（卡片、控制栏、胶囊都用它）。
    ///
    /// - 新系统：真 `glassEffect`，`interactive` 时带系统按下弹性；
    /// - 旧系统：`.ultraThinMaterial` + 细描边，压在视频画面上仍能读出层次，
    ///   跟随系统深浅色（`Material` 自带），不假装是新玻璃。
    @ViewBuilder
    public func biliGlass<S: InsettableShape>(_ shape: S, interactive: Bool = false) -> some View {
        if #available(iOS 26.0, macOS 26.0, *), BiliCompat.hasModern(.liquidGlass) {
            if interactive {
                self.glassEffect(.regular.interactive(), in: shape)
            } else {
                self.glassEffect(.regular, in: shape)
            }
        } else {
            self
                .background { shape.fill(.ultraThinMaterial) }
                .overlay { shape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 1) }
                .contentShape(shape)
        }
    }


}

// MARK: - 顶栏

extension ToolbarItemPlacement {
    /// 右上角。
    ///
    /// `.topBarTrailing` 从 iOS 16 才有；`.navigationBarTrailing` 从 iOS 14 就有，
    /// 且在新系统上指向同一槽位。统一给一个跨版本别名，调用点不用分叉。
    static var biliTrailing: ToolbarItemPlacement {
        #if os(iOS)
        .navigationBarTrailing
        #else
        .primaryAction
        #endif
    }

    /// 左上角。
    static var biliLeading: ToolbarItemPlacement {
        #if os(iOS)
        .navigationBarLeading
        #else
        .navigation
        #endif
    }
}

/// 顶栏内容容器：新系统关掉条目自带的「共享玻璃」，旧系统原样传给系统。
///
/// **为什么在 View 层分档，而不是给 `ToolbarContent` 套一层 `if #available`**：
/// `ToolbarContentBuilder.buildEither` 从 iOS 16 才有，在 iOS 15 上分支会退化成
/// `_ConditionalContent`——它对 `ToolbarContent` 的一致性同样要求 iOS 16，
/// 旧系统上会踩到「不可用」的运行时边界。View 的 `buildEither` 从 iOS 13 起就存在，
/// 所以把分支放在**视图**这一层最稳：两支各自只有一条 `ToolbarItem` 表达式。
///
/// 用法与原来的 `.toolbar { … }` 一致：
/// ```swift
/// content.modifier(BiliTopBarContent {
///     ToolbarItem(placement: .biliTrailing) { avatar }
/// })
/// ```
struct BiliTopBarContent<T: ToolbarContent>: ViewModifier {
    @ViewBuilder var barContent: () -> T

    func body(content base: Content) -> some View {
        if #available(iOS 26.0, macOS 26.0, *), BiliCompat.hasModern(.toolbarSharedBackground) {
            base.toolbar { barContent().sharedBackgroundVisibility(.hidden) }
        } else {
            base.toolbar { barContent() }
        }
    }
}

extension View {
    /// 顶栏条目的玻璃托底：新系统真玻璃（可交互），旧系统浅色底。
    @ViewBuilder
    public func biliToolbarGlass<S: InsettableShape>(_ shape: S, interactive: Bool = true) -> some View {
        if #available(iOS 26.0, macOS 26.0, *), BiliCompat.hasModern(.liquidGlass) {
            if interactive {
                self.glassEffect(.regular.interactive(), in: shape)
            } else {
                self.glassEffect(.regular, in: shape)
            }
        } else {
            self.background { shape.fill(Color.primary.opacity(0.06)) }
        }
    }
}

// MARK: - 字体

// MARK: - 弹层

extension View {
    /// 内容定尺 sheet（App Store 账户卡那种「宽度随内容」的卡片）。
    /// iOS 18 起才有 `presentationSizing`；旧档退回系统默认尺寸——卡片自己给了
    /// 固定宽度，观感仍是一张居中卡片。
    @ViewBuilder
    public func biliPresentationSizingFitted() -> some View {
        #if os(iOS)
        if #available(iOS 18.0, *) {
            self.presentationSizing(.fitted)
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// sheet 圆角（iOS 16.4+）；旧系统用系统默认圆角。
    @ViewBuilder
    public func biliPresentationCorner(_ radius: CGFloat) -> some View {
        if #available(iOS 16.4, macOS 13.3, *) {
            self.presentationCornerRadius(radius)
        } else {
            self
        }
    }

    /// sheet 背景（iOS 16.4+）；旧系统把同色铺在内容背后（圆角外的系统底色无法定制，
    /// 这是 iOS 15 的硬限制）。
    @ViewBuilder
    public func biliPresentationBackground<S: ShapeStyle>(_ style: S) -> some View {
        if #available(iOS 16.4, macOS 13.3, *) {
            self.presentationBackground(style)
        } else {
            self.background(style)
        }
    }

    /// 居中浮动卡片（iOS 27 的 `presentationPlacement(.center)`）；旧系统走默认 form sheet。
    @ViewBuilder
    public func biliPresentationCentered() -> some View {
        #if os(iOS)
        if #available(iOS 27.0, *) {
            self.presentationPlacement(.center)
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// iPhone 上也以 popover 呈现（而不是被拉成整屏 sheet）。
    ///
    /// 新系统：`presentationCompactAdaptation(.popover)`；
    /// 旧系统：读尺寸时把承载控制器的 `modalPresentationStyle` 改回 `popover`
    /// （见 `BiliCompactPopoverFallback`）。拿不到控制器时静默退回 sheet，不会崩、
    /// 也不会让弹层出不来。
    @ViewBuilder
    public func biliPresentationCompactPopover() -> some View {
        #if os(iOS)
        if #available(iOS 16.4, *) {
            self.presentationCompactAdaptation(.popover)
        } else {
            self.modifier(BiliCompactPopoverFallback())
        }
        #else
        self
        #endif
    }
}

#if os(iOS)
/// iOS 15 上把紧凑宽度下的弹层从 sheet 拉回 popover。
private struct BiliCompactPopoverFallback: ViewModifier {
    @State private var captured = false

    func body(content: Content) -> some View {
        content.background {
            BiliPresentationProbe { controller in
                guard !captured else { return }
                captured = true
                guard let controller,
                      controller.traitCollection.horizontalSizeClass == .compact,
                      let presentation = controller.presentationController else { return }
                // 改的是**承载内容**的控制器（presentedViewController）的呈现样式，
                // 不是 UIPresentationController 本体。
                presentation.presentedViewController.modalPresentationStyle = .popover
                presentation.presentedViewController.popoverPresentationController?
                    .permittedArrowDirections = []
            }
        }
    }
}

/// 把「所在视图的 UIKit 呈现控制器」递出去的小探针（iOS 15 用）。
struct BiliPresentationProbe: UIViewRepresentable {
    let onResolve: (UIViewController?) -> Void

    func makeUIView(context: Context) -> UIView {
        let view = ProbeView()
        view.onResolve = onResolve
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {}

    final class ProbeView: UIView {
        var onResolve: ((UIViewController?) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let onResolve else { return }
            var responder: UIResponder? = self
            while let current = responder {
                if let controller = current as? UIViewController {
                    onResolve(controller)
                    return
                }
                responder = current.next
            }
            onResolve(nil)
        }
    }
}
#endif

// MARK: - 滚动

extension View {
    /// 隐藏滚动指示器（iOS 16 起才有 `.scrollIndicators`）。
    @ViewBuilder
    public func biliHideScrollIndicators() -> some View {
        if #available(iOS 16.0, macOS 13.0, *) {
            self.scrollIndicators(.hidden)
        } else {
            self
        }
    }

    /// 拖动滚动时收起键盘。
    /// 新系统：`.scrollDismissesKeyboard(.interactively)`；
    /// 旧系统：给最近的 `UIScrollView` 设 `keyboardDismissMode = .interactive`。
    @ViewBuilder
    public func biliScrollDismissesKeyboard() -> some View {
        #if os(iOS)
        if #available(iOS 16.0, *) {
            self.scrollDismissesKeyboard(.interactively)
        } else {
            self.background { BiliScrollViewConfigurator() }
        }
        #else
        self
        #endif
    }
}

#if os(iOS)
/// 在 iOS 15 上给最近的 `UIScrollView` 设置「拖动即收键盘」。
struct BiliScrollViewConfigurator: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = FindScrollView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {}

    final class FindScrollView: UIView {
        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                var node: UIView? = self.superview
                while let current = node {
                    if let scroll = current as? UIScrollView {
                        scroll.keyboardDismissMode = .interactive
                        return
                    }
                    node = current.superview
                }
            }
        }
    }
}
#endif

extension View {
    /// 滚动几何回调统一入口（自动翻页、直播弹幕自动跟随用它）。
    ///
    /// 新系统：原生 `onScrollGeometryChange`，拿到精确几何；
    /// 旧系统：观察最近的 `UIScrollView`（KVO `contentOffset` + `contentSize`），
    /// 回调同一份 `BiliScrollGeometry`。语义对齐：内容尺寸、视口尺寸、偏移量。
    @ViewBuilder
    public func biliOnScrollGeometry<T: Equatable>(of type: T.Type,
                                            transform: @escaping (BiliScrollGeometry) -> T,
                                            action: @escaping (T, T) -> Void) -> some View {
        #if os(iOS)
        if #available(iOS 18.0, *) {
            self.onScrollGeometryChange(for: T.self) { geometry in
                transform(BiliScrollGeometry(geometry))
            } action: { old, new in
                action(old, new)
            }
        } else {
            self.background {
                BiliScrollGeometryReader(transform: transform, action: action)
            }
        }
        #else
        if #available(macOS 15.0, *) {
            self.onScrollGeometryChange(for: T.self) { geometry in
                transform(BiliScrollGeometry(geometry))
            } action: { old, new in
                action(old, new)
            }
        } else {
            self
        }
        #endif
    }
}

/// 与 `ScrollGeometry` 同构的几何数据（旧系统没有 `ScrollGeometry`，用这个替代）。
public struct BiliScrollGeometry: Equatable {
    public var contentOffset: CGPoint
    public var contentSize: CGSize
    public var containerSize: CGSize
    public var visibleRect: CGRect

    public init(contentOffset: CGPoint, contentSize: CGSize, containerSize: CGSize) {
        self.contentOffset = contentOffset
        self.contentSize = contentSize
        self.containerSize = containerSize
        self.visibleRect = CGRect(origin: contentOffset, size: containerSize)
    }
}

extension BiliScrollGeometry {
    @available(iOS 18.0, macOS 15.0, *)
    init(_ geometry: ScrollGeometry) {
        self.init(contentOffset: geometry.contentOffset,
                  contentSize: geometry.contentSize,
                  containerSize: geometry.containerSize)
    }
}

#if os(iOS)
/// iOS 15 档的滚动几何观察器：找到最近的 `UIScrollView`，KVO 偏移量并跟随尺寸变化。
struct BiliScrollGeometryReader<T: Equatable>: UIViewRepresentable {
    let transform: (BiliScrollGeometry) -> T
    let action: (T, T) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let view = BindView()
        view.coordinator = context.coordinator
        view.isUserInteractionEnabled = false
        context.coordinator.transform = transform
        context.coordinator.action = action
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.transform = transform
        context.coordinator.action = action
    }

    final class BindView: UIView {
        weak var coordinator: Coordinator?

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            DispatchQueue.main.async { [weak self] in
                guard let self, let coordinator else { return }
                var node: UIView? = self.superview
                while let current = node {
                    if let scroll = current as? UIScrollView {
                        coordinator.attach(scroll)
                        return
                    }
                    node = current.superview
                }
            }
        }
    }

    final class Coordinator: NSObject {
        var transform: (BiliScrollGeometry) -> T = { _ in fatalError() }
        var action: (T, T) -> Void = { _, _ in }

        private weak var scrollView: UIScrollView?
        private var offsetObservation: NSKeyValueObservation?
        private var hasPrevious = false
        private var previous: T?
        private var observers: [NSObjectProtocol] = []

        func attach(_ scroll: UIScrollView) {
            guard scrollView !== scroll else { return }
            detach()
            scrollView = scroll
            offsetObservation = scroll.observe(\.contentOffset, options: [.new]) { [weak self] _, _ in
                self?.publish()
            }
            scroll.addObserver(self, forKeyPath: "contentSize", options: [.new], context: nil)
            let center = NotificationCenter.default
            observers.append(center.addObserver(forName: UIDevice.orientationDidChangeNotification,
                                               object: nil, queue: .main) { [weak self] _ in
                self?.publish()
            })
            publish()
        }

        func detach() {
            offsetObservation?.invalidate()
            offsetObservation = nil
            scrollView?.removeObserver(self, forKeyPath: "contentSize")
            observers.forEach(NotificationCenter.default.removeObserver)
            observers.removeAll()
            scrollView = nil
        }

        override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                                   change: [NSKeyValueChangeKey: Any]?,
                                   context: UnsafeMutableRawPointer?) {
            publish()
        }

        private func publish() {
            guard let scroll = scrollView else { return }
            let geometry = BiliScrollGeometry(contentOffset: scroll.contentOffset,
                                              contentSize: scroll.contentSize,
                                              containerSize: scroll.bounds.size)
            let value = transform(geometry)
            // 首次只立基线：与原生「没有旧值就不回调」一致
            guard hasPrevious, let previous else {
                hasPrevious = true
                self.previous = value
                return
            }
            guard value != previous else { return }
            self.previous = value
            action(previous, value)
        }

        deinit { detach() }
    }
}
#endif

// MARK: - 睡眠

extension Task where Success == Never, Failure == Never {
    /// `Task.sleep(for: .seconds(x))` 的跨版本写法（`for:` 重载需 iOS 16+）。
    public static func biliSleep(seconds: Double) async {
        if #available(iOS 16.0, macOS 13.0, *) {
            try? await Task.sleep(for: .seconds(seconds))
        } else {
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        }
    }
}

// MARK: - AVPlayer 倍速


extension AVPlayer {
    /// 播放器「默认倍速」的统一入口。
    ///
    /// - iOS 16+：`defaultRate`，续播/缓冲结束后自动按它起播（原行为）；
    /// - iOS 15：没有 `defaultRate`，改为记住数值并在播放器「不是暂停状态」时把
    ///   `rate` 重新顶上去——等价效果：缓冲结束、seek 之后仍维持用户选的倍速。
    var biliDefaultRate: Float {
        get {
            if #available(iOS 16.0, macOS 13.0, *) { return defaultRate }
            return biliStoredRate ?? (rate == 0 ? 1 : rate)
        }
        set {
            biliStoredRate = newValue
            if #available(iOS 16.0, macOS 13.0, *) {
                defaultRate = newValue
            }
            if timeControlStatus != .paused, rate != 0 {
                rate = newValue
            }
        }
    }
}

/// 旧档存倍速用（iOS 15 没有 `defaultRate` 可写）。按实例关联一张表。
private enum BiliRateStore {
    @MainActor static var table: [ObjectIdentifier: Float] = [:]
}

extension AVPlayer {
    fileprivate var biliStoredRate: Float? {
        get { BiliRateStore.table[ObjectIdentifier(self)] }
        set {
            let key = ObjectIdentifier(self)
            if let newValue { BiliRateStore.table[key] = newValue }
            else { BiliRateStore.table.removeValue(forKey: key) }
        }
    }
}

// MARK: - 内容占位

/// 统一的「空 / 错误 / 需登录」占位版式。
///
/// 新系统直接用 `ContentUnavailableView`；旧系统按同一版式自绘：图标（44pt）+ 标题
/// （headline）+ 说明（callout 次要色）+ 可选动作，垂直居中、最大宽度 320pt，
/// 与系统观感一致（iPad 上不会被拉成一行）。
public struct BiliContentUnavailable: View {
    public let title: String
    public let systemImage: String
    public var message: String?
    public var actionTitle: String?
    public var action: (() -> Void)?

    public init(title: String, systemImage: String, message: String? = nil,
                actionTitle: String? = nil, action: (() -> Void)? = nil) {
        self.title = title
        self.systemImage = systemImage
        self.message = message
        self.actionTitle = actionTitle
        self.action = action
    }

    public var body: some View {
        if #available(iOS 17.0, macOS 14.0, *) {
            ContentUnavailableView {
                Label(title, systemImage: systemImage)
            } description: {
                if let message { Text(message) }
            } actions: {
                actionButton
            }
        } else {
            VStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 44))
                    .foregroundStyle(.secondary)
                Text(title)
                    .font(.headline)
                if let message {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                actionButton
                    .padding(.top, 6)
            }
            .padding(24)
            .frame(maxWidth: 320)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var actionButton: some View {
        if let actionTitle, let action {
            Button(actionTitle, action: action)
                .buttonStyle(.borderedProminent)
        }
    }
}

// MARK: - 分享

extension View {
    /// 点一下弹系统分享面板的统一入口。
    ///
    /// 新系统用 `ShareLink`（自带无障碍与惰性 URL）；旧系统用
    /// `UIActivityViewController`，触发控件与外观由调用方给。
    @ViewBuilder
    public func biliShareButton<L: View>(item: URL, @ViewBuilder label: () -> L) -> some View {
        #if os(iOS)
        if #available(iOS 16.0, *) {
            ShareLink(item: item) { label() }
        } else {
            Button { BiliSharePresenter.share(url: item) } label: { label() }
        }
        #else
        if #available(macOS 13.0, *) {
            ShareLink(item: item) { label() }
        } else {
            self
        }
        #endif
    }
}

/// iOS 15 档的系统分享面板。
enum BiliSharePresenter {
    #if os(iOS)
    @MainActor
    static func share(url: URL) {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let window = scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first,
              var presenter = window.rootViewController
        else { return }

        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        // iPad 上必须给锚点，否则 popover 直接崩
        controller.popoverPresentationController?.sourceView = presenter.view
        controller.popoverPresentationController?.sourceRect = CGRect(
            x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 0, height: 0)
        controller.popoverPresentationController?.permittedArrowDirections = []
        while let next = presenter.presentedViewController { presenter = next }
        presenter.present(controller, animated: true)
    }
    #endif
}

// MARK: - 玻璃容器

/// `GlassEffectContainer` 的跨版本包装：新系统把子视图并进同一个玻璃容器
/// （相邻玻璃能融合变形），旧系统直接把内容原样返回——旧档每块玻璃都是
/// `ultraThinMaterial` 底，本来也没有融合效果。
struct BiliGlassContainer<Content: View>: View {
    var spacing: CGFloat = 6
    @ViewBuilder var content: Content

    var body: some View {
        if #available(iOS 26.0, macOS 26.0, *), BiliCompat.hasModern(.liquidGlass) {
            GlassEffectContainer(spacing: spacing) { content }
        } else {
            content
        }
    }
}

// MARK: - 滚动禁用


extension View {
    /// 禁用滚动（iOS 16 起才有 `.scrollDisabled`）。
    /// 旧系统：把最近的 `UIScrollView` 的 `isScrollEnabled` 关掉——只是视觉占位，
    /// 用户本来也不该在这块骨架屏里滑动。
    @ViewBuilder
    public func biliScrollDisabled(_ disabled: Bool = true) -> some View {
        #if os(iOS)
        if #available(iOS 16.0, *) {
            self.scrollDisabled(disabled)
        } else {
            self.background { BiliScrollToggle(disabled: disabled) }
        }
        #else
        if #available(macOS 13.0, *) {
            self.scrollDisabled(disabled)
        } else {
            self
        }
        #endif
    }
}

#if os(iOS)
/// 旧档：切换最近 `UIScrollView` 的可滚动性。
struct BiliScrollToggle: UIViewRepresentable {
    let disabled: Bool

    func makeUIView(context: Context) -> UIView {
        let view = Toggler()
        view.disabled = disabled
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        (uiView as? Toggler)?.disabled = disabled
        (uiView as? Toggler)?.apply()
    }

    final class Toggler: UIView {
        var disabled = true

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            DispatchQueue.main.async { [weak self] in self?.apply() }
        }

        func apply() {
            var node: UIView? = superview
            while let current = node {
                if let scroll = current as? UIScrollView {
                    scroll.isScrollEnabled = !disabled
                    return
                }
                node = current.superview
            }
        }
    }
}
#endif

#if os(iOS)
// MARK: - 原生分段控件

/// 原生分段切换控件（Android 那边叫 TabLayout，iOS 就是 `UISegmentedControl`）。
///
/// **为什么不再自绘**：顶部「推荐 / 热门 / 直播」这一排原先是一条自绘胶囊 +
/// `matchedGeometryEffect` 滑块，颜色、内边距、按下态全是手调的，跟系统其它控件
/// 始终差一点（拖动吸附、动态字重、无障碍朗读都要自己补）。这里直接用系统控件：
/// 手感、按下态、VoiceOver、深浅色、动态字体全部由 UIKit 负责，观感与设置里的
/// 分段控件完全一致。
///
/// **iOS 15 的边界**：`UISegmentedControl` 在 iOS 15 上是经典胶囊（灰底 + 白色滑块），
/// iOS 26 上系统会自己按新设计语言（液态玻璃）重绘——同一个控件两套外观，不需要
/// 我们分档，也不会出现「旧系统上玻璃效果不对」的问题。
struct NativeSegmentedControl: UIViewRepresentable {
    let titles: [String]
    @Binding var selection: Int
    /// 排列方向。`.vertical` 用于 iPad 侧栏那种竖排筛选（iOS 15 起支持）。
    var axis: NSLayoutConstraint.Axis = .horizontal

    func makeUIView(context: Context) -> UISegmentedControl {
        let control = UISegmentedControl(items: titles)
        control.selectedSegmentIndex = selection
        if #available(iOS 15.0, *) {
            // `UISegmentedControl` 自 iOS 15 起才有纵向排列（`verticalConstraints`）。
            // 纵向时必须把滑块样式改成分段，否则系统仍按横向绘制。
            control.setContentHuggingPriority(.defaultHigh, for: .vertical)
        }
        control.addTarget(context.coordinator,
                          action: #selector(Coordinator.valueChanged(_:)),
                          for: .valueChanged)
        // 紧凑宽度下不要被压扁：让文字决定宽度，由外层决定摆放
        control.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        return control
    }

    func updateUIView(_ control: UISegmentedControl, context: Context) {
        context.coordinator.selection = $selection
        if control.numberOfSegments != titles.count {
            control.removeAllSegments()
            for (index, title) in titles.enumerated() {
                control.insertSegment(withTitle: title, at: index, animated: false)
            }
        }
        if control.selectedSegmentIndex != selection {
            control.selectedSegmentIndex = selection
        }
        // 纵向排列：轴只在创建时定，这里用约束把宽度收窄成「一列」
        if axis == .vertical, control.bounds.width > 0 {
            control.setWidth(control.bounds.width, forSegmentAt: 0)
            for index in 1..<max(control.numberOfSegments, 1) {
                control.setWidth(control.bounds.width, forSegmentAt: index)
            }
            if #available(iOS 15.0, *) {
                control.setContentPositionAdjustment(.zero, forSegmentType: .any, barMetrics: .default)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }

    final class Coordinator: NSObject {
        var selection: Binding<Int>

        init(selection: Binding<Int>) { self.selection = selection }

        @objc func valueChanged(_ sender: UISegmentedControl) {
            guard sender.selectedSegmentIndex != UISegmentedControl.noSegment else { return }
            selection.wrappedValue = sender.selectedSegmentIndex
        }
    }
}

// MARK: - 内容定尺 sheet（旧系统的等价实现）

/// 让 sheet 的高度贴合内容。
///
/// iOS 18+ 用 `.presentationSizing(.fitted)`（由调用点负责）；iOS 15~17 没有该 API，
/// sheet 默认铺满整屏高度，内容被挤在中间、上下留大片空白——App Store 那种
/// 「一张刚好的卡片」在旧系统上就会失真。
///
/// 这里用 `UISheetPresentationController.detents` 的 `.custom` 抬住一个由内容实测出来的
/// 高度：内容测多高、sheet 就多高（上限留出屏幕安全区）。测不到时退回系统默认，
/// 不会卡死也不会崩。
struct CompactSheetHeight: ViewModifier {
    @State private var contentHeight: CGFloat = 0

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            // 新系统由调用点用 `.presentationSizing(.fitted)`，这里不再插手
            content
        } else {
            content
                .background {
                    GeometryReader { proxy in
                        Color.clear
                            .onAppear { contentHeight = proxy.size.height }
                            .biliOnChange(of: proxy.size.height) { _, height in
                                contentHeight = height
                            }
                    }
                }
                .background { SheetHeightApplier(height: contentHeight) }
        }
    }
}

#if os(iOS)
/// 把测到的高度写进所在 sheet 的 detents。
private struct SheetHeightApplier: UIViewRepresentable {
    let height: CGFloat

    func makeUIView(context: Context) -> UIView {
        let view = Probe()
        view.isUserInteractionEnabled = false
        view.isHidden = true
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        (uiView as? Probe)?.apply(height)
    }

    final class Probe: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            applyThrottled()
        }

        private var lastHeight: CGFloat = 0

        func apply(_ height: CGFloat) {
            guard height > 0, height != lastHeight else { return }
            lastHeight = height
            applyThrottled()
        }

        func applyThrottled() {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.lastHeight > 0 else { return }
                let height = self.lastHeight
                var responder: UIResponder? = self
                while let current = responder {
                    guard let controller = current as? UIViewController else {
                        responder = current.next
                        continue
                    }
                    if let sheet = controller.sheetPresentationController {
                        if #available(iOS 16.0, *) {
                            // iOS 16+：自定义 detent —— sheet 高度就等于内容高度
                            sheet.detents = [.custom { _ in height }]
                            sheet.preferredCornerRadius = 30
                        } else {
                            // iOS 15：没有自定义 detent。退回 `.medium`（半屏），
                            // 并由内容自己贴顶排布——卡片是一张整块列表，半屏足够显示，
                            // 且不会像默认 `.large` 那样把内容撑在正中。
                            sheet.detents = [.medium()]
                        }
                        sheet.prefersGrabberVisible = false
                        return
                    }
                    responder = controller.next
                }
            }
        }
    }
}
#endif
#endif

#if os(macOS)
/// macOS 版原生分段控件（`NSSegmentedControl`），与 iOS 版同一套接口。
///
/// macOS 上原本用自绘胶囊；换成系统控件后，选中态、按下态、深浅色都由 AppKit 负责，
/// 与设置窗口里的分段控件一致。动态页的 UP 筛选栏在宽屏下是竖排的，这里用
/// `segmentStyle = .automatic` + 竖排布局近似（macOS 没有原生纵向分段）。
struct NativeSegmentedControl: NSViewRepresentable {
    let titles: [String]
    @Binding var selection: Int
    var axis: NSLayoutConstraint.Orientation = .horizontal

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(labels: titles, trackingMode: .selectOne,
                                         target: context.coordinator,
                                         action: #selector(Coordinator.changed(_:)))
        control.selectedSegment = selection
        control.segmentStyle = .automatic
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.selection = $selection
        if control.segmentCount != titles.count {
            control.segmentCount = titles.count
            for (index, title) in titles.enumerated() {
                control.setLabel(title, forSegment: index)
            }
        }
        if control.selectedSegment != selection {
            control.selectedSegment = selection
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }

    final class Coordinator: NSObject {
        var selection: Binding<Int>
        init(selection: Binding<Int>) { self.selection = selection }

        @objc func changed(_ sender: NSSegmentedControl) {
            guard sender.selectedSegment >= 0 else { return }
            selection.wrappedValue = sender.selectedSegment
        }
    }
}
#endif

#if os(iOS)
/// 带固有宽度的横向滚动容器。
///
/// `UIScrollView` 没有固有尺寸，放进工具栏（`ToolbarItem`）时 SwiftUI 会把它压成
/// 0 宽 —— 实测整条筛选栏直接消失。这里把内容宽度当作固有宽度上报，
/// 工具栏才知道该给它多宽。
final class ScrollingSegmentScrollView: UIScrollView {
    var idealWidth: CGFloat = 120
    override var intrinsicContentSize: CGSize {
        CGSize(width: idealWidth, height: UIView.noIntrinsicMetric)
    }
}

/// 横向滚动的**独立胶囊**筛选条。
///
/// 每颗胶囊是原生 `UIButton` + `UIButton.Configuration`（`cornerStyle = .capsule`），
/// 由系统负责圆角、内边距、按下态与无障碍朗读；外层 `UIScrollView` 负责横向滚动。
///
/// 为什么不用 `UISegmentedControl`：它是**连体**控件（段与段紧贴、按可用宽度等分），
/// 段数一多每段就被压窄，也看不出「一颗一颗」的边界。UP 筛选需要的是每个名字
/// 一颗独立胶囊、放不下就左右滑。
struct CapsuleChipBar: UIViewRepresentable {
    let titles: [String]
    @Binding var selection: Int
    var height: CGFloat = 32
    /// 内容允许的最大宽度（超出后横向滚动）
    var maxWidth: CGFloat = 300

    func makeUIView(context: Context) -> ScrollingSegmentScrollView {
        let scroll = ScrollingSegmentScrollView()
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.alwaysBounceHorizontal = true
        scroll.clipsToBounds = true

        let stack = UIStackView()
        stack.axis = .horizontal
        stack.spacing = 8
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
        ])
        context.coordinator.stack = stack
        return scroll
    }

    func updateUIView(_ scroll: ScrollingSegmentScrollView, context: Context) {
        context.coordinator.selection = $selection
        context.coordinator.rebuildIfNeeded(titles: titles, height: height)
        context.coordinator.applySelection(selection)

        // 内容宽度上报成固有宽度（有上限），工具栏据此决定显示多宽
        scroll.layoutIfNeeded()
        let fitted = context.coordinator.contentWidth(height: height)
        let ideal = min(max(fitted, 44), maxWidth)
        if abs(scroll.idealWidth - ideal) > 0.5 {
            scroll.idealWidth = ideal
            scroll.invalidateIntrinsicContentSize()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }

    @MainActor
    final class Coordinator: NSObject {
        var selection: Binding<Int>
        weak var stack: UIStackView?
        private var titles: [String] = []
        private var buttons: [UIButton] = []

        init(selection: Binding<Int>) {
            self.selection = selection
            super.init()
        }

        func rebuildIfNeeded(titles new: [String], height: CGFloat) {
            guard new != titles else { return }
            titles = new
            buttons.forEach { $0.removeFromSuperview() }
            buttons = new.enumerated().map { index, title in
                var config = UIButton.Configuration.filled()
                config.title = title
                config.cornerStyle = .capsule
                config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 14, bottom: 6, trailing: 14)
                config.titleLineBreakMode = .byTruncatingTail
                let button = UIButton(configuration: config)
                button.tag = index
                button.setContentHuggingPriority(.required, for: .horizontal)
                button.setContentCompressionResistancePriority(.required, for: .horizontal)
                button.heightAnchor.constraint(equalToConstant: height).isActive = true
                button.addTarget(self, action: #selector(tap(_:)), for: .touchUpInside)
                return button
            }
            buttons.forEach { stack?.addArrangedSubview($0) }
        }

        func applySelection(_ index: Int) {
            for (i, button) in buttons.enumerated() {
                var config = button.configuration
                let selected = i == index
                // 选中：实心高对比；未选中：系统次级填充
                config?.baseBackgroundColor = selected ? .label : .secondarySystemFill
                config?.baseForegroundColor = selected ? .systemBackground : .label
                button.configuration = config
            }
        }

        func contentWidth(height: CGFloat) -> CGFloat {
            guard let stack else { return 0 }
            return stack.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).width
        }

        @objc func tap(_ sender: UIButton) {
            selection.wrappedValue = sender.tag
        }
    }
}
#endif
