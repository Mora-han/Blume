import AVFoundation
import SwiftUI
#if os(iOS)
import ObjectiveC
import UIKit
#endif

/// 跨版本原生适配层（最低支持 **iOS / iPadOS 15.0+** 与 **macOS 13.0+**）。
///
/// 策略：
/// - iOS 26 / macOS 26：保留全量原生液态玻璃、`sharedBackgroundVisibility`、`Tab` + `sidebarAdaptable`、`zoom` 转场；
/// - iOS 16–18 / macOS 14–15：按系统能力逐档回退至对应原生 API；
/// - iOS 15 / macOS 13：使用轻量材质与公开兼容实现（跳过非核心动效与触觉反馈），保障稳定与流畅度。

// MARK: - 动画

extension Animation {
    public static func biliSnappy(duration: Double) -> Animation {
        if #available(iOS 17.0, macOS 14.0, *) {
            return .snappy(duration: duration)
        } else {
            return .spring(response: duration, dampingFraction: 0.86)
        }
    }
}

// MARK: - onChange（支持 old/new 与 initial）

private struct BiliOnChangeModifier<V: Equatable>: ViewModifier {
    let value: V
    let initial: Bool
    let action: (V, V) -> Void
    @State private var previous: V

    init(value: V, initial: Bool, action: @escaping (V, V) -> Void) {
        self.value = value
        self.initial = initial
        self.action = action
        _previous = State(initialValue: value)
    }

    func body(content: Content) -> some View {
        if #available(iOS 17.0, macOS 14.0, *) {
            content.onChange(of: value, initial: initial, action)
        } else {
            content
                .onAppear {
                    if initial {
                        action(previous, value)
                    }
                }
                .onChange(of: value) { newValue in
                    let oldValue = previous
                    previous = newValue
                    action(oldValue, newValue)
                }
        }
    }
}

extension View {
    public func biliOnChange<V: Equatable>(
        of value: V,
        initial: Bool = false,
        perform action: @escaping (V, V) -> Void
    ) -> some View {
        modifier(BiliOnChangeModifier(value: value, initial: initial, action: action))
    }
}

// MARK: - 触觉反馈与符号动效（iOS 17+/macOS 14+ 原生，低版本静默跳过）

public enum BiliSensoryTrigger {
    case selection
    case impactLight
    case impactMedium
    case impactRigid
    case success
}

extension View {
    @ViewBuilder
    public func biliSensoryFeedback<T: Equatable>(_ kind: BiliSensoryTrigger, trigger: T) -> some View {
        if #available(iOS 17.0, macOS 14.0, *) {
            switch kind {
            case .selection:
                sensoryFeedback(.selection, trigger: trigger)
            case .impactLight:
                sensoryFeedback(.impact(weight: .light), trigger: trigger)
            case .impactMedium:
                sensoryFeedback(.impact(weight: .medium), trigger: trigger)
            case .impactRigid:
                sensoryFeedback(.impact(flexibility: .rigid, intensity: 0.5), trigger: trigger)
            case .success:
                sensoryFeedback(.success, trigger: trigger)
            }
        } else {
            self
        }
    }

    @ViewBuilder
    public func biliSymbolReplaceTransition() -> some View {
        if #available(iOS 17.0, macOS 14.0, *) {
            contentTransition(.symbolEffect(.replace))
        } else {
            self
        }
    }

    @ViewBuilder
    public func biliNumericTextTransition() -> some View {
        if #available(iOS 16.0, macOS 13.0, *) {
            contentTransition(.numericText())
        } else {
            self
        }
    }
}

// MARK: - 几何监听（替代 iOS 16+ / macOS 13+ onGeometryChange）

private struct BiliGeometryReaderModifier<T: Equatable>: ViewModifier {
    let transform: (GeometryProxy) -> T
    let action: (T, T) -> Void
    @State private var lastValue: T?

    func body(content: Content) -> some View {
        content.background(
            GeometryReader { proxy in
                let value = transform(proxy)
                Color.clear
                    .onAppear {
                        if lastValue == nil {
                            lastValue = value
                            action(value, value)
                        }
                    }
                    .biliOnChange(of: value) { _, newValue in
                        let oldValue = lastValue ?? newValue
                        guard oldValue != newValue else { return }
                        lastValue = newValue
                        action(oldValue, newValue)
                    }
            }
        )
    }
}

