# Hero（内置副本）

- 上游：https://github.com/HeroTransitions/Hero ，版本 1.6.4（`Hero.podspec` / CHANGELOG 1.6.4）。
- 许可：MIT，见同目录 `LICENSE`。
- 用途：图文动态卡片 → 详情页的 App Store Today 式转场（iOS 15 起可用，不依赖 iOS 18
  的 `navigationTransition(.zoom)`）。只在 `#if os(iOS)` 的代码里被引用。

## 为什么是「内置副本」而不是 SwiftPM 依赖

本仓库的 `BilibiliClientCore` 同时构建 macOS 与 iOS。Hero 的 `Package.swift` 只声明
iOS / tvOS，SwiftPM 不支持「按平台条件依赖」，直接依赖会让 macOS 构建失败。

所以这里把 `Sources/` 原样拷进来，作为同包内的独立 target `Hero`：

- 每个源文件都被 `#if canImport(UIKit)` 包住（原生未包住的 16 个文件是本次补的），
  macOS 上整个模块编译成空模块，链接不受影响；
- target 用 Swift 5 语言模式构建（`swiftLanguageMode(.v5)`），上游代码没有按 Swift 6
  的严格并发改写过。

## 改动记录

- 2026-10-25：拷入 1.6.4 全部 `Sources/`；给未加 `canImport(UIKit)` 的 16 个文件补上
  平台守卫，其余零改动。升级上游时重新拷贝本目录、补守卫即可。
