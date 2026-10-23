#if os(iOS)
import SwiftUI
import UIKit

/// App 图标样式（iOS 可在「设置」里切换）。
///
/// 两份图标共用同一套素材（`assets/Bilibiliclient.icon` 与
/// `assets/BilibiliclientLight.icon`），经由 `actool` 编成主图标与备用图标：
/// 主图标随包内 `Assets.car` 生效，备用图标由系统按名字（`CFBundleAlternateIcons`）
/// 在运行时替换——这就是 iOS 官方的换图标能力（`UIApplication.setAlternateIconName`，
/// iOS 10.3 起），不依赖任何私有手段，桌面图标由**系统**负责重绘与缓存。
///
/// 两者视觉差别：主图标是粉色渐变底 + 白色 logo，浅色版是浅底 + 粉色 logo。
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
    /// （由构建脚本用 actool 的 `--alternate-app-icon` 写入）。
    /// 主图标在系统 API 里用 `nil` 表示，所以这里返回 nil。
    var alternateName: String? {
        switch self {
        case .primary: return nil
        case .light: return "BilibiliclientLight"
        }
    }

    /// 设置页里的预览图（asset catalog 里的图片集，由构建脚本从同一份 .icon 渲染而来）。
    var previewImageName: String {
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

/// 包内图标资源自检。
///
/// iOS 15 / 16 换图标走旧管线：按 `CFBundleIconFiles` 里的**基名 + 设备倍率**
/// 去包根找散图（`<基名>@2x.png` / `@3x.png` / `@2x~ipad.png`），缺一个就整体失败，
/// 而系统只回一句 permErr（-54），不说是哪个文件。这里把同一套规则复刻一遍，
/// 让失败原因当场可读。
enum BundleIconAudit {
    /// 当前设备族对应的 Info.plist 键。
    private static var iconsKey: String {
        UIDevice.current.userInterfaceIdiom == .pad ? "CFBundleIcons~ipad" : "CFBundleIcons"
    }

    /// 这套样式在 plist 里的条目（主图标取 `CFBundlePrimaryIcon`，备用取同名键）。
    private static func entry(for style: AppIconStyle) -> [String: Any]? {
        guard let icons = Bundle.main.object(forInfoDictionaryKey: iconsKey) as? [String: Any] else {
            return nil
        }
        guard let name = style.alternateName else {
            return icons["CFBundlePrimaryIcon"] as? [String: Any]
        }
        let alternates = icons["CFBundleAlternateIcons"] as? [String: Any]
        return alternates?[name] as? [String: Any]
    }

    /// 该样式缺失的资源；空数组表示系统该找的文件都在。
    static func missingPieces(style: AppIconStyle) -> [String] {
        guard let entry = entry(for: style) else {
            return ["\(iconsKey) 里没有 \(style.label) 的条目"]
        }
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        guard let bases = entry["CFBundleIconFiles"] as? [String], !bases.isEmpty else {
            return ["\(style.label) 缺 CFBundleIconFiles（iOS 15/16 只认这份清单）"]
        }
        var gaps: [String] = []
        for base in bases {
            // 与系统同样的找法：满足任意一个倍率即可；iPad 还要求 ~ipad 变体。
            var candidates = ["\(base)@2x.png", "\(base)@3x.png", "\(base).png"]
            if isPad { candidates.insert("\(base)@2x~ipad.png", at: 0) }
            let found = candidates.contains { resourceExists($0) }
            if !found { gaps.append("缺 \(base) 散图") }
        }
        return gaps
    }

    private static func resourceExists(_ filename: String) -> Bool {
        let url = Bundle.main.bundleURL.appendingPathComponent(filename)
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// 一行可进日志的现状：清单有几项、缺几项。
    static func describe(style: AppIconStyle) -> String {
        let gaps = missingPieces(style: style)
        return gaps.isEmpty ? "清单完整" : gaps.joined(separator: ",")
    }
}

/// 图标切换。用 iOS 官方的 `setAlternateIconName` 完成，其余交给系统。
@MainActor
public final class AppIconStore: ObservableObject {
    public static let shared = AppIconStore()

    /// 当前选中的图标样式。
    @Published public private(set) var style: AppIconStyle = .primary
    /// 切换失败时的提示（系统返回的错误，或是本机不支持换图标）。
    @Published public var errorMessage: String?

    private init() {
        style = AppIconStyle.current
    }

    /// 从系统重新读一次当前图标（回到前台时对一下，避免与系统状态漂移）。
    public func refresh() {
        style = AppIconStyle.current
    }

    /// 本机是否支持运行时换图标（官方 API 的门槛，iOS 10.3+ 且非扩展环境）。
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
            // 回调在任意后台队列：UI 状态必须在主队列改。
            Task { @MainActor in
                guard let self else { return }
                if let error {
                    self.errorMessage = Self.diagnose(error, style: style)
                } else {
                    self.errorMessage = nil
                    self.style = style
                }
                AppLog.app.info("换图标", metadata: [
                    "style": .string(style.rawValue),
                    "systemName": .string(UIApplication.shared.alternateIconName ?? "primary"),
                    "ok": .string(error == nil ? "1" : "0"),
                    "detail": .string(BundleIconAudit.describe(style: style)),
                ])
            }
        }
    }

    /// 把系统的错误翻译成能直接拿去排查的话。
    ///
    /// iOS 15 换图标失败只会给一句「未能完成操作（OSStatus 错误 -54）」（permErr），
    /// 它本身不含任何线索：真正的意思是「按 `CFBundleIconFiles` 的基名去包根找散图，
    /// 没找到」。所以失败时顺手把包里的图标清单核一遍，把缺口写进提示，
    /// 免得又要连 Mac 抓日志才知道是哪个文件缺了。
    private static func diagnose(_ error: Error, style: AppIconStyle) -> String {
        let nsError = error as NSError
        var text = nsError.localizedDescription
        if nsError.domain == NSOSStatusErrorDomain {
            text += "（OSStatus \(nsError.code)）"
        }
        let gaps = BundleIconAudit.missingPieces(style: style)
        if gaps.isEmpty { return text }
        return text + "\n图标资源不全：" + gaps.joined(separator: "；")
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