extension View {
    @ViewBuilder
    func biliOnGeometryChange<T: Equatable>(
        for type: T.Type,
        of transform: @escaping (GeometryProxy) -> T,
        action: @escaping (T, T) -> Void
    ) -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            onGeometryChange(for: type, of: transform, action: action)
        } else {
            modifier(BiliGeometryReaderModifier(transform: transform, action: action))
        }
    }

    @ViewBuilder
    func biliOnGeometryChange<T: Equatable>(
        for type: T.Type,
        of transform: @escaping (GeometryProxy) -> T,
        action: @escaping (T) -> Void
    ) -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            onGeometryChange(for: type, of: transform, action: action)
        } else {
            modifier(BiliGeometryReaderModifier(transform: transform, action: { _, newValue in
                action(newValue)
            }))
        }
    }
}

// MARK: - 字体与行数兼容

extension View {
    @ViewBuilder
    func biliLineLimit(_ number: Int, reservesSpace: Bool) -> some View {
        if #available(iOS 16.0, macOS 13.0, *) {
            lineLimit(number, reservesSpace: reservesSpace)
        } else {
            lineLimit(number)
        }
    }

    @ViewBuilder
    func biliFontWeight(_ weight: Font.Weight) -> some View {
        if #available(iOS 16.0, macOS 13.0, *) {
            fontWeight(weight)
        } else {
            self
        }
    }
}

// MARK: - 液态玻璃（iOS 26 / macOS 26 原生；低版本降级为系统轻量材质）

extension View {
    @ViewBuilder
    public func biliGlass<S: InsettableShape>(_ shape: S, interactive: Bool = false) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            if interactive {
                glassEffect(.regular.interactive(), in: shape)
            } else {
                glassEffect(.regular, in: shape)
            }
        } else {
            #if os(iOS)
            self
                .background(.ultraThinMaterial, in: shape)
                .overlay(
                    shape.strokeBorder(Color(.separator).opacity(0.35), lineWidth: 0.5)
                )
            #else
            self
                .background(.ultraThinMaterial, in: shape)
                .overlay(
                    shape.strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
                )
            #endif
        }
    }

    /// 顶栏图标按钮的玻璃底。
    @ViewBuilder
    public func biliToolbarGlass<S: InsettableShape>(_ shape: S) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            glassEffect(.regular.interactive(), in: shape)
        } else {
            #if os(iOS)
            self
                .background(.thinMaterial, in: shape)
                .overlay(
                    shape.strokeBorder(Color(.separator).opacity(0.3), lineWidth: 0.5)
                )
            #else
            self
                .background(.thinMaterial, in: shape)
                .overlay(
                    shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                )
            #endif
        }
    }
}

// MARK: - 顶栏

extension ToolbarItemPlacement {
    static var biliTrailing: ToolbarItemPlacement {
        #if os(iOS)
        .navigationBarTrailing
        #else
        .primaryAction
        #endif
    }

    static var biliLeading: ToolbarItemPlacement {
        #if os(iOS)
        .navigationBarLeading
        #else
        .navigation
        #endif
    }
}

struct BiliTopBarContent<T: ToolbarContent>: ViewModifier {
    @ViewBuilder var barContent: () -> T

    func body(content base: Content) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            base.toolbar {
                barContent().sharedBackgroundVisibility(.hidden)
            }
        } else {
            base.toolbar {
                barContent()
            }
        }
    }
}

// MARK: - Sheet / Popover 呈现

extension View {
    @ViewBuilder
    func biliPresentationSizingFitted() -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            presentationSizing(.fitted)
        } else {
            self
        }
    }

    @ViewBuilder
    func biliPresentationSizingForm() -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            presentationSizing(.form)
        } else {
            self
        }
    }

    @ViewBuilder
    func biliPresentationCorner(_ radius: CGFloat) -> some View {
        if #available(iOS 16.4, macOS 13.3, *) {
            presentationCornerRadius(radius)
        } else {
            self
        }
    }

    @ViewBuilder
    func biliPresentationBackground<S: ShapeStyle>(_ style: S) -> some View {
        if #available(iOS 16.4, macOS 13.3, *) {
            presentationBackground(style)
        } else {
            self
        }
    }

    @ViewBuilder
    func biliPresentationCompactPopover() -> some View {
        if #available(iOS 16.4, macOS 13.3, *) {
            presentationCompactAdaptation(.popover)
        } else {
            self
        }
    }

    @ViewBuilder
    func biliMediumSheetDetent() -> some View {
        if #available(iOS 16.0, macOS 13.0, *) {
            presentationDetents([.medium, .large])
        } else {
            #if os(iOS)
            background(SheetDetentConfigurator())
            #else
            self
            #endif
        }
    }
}

