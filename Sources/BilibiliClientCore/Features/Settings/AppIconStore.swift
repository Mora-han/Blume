#if os(iOS)
import SwiftUI
import UIKit

/// App 图标样式（iOS 可在「设置」里切换）。
///
/// 走的是 Apple 官方的备用图标能力：`UIApplication.setAlternateIconName(_:completionHandler:)`
/// （iOS 10.3 起）。图标本体由 `assets/AppIcons.xcassets` 里的两个标准 **appiconset**
/// 提供（`Bilibiliclient` / `BilibiliclientLight`），actool 编成 `Assets.car` 的
/// 多尺寸 rendition，构建脚本再把同一套图以散图放进包根 —— 新旧两条系统管线
/// 都有东西可读。**不要**改用 Icon Composer 的 `.icon`：Xcode 27 会把它写成
/// 只有一张 1024 的新式 rendition，iOS 15/16 读不了，换图标会回 permErr（-54）。
public enum AppIconStyle: String, CaseIterable, Identifiable, Sendable {
    /// 主图标（包内默认，`alternateIconName = nil`）。
    case primary
    case light

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .primary: return "经典"
        case .light: return "浅色"
        }
    }

    /// 备用图标名：必须与 `Info.plist` 里 `CFBundleAlternateIcons` 的键一致
    /// （由 actool 的 `--alternate-app-icon` 写入）。
    /// 主图标在系统 API 里用 `nil` 表示，所以这里返回 nil。
    public var alternateName: String? {
        switch self {
        case .primary: return nil
        case .light: return "BilibiliclientLight"
        }
    }

    /// 设置页里的预览图（asset catalog 里的图片集，与图标本体同源）。
    public var previewImageName: String {
        switch self {
        case .primary: return "AppIconPrimary"
        case .light: return "AppIconLight"
        }
    }

    /// 当前生效的图标：以系统为准（`alternateIconName` 为 nil 即主图标），不自己记一份，
    /// 避免与系统状态不一致。
    public static var current: AppIconStyle {
        guard let name = UIApplication.shared.alternateIconName else { return .primary }
        return allCases.first { $0.alternateName == name } ?? .primary
    }
}

/// 图标切换。完全按官方用法：主线程调用系统 API，在 completion 里回到主线程同步状态。
@MainActor
public final class AppIconStore: ObservableObject {
    public static let shared = AppIconStore()

    /// 当前选中的图标样式。
    @Published public private(set) var style: AppIconStyle = .primary
    /// 切换失败时的提示（系统原样返回的错误，或本机不支持换图标）。
    @Published public var errorMessage: String?

    private init() {
        style = AppIconStyle.current
    }

    /// 从系统重新读一次当前图标（回到前台时对一下，避免与系统状态漂移）。
    public func refresh() {
        style = AppIconStyle.current
    }

    /// 本机是否支持运行时换图标（官方 API 的门槛：iOS 10.3+，且非扩展环境）。
    public var isSupported: Bool {
        UIApplication.shared.supportsAlternateIcons
    }

    /// 切换图标。
    ///
    /// 系统要求 `setAlternateIconName` 只在**用户主动**改图标时调用（它会弹一次系统提示），
    /// 所以这里不做任何自动/启动时的切换，只在设置页里由用户点选触发。
    public func select(_ style: AppIconStyle) {
        guard style != self.style else { return }
        guard isSupported else {
            errorMessage = "本设备不支持更换图标。"
            return
        }
        UIApplication.shared.setAlternateIconName(style.alternateName) { [weak self] error in
            // 回调来自任意队列：UI 状态一律回主线程改。
            Task { @MainActor in
                guard let self else { return }
                self.errorMessage = error?.localizedDescription
                self.style = error == nil ? style : AppIconStyle.current
                AppLog.app.info("换图标", metadata: [
                    "style": .string(style.rawValue),
                    "systemName": .string(UIApplication.shared.alternateIconName ?? "primary"),
                    "ok": .string(error == nil ? "1" : "0"),
                    "error": .string(error?.localizedDescription ?? "none"),
                ])
            }
        }
    }

    /// `-setIcon <primary|light>`：启动后台切换图标（截图/自动化验证用）。
    ///
    /// 走的是与设置页点选**完全相同**的 `select(_:)`，不另开一条捷径；
    /// 正常情况下不带这个参数，行为零影响。
    public func runLaunchProbeIfNeeded() async {
        let args = ProcessInfo.processInfo.arguments
        guard let idx = args.firstIndex(of: "-setIcon"), idx + 1 < args.count,
              let style = AppIconStyle(rawValue: args[idx + 1]) else { return }
        // 等首帧与窗口就绪：此时才有 UIApplication 的呈现上下文可弹系统提示。
        try? await Task.sleep(nanoseconds: 800_000_000)
        select(style)
    }
}
#endif
