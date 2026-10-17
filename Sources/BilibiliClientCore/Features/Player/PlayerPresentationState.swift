import Foundation

/// iOS 播放器当前是否正在全屏。
///
/// 全屏的做法是把播放视图从页面里搬到一个新的全屏容器去，页面于是可能被 SwiftUI
/// 报一次 `onDisappear`。但那**不是**"用户离开了播放页"：
///
/// - 照着 `onDisappear` 去 `player.stop()`，就会「一点全屏就自动暂停」；
/// - 顺带 `danmaku.reset()`，就会「弹幕立刻消失」；
/// - 播放器一被拆掉，退出全屏时也失去了可以平滑缩回去的落点。
///
/// 所以这里的状态必须由真正发起转场的那一方（`IOSPlayerViewController`）来写，
/// 而不是靠猜 `onDisappear` 的语义。
///
/// 只在事件里读写、不参与渲染，所以不需要做成 `ObservableObject`。
/// 也刻意**不加 `@MainActor`**：读写点在 UIKit 转场回调与 SwiftUI 生命周期里，
/// 加隔离会逼出 `assumeIsolated`（推论错误就崩）。这里所有读写都发生在主线程。
///
/// macOS 没有这个形态：它的全屏是窗口全屏，页面不会 `disappear`，因此这里恒为
/// `false`，调用点的行为与改动前完全一致。
final class PlayerPresentationState {
    static let shared = PlayerPresentationState()

    /// 播放器正在（或即将）呈现全屏
    private(set) var isFullscreen = false

    private init() {}

    func setFullscreen(_ value: Bool) {
        isFullscreen = value
    }
}