#if os(iOS)
private struct SheetDetentConfigurator: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController {
        let vc = UIViewController()
        vc.view.backgroundColor = .clear
        return vc
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {
        DispatchQueue.main.async {
            guard let sheet = uiViewController.sheetPresentationController else { return }
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
            sheet.prefersScrollingExpandsWhenScrolledToEdge = true
        }
    }
}
#endif

// MARK: - 滚动与下拉刷新

struct BiliScrollGeometry {
    let contentOffset: CGPoint
    let contentSize: CGSize
    let containerSize: CGSize
    var contentInsets: EdgeInsets = EdgeInsets()

    /// 相对于内容顶部的真实滚动距离（已补偿导航栏/安全区顶部 inset）。
    var scrolledY: CGFloat {
        max(0, contentOffset.y + contentInsets.top)
    }

    /// 当前内容允许的最大滚动距离。
    var maxScrollY: CGFloat {
        max(0, contentSize.height + contentInsets.top + contentInsets.bottom - containerSize.height)
    }
}

extension View {
    @ViewBuilder
    func feedRefreshable(_ action: @escaping @Sendable () async -> Void) -> some View {
        if #available(iOS 16.0, macOS 13.0, *) {
            modifier(FeedRefreshableModifier(action: action))
        } else {
            self
        }
    }

    @ViewBuilder
    func biliHideScrollContentBackground() -> some View {
        if #available(iOS 16.0, macOS 13.0, *) {
            scrollContentBackground(.hidden)
        } else {
            self
        }
    }

    @ViewBuilder
    func biliHideScrollIndicators() -> some View {
        if #available(iOS 16.0, macOS 13.0, *) {
            scrollIndicators(.hidden)
        } else {
            #if os(iOS)
            background(ScrollViewInspector { sv in
                sv.showsVerticalScrollIndicator = false
                sv.showsHorizontalScrollIndicator = false
            })
            #else
            self
            #endif
        }
    }

    @ViewBuilder
    func biliScrollDismissesKeyboard() -> some View {
        if #available(iOS 16.0, macOS 13.0, *) {
            scrollDismissesKeyboard(.interactively)
        } else {
            #if os(iOS)
            background(ScrollViewInspector { sv in
                sv.keyboardDismissMode = .interactive
            })
            #else
            self
            #endif
        }
    }

    @ViewBuilder
    func biliScrollDisabled(_ disabled: Bool) -> some View {
        if #available(iOS 16.0, macOS 13.0, *) {
            scrollDisabled(disabled)
        } else {
            #if os(iOS)
            background(ScrollViewInspector { sv in
                sv.isScrollEnabled = !disabled
            })
            #else
            self
            #endif
        }
    }

    @ViewBuilder
    func biliOnScrollGeometry<T: Equatable>(
        of type: T.Type,
        transform: @escaping (BiliScrollGeometry) -> T,
        action: @escaping (T, T) -> Void
    ) -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            onScrollGeometryChange(for: T.self) { geometry in
                transform(BiliScrollGeometry(
                    contentOffset: geometry.contentOffset,
                    contentSize: geometry.contentSize,
                    containerSize: geometry.containerSize,
                    contentInsets: geometry.contentInsets
                ))
            } action: { old, new in
                action(old, new)
            }
        } else {
            #if os(iOS)
            background(ScrollGeometryObserver(transform: transform, action: action))
            #elseif os(macOS)
            background(MacScrollGeometryObserver(transform: transform, action: action))
            #else
            self
            #endif
        }
    }
}

#if os(iOS)
/// 精确定位与当前探针对应的 UIScrollView：
/// 1. 若探针位于 UIScrollView 内部，直接返回最近的父级 UIScrollView；
/// 2. 若探针挂在 ScrollView 的 `.background(...)` 上，按窗口坐标系几何匹配 + 相邻兄弟顺序查找。
private func findTargetScrollView(from view: UIView) -> UIScrollView? {
    func collectScrollViews(in root: UIView, depth: Int, into result: inout [UIScrollView]) {
        if let sv = root as? UIScrollView {
            result.append(sv)
            return
        }
        guard depth > 0 else { return }
        for sub in root.subviews {
            collectScrollViews(in: sub, depth: depth - 1, into: &result)
        }
    }

    var ancestor: UIView? = view.superview
    while let node = ancestor {
        if let sv = node as? UIScrollView { return sv }
        ancestor = node.superview
    }

    guard let window = view.window else { return nil }
    let probeRect = view.convert(view.bounds, to: window)
    let hasProbeSize = probeRect.width > 1 && probeRect.height > 1

    func matchesFrame(_ sv: UIScrollView) -> Bool {
        guard hasProbeSize else { return true }
        let svRect = sv.convert(sv.bounds, to: window)
        return abs(svRect.minX - probeRect.minX) <= 8
            && abs(svRect.minY - probeRect.minY) <= 8
            && abs(svRect.width - probeRect.width) <= 8
            && abs(svRect.height - probeRect.height) <= 8
    }

    var branch: UIView = view
    var current: UIView? = view.superview
    var levels = 0
    while let node = current, levels < 6 {
        let siblings = node.subviews
        if let idx = siblings.firstIndex(of: branch) {
            let orderedSiblings = Array(siblings[(idx + 1)...]) + Array(siblings[..<idx].reversed())
            var candidates: [UIScrollView] = []
            for sibling in orderedSiblings {
                collectScrollViews(in: sibling, depth: 5, into: &candidates)
            }
            if let exact = candidates.first(where: { matchesFrame($0) }) {
                return exact
            }
            if !hasProbeSize, let first = candidates.first {
                return first
            }
        }
        branch = node
        current = node.superview
        levels += 1
    }
    return nil
}

