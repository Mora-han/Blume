# Bilibili Client

一个原生哔哩哔哩客户端，使用 SwiftUI 构建，同时面向 **macOS 与 iPadOS / iOS**：
业务代码共享一份（`BilibiliClientCore`），只在真正跨不过去的平台能力处做分支。

> 当前版本：**1.12.5** · 最低系统要求：**macOS 26.0** 或 **iOS / iPadOS 15.0**

## 功能

- 扫码登录，登录状态安全保存在 macOS 钥匙串中
- 首页推荐、热门、分区、关注动态、搜索
- 收藏夹、历史记录、稍后再看
- 系统原生全屏播放与弹幕显示
- 视频/直播默认就是页面里的普通播放组件，滚动、缩放随页面自然变化；点“分离窗口”才按需创建独立窗口并把同一播放组件搬进去，关闭窗口即收回页面
- 播放画面与全屏沿用系统 `AVPlayerView`，播放控件改为自绘的液态玻璃圆角矩形控制栏：顶部一整排调进度，下面一排放播放、倍速、弹幕开关、弹幕设置、清晰度、画中画、全屏，鼠标移动时浮现、播放中闲置片刻自动收起，深浅外观随系统自适应，画面其余区域完全干净
- 全屏一律交给系统：控制栏上的全屏按钮（或双击画面）走 AVKit 原生全屏，画面从当前位置平滑放大铺满屏幕、退出缩回原位，弹幕全程跟随；控制栏在全屏里同样可用
- 分离窗口保留标准标题栏，绿色按钮与 Esc 都能进出全屏（悬停屏幕顶部即可呼出标题栏与绿键），不再出现“进了全屏出不来”
- 画面上不放多余按钮：观看人数、弹幕设置、分离窗口统一收在视频下方那一行（与清晰度切换同排）；直播的控制栏自动变体为无时间轴的简洁版
- 清晰度切换与投币、分享一样使用液态玻璃小卡片弹层，风格统一
- 进出全屏时弹幕与画面严丝合缝：缩放跟随就发生在系统重新布局播放器的那一拍里（与画面同一次 CA 事务），不做任何“追赶画面”的近似动画，因此既不抖动也不滞后；滚动/顶部与底部弹幕分别绕画面顶边、底边缩放，配合后台预热的目标尺寸位图与一帧原子重建，全程没有瞬移、闪断，文字始终清晰
- 顶部菜单栏整体汉化，并新增“播放”菜单：进入视频播放页后可直接开关弹幕、分离/吸附窗口、进出视频全屏（⌘D / ⌘⇧D / ⌘F）
- 弹幕挂在画面之上、控制栏之下，互不遮挡；空格播放/暂停、←→ 快退快进、长按 → 2 倍速等页面快捷键照旧可用
- 直播入口与直播间（热门/推荐列表、实时弹幕区）
- 点赞、投币、收藏、稍后再看、分享
- 评论、回复、UP 主主页、关注与取消关注
- 菜单栏模式常驻展示用户关注动态
- 浅色/深色/跟随系统、卡片/列表显示模式
- 原生悬停动画，支持系统“减少动态效果”

## 安装

### macOS

