# Blume · 彼光 2.0.1

修复 macOS 26/27 与 iOS 26/27 上 UI 误退回旧版兼容外观的问题，并正式支持跨版本同包自动适配。

## 重点更新
- **修复新系统误回退旧 UI**：定位并修复 Swift 6.4 默认 `swiftbuild` 后端将 Mach-O `LC_BUILD_VERSION.sdk` 错写成最低部署版本（`13.0` / `15.0`）的问题，现于 `scripts/build_app.sh` 与 `scripts/build_ios_app.sh` 动态读取实际 SDK 版本并通过 `-Xlinker -platform_version` 写入，同时加入构建期 `otool -l` 校验。
- **跨版本自动适配（macOS 13.0+ / iOS & iPadOS 15.0+）**：同一个安装包按运行系统自动启用对应世代原生 UI 控件——macOS 26/27 与 iOS 26/27 完整启用 Liquid Glass 新外观，macOS 14–15 / iOS 16–18 与 macOS 13 / iOS 15 按 `#available` 自动降级至对应原生控件与材质。
- **兼容层完善**：补齐低版本导航、滚动监听、搜索栏、刷新桥接、窗口/设置入口及工具栏等适配实现（涉及 `Compatibility.swift`、`CompatNavigation.swift`、`RootView.swift` 等模块）。
- **macOS 与 iOS 双端同步打包**：macOS `Blume-2.0.1.zip`（`minos=13.0 / sdk=26.5`，Sparkle 自动更新）与 iOS `Blume-2.0.1-unsigned.ipa`（`minos=15.0 / sdk=27.0`）同步发布。