private struct ScrollViewInspector: UIViewRepresentable {
    let configure: (UIScrollView) -> Void

    func makeUIView(context: Context) -> ProbeView {
        let v = ProbeView()
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        v.onAttach = configure
        return v
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        uiView.onAttach = configure
        uiView.applyIfPossible()
    }

    final class ProbeView: UIView {
        var onAttach: ((UIScrollView) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            applyIfPossible()
            DispatchQueue.main.async { [weak self] in
                self?.applyIfPossible()
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            applyIfPossible()
        }

        func applyIfPossible() {
            guard window != nil, let sv = findTargetScrollView(from: self) else { return }
            onAttach?(sv)
        }
    }
}

@MainActor
private final class BiliRefreshState: ObservableObject {
    @Published var pullDistance: CGFloat = 0
    @Published var isArmed = false
    @Published var isRefreshing = false
}

/// 挂在 `ScrollView` **内部**的 0 高度桥接视图（移植自 BiliBIliLegacy）：
/// 通过 `superview` 链 100% 精确命中所属 `UIScrollView`，避免挂在外部猜兄弟节点，
/// 不使用 iOS 15 存在跳动问题的 `UIRefreshControl`，改为纯原生 `contentOffset` + 松手事件驱动。
private struct InnerScrollRefreshBridge: UIViewRepresentable {
    let state: BiliRefreshState
    let onRefresh: @Sendable () async -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(state: state, onRefresh: onRefresh)
    }

    func makeUIView(context: Context) -> AnchorView {
        let v = AnchorView()
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        v.coordinator = context.coordinator
        return v
    }

    func updateUIView(_ uiView: AnchorView, context: Context) {
        context.coordinator.onRefresh = onRefresh
        uiView.attachIfNeeded()
    }

