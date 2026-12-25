import SwiftUI

/// 两端设置页共用的文案与绑定。
///
/// macOS 的 `SettingsView`（系统设置窗口）与 iOS 的 `IOSSettingsView`（应用内页面）
/// 排版形态各按平台惯例走，但**选项集合、默认值、提示文案、写入的键名**必须只有一份，
/// 否则两端会慢慢漂移。这里放的就是那份唯一实现。
enum SettingsShared {

    /// 「卡片一行两个」的存储键。
    ///
    /// 读取方是 `VideoFeedLayout`（卡片网格唯一出口），设置页只负责写；
    /// 两处共用这一个常量，避免键名写岔导致「开了没反应」。
    static let cardTwoColumnKey = "cardTwoColumns"

    /// 「卡片一行两个」的说明文案。
    ///
    /// 只在紧凑宽度（iPhone 竖屏）生效：iPad 与 Mac 的卡片本来就按窗口宽度
    /// 自动排 2~4 列，强行锁死两列会把宽屏的内容全挤到左半边。
    static let cardTwoColumnHint = "开启后卡片每行两个，一屏能看到更多视频。仅 iPhone 竖屏等紧凑宽度生效，iPad 与 Mac 仍按窗口宽度自动排布。"

    /// 「视频显示」分组的说明文案。
    ///
    /// 紧凑宽度（iPhone 竖屏）下两列列表会被运行时降级成单列，文案不能承诺双列。
    static func displayModeHint(compact: Bool) -> String {
        compact
            ? "卡片：首页式网格；列表：单列紧凑。双列列表在 iPhone 竖屏放不下内容，已隐藏。"
            : "卡片：首页式网格；列表：单列紧凑；两列列表：双列紧凑，全局所有视频列表同步切换。"
    }

    /// 单个空降分类的开关。分类集合以逗号分隔字符串存，这里做一层读写映射。
    static func sponsorCategoryBinding(_ category: SponsorCategory,
                                       storage: Binding<String>) -> Binding<Bool> {
        Binding(
            get: { SponsorPreferences.enabledCategories.contains(category) },
            set: { isOn in
                var enabled = SponsorPreferences.enabledCategories
                if isOn {
                    enabled.insert(category)
                } else {
                    enabled.remove(category)
                }
                storage.wrappedValue = SponsorPreferences.storageString(for: enabled)
            }
        )
    }

    /// 通知正在播放的页面按新设置重新筛片段（服务端结果有缓存，不额外发请求）。
    static func notifySponsorSettingsChanged() {
        NotificationCenter.default.post(name: .sponsorPreferencesDidChange, object: nil)
    }
}
