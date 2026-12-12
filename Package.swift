// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "BilibiliClient",
    // macOS 是原有目标平台；iOS（iPhone / iPad）是新增平台，仅新增声明，
    // 不改变 macOS 侧的构建、产物与发布流程。
    //
    // iOS 部署目标下探到 15.0：新系统上继续走原生新 UI（液态玻璃、zoom 转场、
    // 顶栏共享背景…），旧系统由 `Support/Compat*.swift` 的兼容层逐项降级。
    // 分档说明见 `Sources/BilibiliClientCore/Support/Compatibility.swift` 顶部。
    platforms: [.macOS(.v26), .iOS(.v26)],
    // 显式声明产品。虽然 SwiftPM 会为每个 target 隐式生成同名产物，但 Xcode 的
    // 工程引用（`Xcode/BilibiliClient.xcodeproj` 里对 `BilibiliClientCore` 的依赖）
    // 必须能找到显式声明的 library product，否则报 "Missing package product"。
    // 对命令行 `swift build` 无影响。
    products: [
        .library(name: "BilibiliClientCore", targets: ["BilibiliClientCore"]),
        .executable(name: "BilibiliClient", targets: ["BilibiliClient"]),
        .executable(name: "BilibiliClientiOS", targets: ["BilibiliClientiOS"]),
    ],
    dependencies: [
        // 自动更新：EdDSA 签名校验的 appcast + 增量更新（仅 macOS target 使用，iOS 0 第三方依赖）
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.10.0"),
    ],
    targets: [
        // 共享层：100% 纯 Apple 原生系统框架，零第三方依赖。
        .target(
            name: "BilibiliClientCore",
            dependencies: [],
            path: "Sources/BilibiliClientCore"
        ),
        // macOS App（原有目标，产品名仍是 BilibiliClient，构建脚本无需改产物路径）：
        // 只放 App 入口与 Sparkle 自动更新，其余都在共享层。
        .executableTarget(
            name: "BilibiliClient",
            dependencies: [
                .target(name: "BilibiliClientCore"),
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            path: "Sources/BilibiliClient"
        ),
        // iOS App（iPhone / iPad）：只放 App 入口。**不能**依赖 Sparkle —— 它的
        // XCFramework 只有 macOS slice，在 iOS 上会让整个构建在规划阶段就失败。
        .executableTarget(
            name: "BilibiliClientiOS",
            dependencies: [
                .target(name: "BilibiliClientCore"),
            ],
            path: "Sources/BilibiliClientiOS"
        ),
    ],
    swiftLanguageModes: [.v5]
)
