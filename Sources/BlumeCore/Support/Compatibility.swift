import AVFoundation
import SwiftUI

/// iOS 26 / macOS 26 原生 SwiftUI 统一便捷修饰符。
///
/// 随着双端统一到 macOS 26 / iOS 26，原先为 iOS 15–18 编写的 2,200+ 行兼容层、
/// UIKit 视图树遍历 Hack、KVO 滚动监听与私有 `_VariadicView` 已全部清退；
/// 这里只保留薄薄一层语义别名，让跨端调用保持简洁一致。

// MARK: - 动画

extension Animation {
    public static func biliSnappy(duration: Double) -> Animation {
        .snappy(duration: duration)
    }
}

// MARK: - onChange

extension View {
    public func biliOnChange<V: Equatable>(of value: V,
                                           initial: Bool = false,
                                           perform action: @escaping (V, V) -> Void) -> some View {
        onChange(of: value, initial: initial, action)
    }
}

// MARK: - 液态玻璃（iOS 26 / macOS 26 原生）

extension View {
    public func biliGlass<S: InsettableShape>(_ shape: S, interactive: Bool = false) -> some View {
        if interactive {
            return glassEffect(.regular.interactive(), in: shape)
        } else {
            return glassEffect(.regular, in: shape)
        }
    }

    /// 顶栏图标按钮的原生液态玻璃底。
    public func biliToolbarGlass<S: InsettableShape>(_ shape: S) -> some View {
        glassEffect(.regular.interactive(), in: shape)
    }
}

// MARK: - 顶栏

extension ToolbarItemPlacement {
    static var biliTrailing: ToolbarItemPlacement {
        #if os(iOS)
        .topBarTrailing
        #else
        .primaryAction
        #endif
    }

    static var biliLeading: ToolbarItemPlacement {
        #if os(iOS)
        .topBarLeading
        #else
        .navigation
        #endif
    }
}

struct BiliTopBarContent<T: ToolbarContent>: ViewModifier {
    @ViewBuilder var barContent: () -> T

    func body(content base: Content) -> some View {
        base.toolbar {
            barContent()
                .sharedBackgroundVisibility(.hidden)
        }
    }
}

// MARK: - Sheet / Popover 呈现

extension View {
    func biliPresentationSizingFitted() -> some View {
        presentationSizing(.fitted)
    }

    func biliPresentationCorner(_ radius: CGFloat) -> some View {
        presentationCornerRadius(radius)
    }

    func biliPresentationBackground<S: ShapeStyle>(_ style: S) -> some View {
        presentationBackground(style)
    }

    func biliPresentationCompactPopover() -> some View {
        presentationCompactAdaptation(.popover)
    }
}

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
    func feedRefreshable(_ action: @escaping @Sendable () async -> Void) -> some View {
        modifier(FeedRefreshableModifier(action: action))
    }

    func biliHideScrollIndicators() -> some View {
        scrollIndicators(.hidden)
    }

    func biliScrollDismissesKeyboard() -> some View {
        scrollDismissesKeyboard(.interactively)
    }

    func biliScrollDisabled(_ disabled: Bool) -> some View {
        scrollDisabled(disabled)
    }

    func biliOnScrollGeometry<T: Equatable>(
        of type: T.Type,
        transform: @escaping (BiliScrollGeometry) -> T,
        action: @escaping (T, T) -> Void
    ) -> some View {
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
    }
}

// MARK: - 异步睡眠 / 播放器倍速 / 占位 / 分享

extension Task where Success == Never, Failure == Never {
    static func biliSleep(seconds: Double) async {
        try? await Task.sleep(for: .seconds(seconds))
    }
}

extension AVPlayer {
    var biliDefaultRate: Float {
        get { defaultRate }
        set { defaultRate = newValue }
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
    }
}

extension View {
    func biliShareButton(item: URL, title: String? = nil, @ViewBuilder label: () -> some View) -> some View {
        ShareLink(item: item, subject: title.map { Text($0) }, label: label)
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
