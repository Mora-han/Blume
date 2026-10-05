import Foundation

/// 开屏遮罩用的图案（`assets/LaunchScreen.xcassets` 里的 `SplashPoster1~5`）。
///
/// 加图要三处同时改：catalog 里加 imageset、这里加 case、`iOSResources/Settings.bundle`
/// 里加 Values/Titles（步骤见 assets/LaunchScreen.README.md）。
enum SplashPoster: String, CaseIterable {
    case poster1, poster2, poster3, poster4, poster5

    /// 资源名（imageset 名）。
    var assetName: String {
        switch self {
        case .poster1: "SplashPoster1"
        case .poster2: "SplashPoster2"
        case .poster3: "SplashPoster3"
        case .poster4: "SplashPoster4"
        case .poster5: "SplashPoster5"
        }
    }

    /// 设置面板里的显示名（与 Root.plist 的 Titles 一致，改一边就要改另一边）。
    var displayName: String {
        switch self {
        case .poster1: "2233 款式一"
        case .poster2: "2233 款式二"
        case .poster3: "2233 款式三"
        case .poster4: "2233 款式四"
        case .poster5: "Slogan"
        }
    }
}

/// 设置项 `splashImage`（iOS 走系统「设置」里的本 App 面板，见 Settings.bundle）。
enum SplashSetting {
    /// Root.plist 里的 Key。
    static let key = "splashImage"
    /// Root.plist 里的 DefaultValue —— 两处必须一致，否则面板显示的和实际生效的会不一样。
    static let defaultValue = "random"
    static let randomValue = "random"
    static let offValue = "off"

    /// 设置值 → 本次冷启动实际要显示的那张；`off` 返回 nil（不显示遮罩）。
    ///
    /// 抽签放在这里、结果存进 `@State`，是为了**一次冷启动只抽一次**：SwiftUI 因场景
    /// 重建等原因再构造这个视图时，已经确定的图案不会被换掉（会话中途换图比不换更怪）。
    static func resolve(_ stored: String?) -> SplashPoster? {
        switch stored ?? defaultValue {
        case offValue: nil
        case randomValue: SplashPoster.allCases.randomElement()
        default: SplashPoster(rawValue: stored ?? "")
        }
    }
}
