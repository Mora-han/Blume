# 开屏遮罩：资源与替换方式

iOS 冷启动的开屏分两层，两层都用这里的资源，所以看上去是一次连续的「logo 淡出、内容浮上来」：

| 层 | 谁在显示 | 覆盖的时间段 | 配置点 |
| --- | --- | --- | --- |
| 系统启动屏 | iOS | 进程起到首帧之间（**静态、不可动、收不了**） | `UILaunchScreen`（`Xcode/Info.plist` + `scripts/build_ios_app.sh` 生成的 plist） |
| 应用内遮罩 | 本 App | 首帧起到首屏第一页有结果之间 | `Sources/BilibiliClientiOS/App/LaunchOverlay.swift` |

资源都在这份 catalog 里（`LaunchScreen.xcassets`），由 actool 与 App 图标同一趟编进 `Assets.car`：

- `LaunchBackground`（colorset）：开屏底色，白/黑两种外观，取值与首屏的系统背景色一致。
- `LaunchLogo`（imageset）：居中 logo，1x/2x/3x。

## 换 logo（你出图时）

**最省事的方式：给我一张母图，我来切 1x/2x/3x。**

母图规格：

- **PNG**，透明底（logo 画在透明背景上，不要自己铺白底/黑底，那会和深浅色外观打架）。
- **sRGB**、8 bit/通道。矢量源（PDF/SVG）更好，但 App 内遮罩与系统启动屏都走位图，矢量得先导出。
- **宽度 ≥ 420px**，长边 ≤ 3000px。420px 是 3x 那份的宽度（见下方尺寸表）。
- 建议同时提供深色外观的版本（logo 是深色时，在黑底上会看不见）；要么就用一种在深浅底上都成立的颜色。
- 单张控制在 300KB 以内：这份图在启动关键路径上要解码。

尺寸表（这张表就是 `LaunchLogo.imageset` 里三个文件的规格，改哪个都得一起改）：

| 文件 | 像素 | 显示宽度 |
| --- | --- | --- |
| `launch-logo.png` | 140 × 62 | 140pt（@1x） |
| `launch-logo@2x.png` | 280 × 125 | 140pt（@2x） |
| `launch-logo@3x.png` | 420 × 187 | 140pt（@3x） |

> **140pt 这个宽度写死在两个地方**：`LaunchOverlay.logoWidth` 与上面 @1x 那张图的像素宽度
> （系统启动屏按「像素 ÷ scale」铺，遮罩里是显式 `frame(width:)`）。两边不一致的话，
> 交接时会看到 logo 跳一下。要改宽度就两处一起改。
>
> 当前仓库里这版是**占位图**：由 `assets/Bilibiliclient.icon/Assets/bilibili.png`（200×89 的字标）
> 缩放出 1x、放大出 2x/3x，所以 2x/3x 上是插值放大的，会有点糊。等你的母图进来替换掉。

## 换成整块品牌色底（可选）

改 `LaunchBackground.colorset/Contents.json` 里两个 `components`（light/dark）即可，一处改完两层一起变。
不建议改成「整幅铺满的底图」：`UILaunchScreen` 的图是**按原尺寸居中、不拉伸**，要铺满得设
`UIImageRespectsSafeAreaInsets=false` 并按机型出多套图，容易在某个机型上露边。
