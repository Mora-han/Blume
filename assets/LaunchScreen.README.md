# 开屏遮罩：资源、设置项与换图步骤

iOS 冷启动的开屏分两层，**底色共用一份资源，图案只出现在应用内那层**：

| 层 | 谁在显示 | 覆盖的时间段 | 配置点 |
| --- | --- | --- | --- |
| 系统启动屏 | iOS | 进程起到首帧之间（**静态、不可动、收不了**） | `UILaunchScreen`（`Xcode/Info.plist` + `scripts/build_ios_app.sh` 生成的 plist） |
| 应用内遮罩 | 本 App | 首帧起到首屏第一页有结果之间 | `Sources/BilibiliClientiOS/App/LaunchOverlay.swift` |

系统启动屏**只给底色、不给图**：它是编译期定死的静态图，而图案可以在设置里指定某一张或全部随机，
静态图跟不上（硬放一张的话，随机模式下会在两层交接的那一瞬间看到换图）。所以图案统一由遮罩层
负责，底色两层都取 `assets/LaunchScreen.xcassets` 里的命名色 `LaunchBackground`（白/黑两种外观，
与首屏的系统背景色一致）——于是「系统启动屏 → 应用内遮罩 → 首屏」是同一个底色，看不到闪烁。

## 设置项

设置面板走 iOS 系统「设置」里本 App 的那一页（`iOSResources/Settings.bundle/Root.plist`，
App 内无设置页；入口在账户卡里的「软件设置」）。

- Key：`splashImage`
- 取值：`random`（默认）/ `off` / `poster1`…`poster5`
- 生效时机：**下次冷启动**。遮罩只在启动时构造一次，设置改完回前台不会重放。

Swift 侧对应 `Sources/BilibiliClientiOS/App/SplashPoster.swift`：`SplashPoster` 是资源名枚举，
`SplashSetting.resolve(_:)` 把设置值解析成「这次冷启动要显示的那张」，`off` 返回 `nil`。
抽签在 `init()` 里做一次并存进 `@State`，所以会话中途的任何视图重建都不会换图。

## 现有的五张图

| 资源名 | 来源文件 | 原始尺寸 | 裁掉透明边后 | PNG 大小 |
| --- | --- | --- | --- | --- |
| `SplashPoster1` | `2233 款式一.webp` | 1000×1600 | 781×1305 | 440KB |
| `SplashPoster2` | `2233 款式二.webp` | 1000×1600 | 722×1169 | 306KB |
| `SplashPoster3` | `2233 款式三.webp` | 1000×1600 | 759×1267 | 700KB |
| `SplashPoster4` | `2233 款式四.webp` | 1000×1600 | 938×965 | 741KB |
| `SplashPoster5` | `slogan.webp` | 1000×1600 | 771×1160 | 332KB |

五张都是**透明底的图形**（不透明像素只占 18%~30%，四角全透明），所以是「居中摆放、底色透出来」
的用法，不是整幅铺满的底图。

已知的两点代价：

- 合计 2.5MB。原始 webp 一共只有 560KB，转 PNG 后变大是必然的（原始文件里其实有 3 个本身就是
  PNG 数据、只是扩展名写成了 `.webp`）。
- 3x 机型上按 0.68 × 1206 ≈ 820px 宽显示，而素材宽 722~938px，放大倍数 ≤1.15，基本 1:1。
  如果之后拿到更高分辨率的母图，直接替换同名文件即可。

## 换图 / 加图

要三处同时改，缺一处就会「设置里有选项但显示不出来」或「图能显示但设置里选不到」：

1. **资源**：`assets/LaunchScreen.xcassets/SplashPosterN.imageset/`，里面放 `splashposterN.png`，
   `Contents.json` 只填 1x（`"scale": "1x"`）——遮罩里是 `.resizable().scaledToFit()` 显式定尺寸，
   不依赖图片的自带尺寸，所以不需要出 2x/3x。
2. **Swift**：`Sources/BilibiliClientiOS/App/SplashPoster.swift` 加 case，并在 `assetName` /
   `displayName` 里补映射。
3. **设置面板**：`iOSResources/Settings.bundle/Root.plist` 的 `splashImage` 里，`Titles` 加显示名、
   `Values` 加 `posterN`——**两个数组必须同序等长**。

素材处理（把新图从 webp 转成 PNG，并裁掉四周透明边，顺带把透明区扔掉的像素省下来）：

```bash
python3 - <<'PY'
from PIL import Image
import numpy as np
im = Image.open('新图.webp').convert('RGBA')
a = np.asarray(im)[..., 3]
ys, xs = np.where(a > 2)                    # 留 2px 余量，避免切掉抗锯齿边缘
im.crop((xs.min()-2, ys.min()-2, xs.max()+3, ys.max()+3)).save('splashposterN.png', optimize=True)
PY
```

## 为什么不用 webp

`actool` 不接受 asset catalog 里的 webp，而且**不报错**：同一份 catalog，图片换成 webp 后
actool 直接不产出 `Assets.car`（无 errors 段、退出码 0），启动屏会静默失去图案。实测接受
PNG / JPEG / SVG / PDF。

iOS 运行时（ImageIO）本身能解 webp，所以真要省体积，只能绕开 catalog、把 webp 作为散文件放进
bundle 再用 ImageIO 读。这条路可行但要自己处理选档与外观适配，为 2MB 不值得；要改用这条路
先看这里的结论再动手。