    static func dismantleUIView(_ uiView: AnchorView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class AnchorView: UIView {
        weak var coordinator: Coordinator?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            attachIfNeeded()
            DispatchQueue.main.async { [weak self] in
                self?.attachIfNeeded()
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            attachIfNeeded()
        }

        func attachIfNeeded() {
            guard window != nil else { return }
            var cur: UIView? = superview
            while let node = cur {
                if let sv = node as? UIScrollView {
                    coordinator?.attach(to: sv)
                    return
                }
                cur = node.superview
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        let state: BiliRefreshState
        var onRefresh: @Sendable () async -> Void

        private weak var scrollView: UIScrollView?
        private var offsetObs: NSKeyValueObservation?
        private var lastPublishedPull: CGFloat = 0
        private var isArmedInternal = false
        private var isRefreshingInternal = false

        private static let refreshThreshold: CGFloat = 60

        init(state: BiliRefreshState, onRefresh: @escaping @Sendable () async -> Void) {
            self.state = state
            self.onRefresh = onRefresh
        }

        func attach(to sv: UIScrollView) {
            if !sv.alwaysBounceVertical {
                sv.alwaysBounceVertical = true
            }
            guard scrollView !== sv else { return }
            detach()
            scrollView = sv
            sv.panGestureRecognizer.addTarget(self, action: #selector(handlePan(_:)))
            offsetObs = sv.observe(\.contentOffset, options: [.new]) { [weak self] observed, _ in
                Task { @MainActor [weak self, weak observed] in
                    guard let self, let observed else { return }
                    self.handleScroll(observed)
                }
            }
        }

        func detach() {
            if let sv = scrollView {
                sv.panGestureRecognizer.removeTarget(self, action: #selector(handlePan(_:)))
            }
            scrollView = nil
            offsetObs?.invalidate()
            offsetObs = nil
        }

        @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
            guard gesture.state == .ended || gesture.state == .cancelled || gesture.state == .failed else { return }
            if isArmedInternal && !isRefreshingInternal {
                triggerRefresh()
            } else if lastPublishedPull > 0 && !isRefreshingInternal {
                lastPublishedPull = 0
                state.pullDistance = 0
                state.isArmed = false
            }
        }

        private func handleScroll(_ sv: UIScrollView) {
            let topInset = sv.adjustedContentInset.top
            let pull = max(0, -(sv.contentOffset.y + topInset))

            guard !isRefreshingInternal else { return }
            if pull > 0 {
                if sv.isDragging {
                    if abs(pull - lastPublishedPull) >= 2 {
                        lastPublishedPull = pull
                        state.pullDistance = pull
                    }
                    if pull >= Self.refreshThreshold && !isArmedInternal {
                        isArmedInternal = true
                        state.isArmed = true
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    } else if pull < Self.refreshThreshold - 8 && isArmedInternal {
                        isArmedInternal = false
                        state.isArmed = false
                    }
                } else if isArmedInternal {
                    triggerRefresh()
                } else if lastPublishedPull > 0 && pull < 4 {
                    lastPublishedPull = 0
                    state.pullDistance = 0
                }
            } else if lastPublishedPull > 0 || isArmedInternal {
                lastPublishedPull = 0
                isArmedInternal = false
                state.pullDistance = 0
                state.isArmed = false
            }
        }

        private func triggerRefresh() {
            guard !isRefreshingInternal else { return }
            isRefreshingInternal = true
            isArmedInternal = false
            lastPublishedPull = 0
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                state.isArmed = false
                state.pullDistance = 0
                state.isRefreshing = true
            }
            let run = onRefresh
            Task { @MainActor [weak self] in
                let worker = Task { await run() }
                await worker.value
                guard let self else { return }
                withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                    self.state.isRefreshing = false
                }
                self.isRefreshingInternal = false
            }
        }
    }
}

private struct ScrollGeometryObserver<T: Equatable>: UIViewRepresentable {
    let transform: (BiliScrollGeometry) -> T
    let action: (T, T) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(transform: transform, action: action)
    }

    func makeUIView(context: Context) -> ObserverView {
        let v = ObserverView()
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        v.coordinator = context.coordinator
        return v
    }

    func updateUIView(_ uiView: ObserverView, context: Context) {
        context.coordinator.transform = transform
        context.coordinator.action = action
        uiView.attachIfNeeded()
    }

    final class ObserverView: UIView {
        weak var coordinator: Coordinator?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            attachIfNeeded()
            DispatchQueue.main.async { [weak self] in
                self?.attachIfNeeded()
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            attachIfNeeded()
        }

        func attachIfNeeded() {
            guard window != nil, let sv = findTargetScrollView(from: self) else { return }
            coordinator?.observe(scrollView: sv)
        }
    }

    final class Coordinator: NSObject {
        var transform: (BiliScrollGeometry) -> T
        var action: (T, T) -> Void
        private weak var observedScrollView: UIScrollView?
        private var offsetObs: NSKeyValueObservation?
        private var sizeObs: NSKeyValueObservation?
        private var lastValue: T?

        init(transform: @escaping (BiliScrollGeometry) -> T, action: @escaping (T, T) -> Void) {
            self.transform = transform
            self.action = action
        }

        func observe(scrollView: UIScrollView) {
            guard observedScrollView !== scrollView else { return }
            observedScrollView = scrollView
            offsetObs = scrollView.observe(\.contentOffset, options: [.new]) { [weak self] sv, _ in
                self?.emit(from: sv)
            }
            sizeObs = scrollView.observe(\.contentSize, options: [.new]) { [weak self] sv, _ in
                self?.emit(from: sv)
            }
            emit(from: scrollView)
        }

        private func emit(from sv: UIScrollView) {
            let insets = EdgeInsets(
                top: sv.adjustedContentInset.top,
                leading: sv.adjustedContentInset.left,
                bottom: sv.adjustedContentInset.bottom,
                trailing: sv.adjustedContentInset.right
            )
            let geom = BiliScrollGeometry(
                contentOffset: sv.contentOffset,
                contentSize: sv.contentSize,
                containerSize: sv.bounds.size,
                contentInsets: insets
            )
            let newValue = transform(geom)
            if let oldValue = lastValue {
                guard oldValue != newValue else { return }
                lastValue = newValue
                DispatchQueue.main.async { [action] in
                    action(oldValue, newValue)
                }
            } else {
                lastValue = newValue
            }
        }

        deinit {
            offsetObs?.invalidate()
            sizeObs?.invalidate()
        }
    }
}
#elseif os(macOS)
/// macOS 13–14 原生滚动几何监听（替代 macOS 15+ `onScrollGeometryChange`），保证无限翻页正常触发。
private struct MacScrollGeometryObserver<T: Equatable>: NSViewRepresentable {
    let transform: (BiliScrollGeometry) -> T
    let action: (T, T) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(transform: transform, action: action)
    }

