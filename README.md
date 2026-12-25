<div align="center">

<img src="docs/screenshots/app-icon.png" width="112" height="112" alt="Blume App Icon" />

# Blume · 彼光

**原生、克制、电影感的哔哩哔哩三端客户端**

为 **macOS**、**iPadOS** 与 **iOS** 而生 · 100% SwiftUI & AVFoundation 原生构建 · 共享核心架构

[![Version](https://img.shields.io/badge/version-2.0.0-FF6699?style=flat-square)](https://github.com/Mora-han/Blume/releases)
[![Platforms](https://img.shields.io/badge/platforms-macOS%20%7C%20iPadOS%20%7C%20iOS-111111?style=flat-square&logo=apple&logoColor=white)](#-安装指南)
[![Requirements](https://img.shields.io/badge/system-macOS%2026%2B%20%7C%20iOS%2026%2B-007AFF?style=flat-square)](#-系统要求)
[![Swift](https://img.shields.io/badge/Swift-Native%20SwiftUI-F05138?style=flat-square&logo=swift&logoColor=white)](#-架构与技术实现)
[![License](https://img.shields.io/badge/usage-Personal%20Study-6E7681?style=flat-square)](#-免责声明)

[功能亮点](#-核心功能) · [界面预览](#-界面预览) · [安装指南](#-安装指南) · [从源码构建](#-从源码构建) · [平台差异](#-三端差异与设计取舍) · [隐私与安全](#-隐私与安全)

</div>

---

## ✨ 设计理念

> *Blume — 源自电影镜头里的「辉光 / 光晕」，也留有一丝 B 站的印记；中文名「彼光」，取「彼端微光，映于屏幕」之意。*

**Blume · 彼光** 的核心理念很简单：**完全以最原生的液态玻璃体验打开 B 站**。

- **纯粹原生与液态玻璃** — 从顶栏、导航胶囊、播控条到弹层卡片，全面拥抱 iOS 26 / iPadOS 26 / macOS 26 原生液态玻璃材质与系统交互语言，每一处圆角、折射、悬停与转场都贴合 Apple 生态本色。
- **克制的界面，饱满的画面** — 信息流干净紧凑，播放器把画面还给视频本身；不该出现在画面上的按钮，绝不遮挡你正在看的内容。
- **工程洁癖级播放体验** — 自研本地回环 DASH 引擎、多节点对冲竞速、零拷贝双轨离线缓存、CoreText 无重影弹幕，一切只为「点开即播、拖动跟手、切全屏丝滑」。
- **隐私与安全当真** — 会话凭证从不发送给 CDN/PCDN 节点，敏感信息本地 `0o600` 隔离存储且排除云备份，Release 日志自动脱敏。

---

## 📸 界面预览

### iPhone · 液态玻璃与单手沉浸

<table>
  <tr>
    <td align="center" width="33%">
      <img src="docs/screenshots/iphone-home-light.png" alt="iPhone 首页浅色模式" />
      <br /><sub><b>首页推荐（浅色）</b> · 悬浮液态玻璃导航</sub>
    </td>
    <td align="center" width="33%">
      <img src="docs/screenshots/iphone-home-dark.png" alt="iPhone 首页深色模式" />
      <br /><sub><b>首页推荐（深色）</b> · 自适应高对比度</sub>
    </td>
    <td align="center" width="33%">
      <img src="docs/screenshots/iphone-player.png" alt="iPhone 视频播放页" />
      <br /><sub><b>沉浸播放页</b> · 实时弹幕 & 液态玻璃控制栏</sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="33%">
      <img src="docs/screenshots/iphone-zones.png" alt="iPhone 分区浏览" />
      <br /><sub><b>分区浏览</b> · 紧凑双列分类卡片</sub>
    </td>
    <td align="center" width="33%">
      <img src="docs/screenshots/iphone-settings.png" alt="iPhone 设置页" />
      <br /><sub><b>应用内设置</b> · 账户卡二级页，不挤占系统设置</sub>
    </td>
    <td align="center" width="33%">
      <br />
      <b>还有更多细节</b>
      <br /><br />
      <sub>动态无空洞瀑布流 · 离线双轨秒播<br />横滑跟手进度条 · 左亮度 / 右音量<br />长按画面 2× 快进 · 原生画中画<br />内置 H5 网页登录 & 扫码登录</sub>
    </td>
  </tr>
</table>

### iPad · 大屏效率与分栏观看

<table>
  <tr>
    <td align="center" width="50%">
      <img src="docs/screenshots/ipad-home.png" alt="iPad 首页四列网格" />
      <br /><sub><b>四列自适应推荐流（浅色）</b> · 支持设置滑块自由调节列数</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/screenshots/ipad-home-dark.png" alt="iPad 首页深色模式" />
      <br /><sub><b>四列自适应推荐流（深色）</b> · 顶部标签可一键切侧边栏</sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="50%">
      <img src="docs/screenshots/ipad-player.png" alt="iPad 分栏视频播放页" />
      <br /><sub><b>分栏播放页</b> · 左侧视频与信息，右侧评论图集 & 可拖动分隔条</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/screenshots/ipad-live.png" alt="iPad 直播广场" />
      <br /><sub><b>直播广场</b> · 四列实时直播卡片与在线热度</sub>
    </td>
  </tr>
</table>

### macOS · 桌面级影音体验

<table>
  <tr>
    <td align="center" width="50%">
      <img src="docs/screenshots/macos-home.png" alt="macOS 首页推荐" />
      <br /><sub><b>首页推荐（深色）</b> · 液态玻璃侧边栏 & 四列视频网格</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/screenshots/macos-player.png" alt="macOS 视频播放页" />
      <br /><sub><b>双栏播放页</b> · 原生 AVPlayerLayer、实时弹幕 & 图文评论</sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="50%">
      <img src="docs/screenshots/macos-dynamic.png" alt="macOS 动态瀑布流" />
      <br /><sub><b>动态瀑布流</b> · 无空洞多列排布，支持发布 / 转发 / 删除</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/screenshots/macos-live.png" alt="macOS 直播广场" />
      <br /><sub><b>直播广场</b> · 四列实时直播卡片与在线热度</sub>
    </td>
  </tr>
</table>

---

## 🚀 核心功能

### 🎬 播放与弹幕引擎
- **自研本地回环 DASH 引擎**：将音视频分片无感转为本地 HLS，配合 **主 / 备 CDN 对冲竞速（Hedged Request）** 与历史最快节点记忆，大幅提升起播与拖动速度。
- **纯原生 `AVPlayerLayer` 渲染**：macOS、iPadOS、iOS 三端统一零黑边缩放、原生 `AVPictureInPictureController` 画中画与 AirPlay。
- **高帧率无重影弹幕**：2-pass CoreText 位图渲染管线，进出全屏与画面同一 CA 事务严丝合缝缩放；支持不透明度、字号、显示区域、防重叠、滚动/顶/底分类与速度调节。
- **细节拉满的播控交互**：
  - 官方 PBP 高能进度条波形 + 视频章节分段刻度 + CC 外挂字幕（兼容嵌套/重叠字幕）
  - 移动端：按住画面横滑 1:1 预览进度（无回弹抖动）、左侧上下调亮度、右侧上下调音量、长按 2× 快进、后台音频续播、全屏锁屏
  - macOS：空格播放/暂停、`←/→` 快退快进、长按 `→` 2× 快进（失焦自动释放）、`Z/X/C` 倍速、`⌘D/⌘⇧D/⌘F` 菜单快捷键、独立分离窗口置顶与比例自适应、鼠标悬停预览与 OSD 提示

### ⏭️ 空降助手（Re:BilibiliSponsorBlock）
- 默认接入官方继任项目 **[Re:BilibiliSponsorBlock](https://github.com/BilibiliSponsorBlock/server_list)** 的多个实测可用主服与镜像节点，自动记忆最快可用节点。
- 进度条内嵌彩色片段标记，支持 **自动跳过 / 仅标记不跳 / 静音通过** 及全分类独立开关。
- 跳过后呈现独立 **一键回退** 提示卡（iOS 上即使手动收起控制栏仍可见可点），本场播放内不再重复跳过。

### 💾 极速离线缓存
- **双轨零拷贝直写**：默认 `video.mp4` + `audio.mp4` 分离落盘，通过 `AVMutableComposition` 秒开播放，省 50% 磁盘写入与 0 秒合流等待。
- **按需无损导出**：一键导出单个标准 `.mp4`（单飞防重），同时支持导出兼容 IINA / VLC / MPV / Infuse 的 **`.ass` 特效弹幕** 与 **`.srt` 字幕**。
- **断点续传与安全校验**：8s 断流看门狗自动切换备选 CDN；变更清晰度/编码/音质重新入队时自动清理旧分片防止拼接损坏；iOS 产物直通系统「文件」App。

### 📡 直播间
- 热门/推荐直播广场、多清晰度无缝切换与断流一键刷新。
- 原生 WebSocket 实时弹幕/礼物/进场/醒目留言（SC），支持 **8 MB 解压上限保护**、自动重连与聊天区隐藏进场消息。
- **观察者叶子隔离架构**：高热度房间高频刷屏不会触发整个直播间或播放器重算。

### 🧭 完整内容与社区生态
- **双源首页推荐**：支持 **网页端 / App 端** 推荐源切换，带防重复去重与刷新失败轻提示；**冷启动默认回到首页 → 推荐顶部**，热切换后台完整保留当前位置。
- **动态无空洞瀑布流**：增量 `O(delta)` 高度缓存，顶部关注 UP 主更新红点横向过滤条，支持 **发布文字动态、转发与删除**。
- **热门 / 分区 / 搜索**：多端点容错搜索（取消搜索绝不误触发风控冷却）、实时搜索建议、热搜榜、视频 / UP / 直播分类检索与筛选。
- **个人媒体库**：收藏夹、历史记录（自动续播 & 播放中定期上报）、稍后再看、关注列表、UP 主主页（宽屏/iPad 支持右侧评论区原位展开）。
- **互动与富文本**：点赞、投币、收藏、三连、发评论/回复、动态大表情与行内表情混排、时间戳空降跳转、BV 号站内直开、全屏可缩放图片灯箱（iOS 下滑关闭，macOS 放大平移 + 快捷键 + 异步保存）。

### 🎨 外观与个性化
- 浅色 / 深色 / 跟随系统主题切换。
- 卡片 / 列表显示模式；设置中提供 **视频卡片列数 & 动态列数滑块**（最左侧「自动」随屏幕自适应，亦可手动锁定多列，macOS 另支持 `⌘±` 快捷调节）。
- 原生悬停与触感反馈，尊重系统「减少动态效果」。
- 外部深链与 Apple Handoff：支持 `blume://`、`bilibiliclient://`、`bilibili://` 与 B 站网页链接直达视频 / 直播 / UP 主页。

---

## 💻 系统要求

| 平台 | 最低系统版本 | 备注 |
| :--- | :--- | :--- |
| **macOS** | **macOS 26.0+** | Apple Silicon (`arm64`)，支持菜单栏常驻与 Sparkle 自动更新 |
| **iPadOS** | **iPadOS 26.0+** | 支持全方向旋转、Split View / Stage Manager / 侧边栏切换 |
| **iOS** | **iOS 26.0+** | 支持后台音频播放、画中画与系统「文件」App 访问缓存 |

---

## 📦 安装指南

### macOS

1. 前往 [Releases](https://github.com/Mora-han/Blume/releases) 下载最新版 `Blume-<版本>.zip`。
2. 解压后将 `Blume.app` 拖入 `/Applications`（应用程序）文件夹。
3. **首次打开若被系统拦截**：前往 **系统设置 → 隐私与安全性 → 安全性**，找到 `Blume` 点击 **「仍要打开」**。
4. 内置 **Sparkle** 自动更新（EdDSA 签名校验），后续可在 **设置 → 检查更新** 一键升级。

### iPhone / iPad

1. 从同一个 [Releases](https://github.com/Mora-han/Blume/releases) 页面下载 `Blume-<版本>-unsigned.ipa`（或自行构建）。
2. 使用任意自签工具重签名后安装：
   - [AltStore](https://altstore.io) / [SideStore](https://sidestore.io)
   - [Sideloadly](https://sideloadly.io)
   - TrollStore / Xcode 真机调试
3. 免费 Apple ID 签名有效期为 7 天，到期重新续签覆盖安装即可（应用内数据与登录状态不会丢失，凭证存储在沙盒受保护文件中，不依赖易随重签失效的单一钥匙串策略）。

> **提示**：由于项目已更名为 **Blume**（Bundle ID 改为 `com.mora.Blume`），与旧版 `BilibiliClient` 可同时并存，首次启动需重新登录一次。

---

## 🛠️ 从源码构建

### 环境依赖
- macOS 26.0+ & Xcode 26 / Swift 工具链
- 可选：`brew install xcodegen`（仅修改 `project.yml` 后重新生成 Xcode 工程时需要）

### 命令行打包

```bash
# 克隆仓库
git clone https://github.com/Mora-han/Blume.git
cd Blume

# macOS 发布包（产出 dist/Blume.app 并自动打开）
./scripts/build_app.sh release

# iOS / iPadOS 模拟器调试包（产出 dist/ios/Blume.app）
./scripts/build_ios_app.sh --simulator debug

# iOS / iPadOS 真机未签 IPA（产出 dist/ios/Blume-unsigned.ipa）
./scripts/build_ios_app.sh release
```

> - `build_app.sh` 会按由内到外顺序签署 Sparkle 嵌套 XPC/Helper，并注入 URL Schemes 与更新源信息。
> - `build_ios_app.sh` 会自动内嵌 Swift 向后兼容库、编译 Icon Composer 图标与 LaunchScreen，并执行 `@rpath` 依赖自检。

### Xcode 真机调试

请直接打开 **`Blume.xcodeproj`**（**不要**直接打开 `Package.swift`，避免聚合 scheme 把 macOS 专属的 Sparkle 拉进 iOS 构建）：

1. 打开 `Blume.xcodeproj`，Scheme 选择 `BlumeIOS`。
2. 在 **Xcode → Settings → Accounts** 登录你的 Apple ID。
3. 选中目标 iPhone / iPad，点击 **Run** 即可。

如修改了 `project.yml`，请执行：

```bash
./scripts/gen_xcode_project.sh
```

---

## ⚖️ 三端差异与设计取舍

同一份 `BlumeCore` 驱动三个平台，只在系统交互惯例真正不同的地方做原生分支：

| 特性 | macOS | iPadOS | iOS |
| :--- | :--- | :--- | :--- |
| 顶层导航 | `NavigationSplitView` 侧边栏 | 顶部分段标签（可一键切侧边栏） | 底部悬浮液态玻璃标签栏 |
| 播放页布局 | 双栏自适应 + 可拖动分栏 | 双栏自适应 + 原位 UP 主页侧栏 | 竖屏页签 / 横屏全屏沉浸 |
| 离页观看 | 独立可置顶「分离窗口」 | 系统画中画（PiP） | 系统画中画（PiP） |
| 弹幕设置 | 控制栏原生下拉菜单 | 控制栏弹出卡片 | 控制栏弹出卡片 |
| 卡片列数滑块 | 视频 `0...8` · 动态 `0...6`（另支持 `⌘±`） | 视频 `0...8` · 动态 `0...6` | 视频 `0...5` · 动态 `0...4` |
| 菜单栏常驻 | 支持动态流 + 迷你播控条 + 下载角标 | — | — |
| 应用内更新 | Sparkle（EdDSA 签名） | 应用内检查提示 + 覆盖安装 IPA | 应用内检查提示 + 覆盖安装 IPA |
| 登录方式 | 扫码登录 | 扫码 / H5 网页登录 | 扫码 / H5 网页登录 |

---

## 🔒 隐私与安全

- **零 Cookie 外泄**：账号凭证（`SESSDATA` / `bili_jct` / `DedeUserID`）仅向 HTTPS 的 `bilibili.com` / `.bilibili.com` 接口发送；所有视频/音频 CDN 与 PCDN 节点及跨域重定向均剥离 `Cookie`。
- **本地凭证隔离存储**：主存储位于 `Library/Application Support/<BundleID>/session.json`（创建即 `0o600`、排除 iCloud/iTunes 备份、iOS `completeUntilFirstUserAuthentication` 硬件加密保护），钥匙串使用 `AfterFirstUnlockThisDeviceOnly` 作为加密副本，并带串行队列与代数防竞态。
- **H5 登录安全限制**：严格校验域名后缀与导航白名单，读取 `localStorage` 前验证 HTTPS 与目标域名。
- **安全解析与日志脱敏**：MP4/SIDX 二进制解析与直播弹幕解压具备溢出/死循环/8 MB 上限保护；离线下载校验单路径段与目录前缀防止路径穿越；Release 日志默认 `privacy: .private`。

---

## 🏗️ 架构与技术实现

```text
Sources/
├── BlumeCore/              # 三端共享核心（SwiftUI / AVFoundation / 网络 / 缓存 / 弹幕 / 直播 / 空降）
│   ├── App/                # 路由、顶栏、分段容器、菜单栏面板、自动更新协议
│   ├── Networking/         # APIClient、WBI 签名、设备指纹、凭证存储
│   ├── Session/            # 登录态与 Cookie 续期
│   ├── Features/           # Home / Dynamic / Search / VideoDetail / Player / Danmaku / Live / Sponsor / Download / Library / Comment / Profile / Settings
│   ├── UI/                 # 液态玻璃组件、富文本与表情、灯箱、骨架屏、图片缓存
│   └── Support/            # 滚动位置保留、深链、格式化、日志、平台兼容层
├── Blume/                  # macOS 入口与 Sparkle 控制器
└── BlumeiOS/               # iOS / iPadOS 入口
```

- 接口协议参考社区项目 [bilibili-API-collect](https://github.com/SocialSisterYi/bilibili-API-collect)
- 空降助手数据服务来自 [Re:BilibiliSponsorBlock / server_list](https://github.com/BilibiliSponsorBlock/server_list)
- 图标采用 Icon Composer + `actool` 编译原生分层 `Assets.car`

---

## 📄 免责声明

本项目仅供个人学习与技术交流使用，与哔哩哔哩（Bilibili）官方无任何关联。请遵守哔哩哔哩用户协议与当地法律法规，请勿滥用接口或将本项目用于任何商业用途。