从 [Releases](https://github.com/Mora-han/BilibiliClient/releases) 下载 `BilibiliClient-<版本>.zip`，解压后将 App 移动到“应用程序”文件夹。

已经在用旧版本的话不用手动下载：App 内置 Sparkle 自动更新，设置页里也有「检查更新」入口。

首次使用需要自行扫码登录。登录信息仅保存在当前 Mac 的本地钥匙串中，不会随安装包分享。

### iPhone / iPad

从同一个 Releases 页面下载 `BilibiliClient-<版本>-unsigned.ipa`。

- 要求 **iOS / iPadOS 15.0** 及以上，同时支持 iPhone 与 iPad
- 这是**未签名包**，系统不会直接安装，需要用自签工具（[AltStore](https://altstore.io)、[Sideloadly](https://sideloadly.io)、TrollStore 或 Xcode）以你自己的 Apple ID 重签名后再装
- 免费 Apple ID 的签名 7 天后过期，到期重新签一次即可，数据不会丢
- iOS 版**没有应用内自动更新**（不支持 Sparkle），升级要重新下载 IPA 覆盖安装
- 功能与 macOS 版一致，播放器、导航等平台差异见下方「平台差异」

### 关于旧系统（iOS 15 ~ 17）

同一份产物在**新系统上保留全部原生新特性**，在旧系统上自动切换到等价实现，功能不缺：

| 能力 | iOS 26（新档） | iOS 15 ~ 17（旧档） |
| --- | --- | --- |
| 液态玻璃材质 | 系统 `glassEffect` | `.ultraThinMaterial` + 细描边 |
| 卡片 → 详情页转场 | App Store 式 zoom 放大 | 系统默认横向 push |
| 顶栏分段胶囊 / 头像玻璃 | 真液态玻璃 + 系统按压缩放 | 半透明底 + 灰色按下态 |
| 标签栏 | 新 `Tab` 语法，iPad 可切侧边栏 | 经典底部分页栏 |
| 空/错误占位 | `ContentUnavailableView` | 同版式自绘 |
| 分享 | `ShareLink` | `UIActivityViewController` |
| 滚动几何驱动的自动翻页 | 原生 `onScrollGeometryChange` | 观察 `UIScrollView` 的同义实现 |

### 打包时的一条硬性约束：Swift 兼容库必须内嵌

用 Xcode 27 的 toolchain 编出来的产物会带一条**强依赖** `@rpath/libswiftCompatibilitySpan.dylib`
（来自 `swift-collections` 里 `Deque` 用到的 `OutputSpan` 符号）。iOS 15 / 16 / 17 的系统里
**没有**这个库，它只存在于 Xcode 的 toolchain 目录——dyld 找不到就直接杀进程，表现为
「点图标瞬间闪退、一条日志都不留」。

`swift build` 不像 Xcode 那样自动拷这类库进包，所以 `scripts/build_ios_app.sh` 会：
读出产物所有的 `@rpath` 依赖 → 从 toolchain 拷进 `Frameworks/` → 补
`@executable_path/Frameworks` 这条 rpath（必须在签名之前，否则签名失效）→ 删掉指向本机
Xcode 的绝对路径 rpath → **构建期自检**，任何「系统里没有的强依赖」直接让构建失败。

全部降级集中在一处：`Sources/BilibiliClientCore/Support/Compatibility.swift` 与
`CompatNavigation.swift`。想在新系统上预览旧档观感，启动时加 `-legacyUI 1` 即可。

### **如果提示被系统拦截，打开系统设置，隐私与安全性，找到“安全性”，找到 BilibiliClient，点 “仍要打开”**

## 从源码运行

要求 macOS 26.0+ / iOS 15.0+、Xcode 26 或匹配版本的 Swift 工具链。

```bash
# macOS
swift run
./scripts/build_app.sh release

# iOS / iPadOS（模拟器加 --simulator；默认产出未签名 IPA）
./scripts/build_ios_app.sh --simulator debug
./scripts/build_ios_app.sh release
```

macOS 构建产物位于 `dist/`，iOS 产物位于 `dist/ios/`。

图标素材（`assets/*.icon`）改动后跑一次：

```bash
./scripts/gen_ios_appicons.sh
```

它以 `assets/*.icon/Assets/` 里的图层为素材，**自己合成**平铺 PNG，产出：

- `assets/AppIcons.xcassets`：两个标准 appiconset，各 18 个尺寸，无 alpha。
- `assets/AppIconFiles`：包根散图（iOS 15 的旧管线按名字找）。

两者都受版本控制。**App 图标绝对不要用 Icon Composer 的 `.icon`**：icon.json 里带着
`glass`、`shadow`（0.5）、`translucency`（0.3）、`fill: system-light`，actool 会把这些
效果和圆角遮罩一起烘进像素——那是 iOS 26 的渲染管线，iOS 15/16 拿到就判图标无效，
`setAlternateIconName` 回 permErr（OSStatus -54）。经典做法是交给系统一张平铺 PNG，
圆角由桌面去切。`build_ios_app.sh` 与 Xcode 的 post-build 阶段都会自动补齐散图与
`CFBundleIconFiles`，产物落地前有自检兜底。

### 在 Xcode 里连真机调试

**请打开 `BilibiliClient.xcodeproj`，不要直接打开 `Package.swift`。**

包工程有两个坑，都来自「SwiftPM 的 `.executableTarget` 在真机平台只产出裸可执行文件、
不产 `.app` bundle」这一点：

1. 直接开 `Package.swift` 时默认选中的是 `BilibiliClient-Package`（聚合 scheme，构建
   所有 target）。它会尝试为 iOS 构建 macOS 专属的 `BilibiliClient`，从而把
   **Sparkle**（其 XCFramework 没有 iOS slice）拉进来，报
   `no library for this platform was found in ... Sparkle.xcframework`。
2. 就算换对 scheme，SwiftPM 也不产 `.app`，Xcode 没有可签名的对象，真机安装报
   **`The executable is not codesigned`**。`build_ios_app.sh` 是手工拼 bundle 再
   ad-hoc 签名，只够模拟器用。

`BilibiliClient.xcodeproj` 只含一个 iOS App target，引用现有源码（不复制），并且
**只依赖 `BilibiliClientCore` 这一个 product**，所以 Sparkle 根本不会进入 iOS 构建。
打开它 → scheme 选 `BilibiliClientIOS` → 选你的 iPad → Run 即可。

首次需要在 **Xcode ▸ Settings ▸ Accounts** 登录 Apple ID，自动签名才能签发
provisioning profile（只装了证书、没登录账号时会报 `No Account for Team`）。

工程由 `project.yml` 描述，改完跑：

```bash
./scripts/gen_xcode_project.sh     # 需要 brew install xcodegen
```

它会从 `version.txt` 注入版本号，避免和命令行打包的版本漂移。生成的
`BilibiliClient.xcodeproj` 也提交进仓库，因此不装 xcodegen 也能直接打开。
`build_app.sh` / `build_ios_app.sh` 走的是 `swift build`，与本工程完全无关。

## 平台差异

同一份业务代码跑在两个平台上，凡是「系统本来就长不一样」的地方按各平台惯例走；
真正的功能取舍只有下面这几条，都是明确决定过的：

| | macOS | iPadOS / iOS |
| --- | --- | --- |
| 播放器 | `AVPlayerView` + 自绘液态玻璃控制栏 | 自建播放器：`AVPlayerLayer` + 自绘控制栏（进度/倍速/画质/弹幕/画中画/AirPlay/全屏 + 栏内面板），全屏与投屏为自建 |
| 弹幕设置 | 控制栏弹出卡片 | 控制栏内横向面板（页内窄画面也放得下） |
| 把画面带离页面 | 「分离窗口」独立窗口 | 系统**画中画** |
| 导航 | `NavigationSplitView` 侧边栏 | iPhone 底部标签栏；iPad 顶部标签栏可一键切侧边栏（Apple Music 式） |
| 设置入口 | 菜单「设置…」/ ⌘, | 点右上角头像弹出账户卡，卡内「设置」是这张卡里的二级页（**不再放进系统「设置」**）。iPad 上是屏幕正中、可上下拖动的卡片；iPhone 上是从底部滑入的 sheet |
| App 图标 | 随包固定 | 设置里可切换**经典 / 浅色**两款（系统官方换图标能力，桌面图标由系统重绘） |
| 登录 | 扫二维码 | 保留二维码；iPhone 上额外提示「请用另一台设备扫码」 |
| 自动更新 | Sparkle，设置里有更新入口 | 无（不做应用内更新入口） |
| 关闭窗口行为 | 菜单栏常驻 / 询问 / 完全退出 | 无此项（iOS 没有窗口与菜单栏概念） |

其余一切（首页/热门/分区/直播/动态/搜索/收藏/历史/稍后再看、弹幕、评论、UP 主、投币点赞等）两个平台完全一致。

## 技术实现

- SwiftUI、AVFoundation / AVKit 与各平台原生窗口/播放行为
- 本地 HTTP 代理将部分 DASH 分片转换为 HLS
- Bilibili Web REST API 与 WBI 签名（`w_rid` / `wts`）
- macOS Keychain Cookie（iOS 用 Keychain 同一套）、URLCache 图片缓存和 SwiftUI Lazy 容器
- Icon Composer + `actool` 编译原生 `Assets.car`

接口实现参考 [bilibili-API-collect](https://github.com/SocialSisterYi/bilibili-API-collect)。

## 未来功能

- 发送弹幕，评论
- 很多还没想到的功能
- ...

## 免责声明

本项目仅用于个人学习与研究。请遵守 Bilibili 用户协议和相关法律法规，不要滥用接口或用于未经授权的商业用途。