    func makeNSView(context: Context) -> ObserverView {
        let v = ObserverView()
        v.coordinator = context.coordinator
        return v
    }

    func updateNSView(_ nsView: ObserverView, context: Context) {
        context.coordinator.transform = transform
        context.coordinator.action = action
        nsView.attachIfNeeded()
    }

    final class ObserverView: NSView {
        weak var coordinator: Coordinator?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attachIfNeeded()
            DispatchQueue.main.async { [weak self] in
                self?.attachIfNeeded()
            }
        }

        override func layout() {
            super.layout()
            attachIfNeeded()
        }

        func attachIfNeeded() {
            guard window != nil, let sv = findTargetMacScrollView(from: self) else { return }
            coordinator?.observe(scrollView: sv)
        }
    }

    private static func findTargetMacScrollView(from view: NSView) -> NSScrollView? {
        func collectScrollViews(in root: NSView, depth: Int, into result: inout [NSScrollView]) {
            if let sv = root as? NSScrollView {
                result.append(sv)
                return
            }
            guard depth > 0 else { return }
            for sub in root.subviews {
                collectScrollViews(in: sub, depth: depth - 1, into: &result)
            }
        }
        if let enclosing = view.enclosingScrollView {
            return enclosing
        }
        let probeRect = view.convert(view.bounds, to: nil)
        let hasProbeSize = probeRect.width > 1 && probeRect.height > 1
        var branch: NSView = view
        var current: NSView? = view.superview
        var levels = 0
        while let node = current, levels < 6 {
            let siblings = node.subviews
            if let idx = siblings.firstIndex(of: branch) {
                let ordered = Array(siblings[(idx + 1)...]) + Array(siblings[..<idx].reversed())
                var candidates: [NSScrollView] = []
                for sibling in ordered {
                    collectScrollViews(in: sibling, depth: 5, into: &candidates)
                }
                if hasProbeSize, let exact = candidates.first(where: { sv in
                    let r = sv.convert(sv.bounds, to: nil)
                    return abs(r.minX - probeRect.minX) <= 8
                        && abs(r.minY - probeRect.minY) <= 8
                        && abs(r.width - probeRect.width) <= 8
                        && abs(r.height - probeRect.height) <= 8
                }) {
                    return exact
                }
                if let first = candidates.first {
                    return first
                }
            }
            branch = node
            current = node.superview
            levels += 1
        }
        return nil
    }

    final class Coordinator: NSObject {
        var transform: (BiliScrollGeometry) -> T
        var action: (T, T) -> Void
        private weak var observedScrollView: NSScrollView?
        private weak var observedDocumentView: NSView?
        private var observers: [NSObjectProtocol] = []
        private var lastValue: T?

        init(transform: @escaping (BiliScrollGeometry) -> T, action: @escaping (T, T) -> Void) {
            self.transform = transform
            self.action = action
        }

        func observe(scrollView: NSScrollView) {
            if observedScrollView === scrollView, observedDocumentView === scrollView.documentView {
                return
            }
            cleanup()
            observedScrollView = scrollView
            let clip = scrollView.contentView
            clip.postsBoundsChangedNotifications = true
            let center = NotificationCenter.default
            observers.append(
                center.addObserver(
                    forName: NSView.boundsDidChangeNotification,
                    object: clip,
                    queue: .main
                ) { [weak self] _ in
                    guard let self, let sv = self.observedScrollView else { return }
                    self.emit(from: sv)
                }
            )
            if let doc = scrollView.documentView {
                observedDocumentView = doc
                doc.postsFrameChangedNotifications = true
                observers.append(
                    center.addObserver(
                        forName: NSView.frameDidChangeNotification,
                        object: doc,
                        queue: .main
                    ) { [weak self] _ in
                        guard let self, let sv = self.observedScrollView else { return }
                        self.emit(from: sv)
                    }
                )
            }
            emit(from: scrollView)
        }

        private func emit(from sv: NSScrollView) {
            let docSize = sv.documentView?.bounds.size ?? .zero
            let insets = EdgeInsets(
                top: sv.contentInsets.top,
                leading: sv.contentInsets.left,
                bottom: sv.contentInsets.bottom,
                trailing: sv.contentInsets.right
            )
            let geom = BiliScrollGeometry(
                contentOffset: sv.contentView.bounds.origin,
                contentSize: docSize,
                containerSize: sv.contentView.bounds.size,
                contentInsets: insets
            )
            let newValue = transform(geom)
            if let oldValue = lastValue {
                guard oldValue != newValue else { return }
                lastValue = newValue
                DispatchQueue.main.async { [action] in
                    action(oldValue, newValue)
                }
            } else {
                lastValue = newValue
            }
        }

        private func cleanup() {
            let center = NotificationCenter.default
            for token in observers {
                center.removeObserver(token)
            }
            observers.removeAll()
        }

        deinit {
            cleanup()
        }
    }
}
#endif

// MARK: - 异步睡眠 / 播放器倍速 / 占位 / 分享

extension Task where Success == Never, Failure == Never {
    static func biliSleep(seconds: Double) async {
        let clamped = max(0, seconds)
        try? await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
    }

    static func biliSleep(milliseconds: Int) async {
        let clamped = max(0, milliseconds)
        try? await Task.sleep(nanoseconds: UInt64(clamped) * 1_000_000)
    }
}

#if os(iOS)
private var biliDefaultRateKey: UInt8 = 0
#endif

extension AVPlayer {
    var biliDefaultRate: Float {
        get {
            if #available(iOS 16.0, macOS 13.0, *) {
                return defaultRate
            }
            #if os(iOS)
            return (objc_getAssociatedObject(self, &biliDefaultRateKey) as? Float) ?? 1.0
            #else
            return rate
            #endif
        }
        set {
            if #available(iOS 16.0, macOS 13.0, *) {
                defaultRate = newValue
            } else {
                #if os(iOS)
                objc_setAssociatedObject(self, &biliDefaultRateKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                if rate > 0 {
                    rate = newValue
                }
                #else
                if rate > 0 {
                    rate = newValue
                }
                #endif
            }
        }
    }
}

struct BiliContentUnavailable: View {
    let title: String
    let systemImage: String
    let message: String?
    let actionTitle: String?
    let action: (() -> Void)?

    init(title: String,
         systemImage: String,
         message: String? = nil,
         actionTitle: String? = nil,
         action: (() -> Void)? = nil) {
        self.title = title
        self.systemImage = systemImage
        self.message = message
        self.actionTitle = actionTitle
        self.action = action
    }

    var body: some View {
        if #available(iOS 17.0, macOS 14.0, *) {
            ContentUnavailableView {
                Label(title, systemImage: systemImage)
            } description: {
                if let message, !message.isEmpty {
                    Text(message)
                }
            } actions: {
                if let actionTitle, let action {
                    Button(actionTitle, action: action)
                        .buttonStyle(.borderedProminent)
                }
            }
        } else {
            VStack(spacing: 12) {
                Image(systemName: systemImage)
                    .font(.system(size: 40, weight: .regular))
                    .foregroundStyle(.secondary)
                Text(title)
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                if let message, !message.isEmpty {
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 280)
                }
                if let actionTitle, let action {
                    Button(actionTitle, action: action)
                        .buttonStyle(.borderedProminent)
                        .padding(.top, 4)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

#if os(iOS)
/// 弹出 iOS 原生分享面板（iOS 15 替代 `ShareLink`）。
@MainActor
enum BiliSharePresenter {
    static func present(item: URL, title: String? = nil) {
        var items: [Any] = [item]
        if let title, !title.isEmpty {
            items.insert(title, at: 0)
        }
        let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
        guard let root = topViewController() else { return }
        if let popover = vc.popoverPresentationController {
            popover.sourceView = root.view
            popover.sourceRect = CGRect(x: root.view.bounds.midX, y: root.view.bounds.midY, width: 1, height: 1)
            popover.permittedArrowDirections = []
        }
        root.present(vc, animated: true)
    }

    static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let keyWindow = scenes.flatMap(\.windows).first(where: \.isKeyWindow)
            ?? scenes.flatMap(\.windows).first
        var top = keyWindow?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}
#endif

struct BiliCommentTextField: View {
    let placeholder: String
    @Binding var text: String

    var body: some View {
        if #available(iOS 16.0, macOS 13.0, *) {
            TextField(placeholder, text: $text, axis: .vertical)
                .lineLimit(1...4)
        } else {
            TextField(placeholder, text: $text)
        }
    }
}

struct BiliShareButton<Label: View>: View {
    let item: URL
    var title: String? = nil
    @ViewBuilder var label: () -> Label

    var body: some View {
        if #available(iOS 16.0, macOS 13.0, *) {
            ShareLink(item: item, subject: title.map { Text($0) }, label: label)
        } else {
            #if os(iOS)
            Button {
                BiliSharePresenter.present(item: item, title: title)
            } label: {
                label()
            }
            #else
            Button(action: {}, label: label)
            #endif
        }
    }
}

extension View {
    func biliShareButton(item: URL, title: String? = nil, @ViewBuilder label: @escaping () -> some View) -> some View {
        BiliShareButton(item: item, title: title, label: label)
    }
}

#if os(iOS)
// MARK: - 屏幕旋转（iOS 15 / 16+ 统一入口）

@MainActor
public enum BiliOrientation {
    public static func request(_ orientation: UIInterfaceOrientation, in scene: UIWindowScene? = nil) {
        let mask: UIInterfaceOrientationMask
        switch orientation {
        case .landscapeLeft: mask = .landscapeLeft
        case .landscapeRight: mask = .landscapeRight
        case .portraitUpsideDown: mask = .portraitUpsideDown
        default: mask = .portrait
        }

        if #available(iOS 16.0, *) {
            BiliSharePresenter.topViewController()?.setNeedsUpdateOfSupportedInterfaceOrientations()
            let targetScene = scene ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            targetScene?.requestGeometryUpdate(.iOS(interfaceOrientations: mask))
        } else {
            UIDevice.current.setValue(orientation.rawValue, forKey: "orientation")
            UIViewController.attemptRotationToDeviceOrientation()
        }
    }
}
#endif

/// 统一的可下拉刷新 `ScrollView`：
/// - iOS 16+ / macOS 13+：走系统原生 `ScrollView.refreshable`（保留 `feedRefreshable` 取消解耦与 macOS `⌘R`）；
/// - iOS 15：使用 `BiliBIliLegacy` 同款自建下拉刷新提示条 + `InnerScrollRefreshBridge`，彻底规避 iOS 15 `UIRefreshControl` 跳动。
struct BiliRefreshableScrollView<Content: View>: View {
    let onRefresh: @Sendable () async -> Void
    @ViewBuilder let content: () -> Content

    #if os(iOS)
    @StateObject private var refreshState = BiliRefreshState()
    #endif

    init(
        onRefresh: @escaping @Sendable () async -> Void,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.onRefresh = onRefresh
        self.content = content
    }

    var body: some View {
        #if os(iOS)
        if #available(iOS 16.0, *) {
            ScrollView {
                content()
            }
            .feedRefreshable(onRefresh)
        } else {
            ScrollView {
                VStack(spacing: 0) {
                    InnerScrollRefreshBridge(state: refreshState, onRefresh: onRefresh)
                        .frame(height: 0)

                    if refreshState.isRefreshing {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("正在刷新…")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .frame(height: 44)
                        .frame(maxWidth: .infinity)
                        .transition(.opacity)
                    } else if refreshState.pullDistance > 10 {
                        Color.clear
                            .frame(height: 0)
                            .overlay(alignment: .bottom) {
                                HStack(spacing: 6) {
                                    Image(systemName: "arrow.down")
                                        .font(.footnote.weight(.semibold))
                                        .rotationEffect(.degrees(refreshState.isArmed ? 180 : 0))
                                        .animation(.easeOut(duration: 0.16), value: refreshState.isArmed)
                                    Text(refreshState.isArmed ? "松开立即刷新" : "下拉刷新")
                                        .font(.footnote)
                                }
                                .foregroundStyle(.secondary)
                                .frame(height: 36)
                                .padding(.bottom, 6)
                                .opacity(min(1, Double((refreshState.pullDistance - 10) / 36)))
                            }
                    }

                    content()
                }
            }
        }
        #else
        ScrollView {
            content()
        }
        .feedRefreshable(onRefresh)
        #endif
    }
}

private struct FeedRefreshableModifier: ViewModifier {
    let action: @Sendable () async -> Void
    @Environment(\.isTabVisible) private var isTabVisible

    func body(content: Content) -> some View {
        content
            .refreshable {
                // 用非结构化 Task 解耦 SwiftUI `.refreshable` 的取消令牌：
                // 松手回弹、布局变化或滚动惯性瞬间，系统可能取消外层 refreshable 任务，
                // 若直接 await action() 会触发 APIClient 的 onCancel 中止 HTTP 请求导致静默失效。
                let task = Task {
                    await action()
                }
                await task.value
            }
            #if os(macOS)
            .onReceive(NotificationCenter.default.publisher(for: .biliRefreshCurrentPage)) { _ in
                guard isTabVisible else { return }
                Task { await action() }
            }
            #endif
    }
}
