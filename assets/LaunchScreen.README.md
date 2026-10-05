# 开屏：两层、一张图、同一条布局规则

iOS 冷启动的开屏分两层，**底色与图案都共用同一份资源、同一条布局规则**，所以交接时看不到任何变化：

| 层 | 谁在显示 | 覆盖的时间段 | 文件 |
| --- | --- | --- | --- |
| 系统启动屏 | iOS | 进程起到首帧之间 | `iOSResources/LaunchScreen.storyboard`（`UILaunchStoryboardName` 指定） |
| 应用内遮罩 | 本 App | 首帧起到首屏第一页有结果之间（随后淡出） | `Sources/BilibiliClientiOS/App/LaunchOverlay.swift` |

两层都画：底色 `LaunchBackground`（命名色，白/黑两种外观）+ 图案 `splash-art.png`，都是「铺满整屏 +
等比缩放」。图案从第一帧就在屏幕上，所以遮罩层没有淡入，只负责盖住还在加载的首屏骨架屏。

## 三条实测出来的硬规矩

模拟器逐帧核像素得出的结论，换做法前先看这里（每一条都踩过坑）：

1. **图案必须是包里的散图**，不能放 `Assets.car` 按名字引用。
   启动屏那几帧里，`image="SplashArt"`（属性写法）和 `<imageReference key="image" image="SplashArt"/>`
   （子元素写法）都是**一片空白且不报错**。改成按文件名引用散图（`image="splash-art.png"`）立刻正常。
   命名色是例外：`LaunchBackground` 从 `Assets.car` 取，浅色/深色都正常解析。
2. **不能用 Auto Layout 约束**。启动屏渲染器不给带约束的子视图做布局，带约束的视图会被解成
   0 尺寸、整块不显示（试过居中约束、`multiplier`、固定宽高，全是空白）。可用的写法是经典的
   「固定 rect + `autoresizingMask` + `translatesAutoresizingMaskIntoConstraints="YES"`」。
3. **比例留白只能烘在素材里**。因为第 2 条，storyboard 里没法写「图案占屏宽 68%」这种相对尺寸，
   于是把留白做进 `splash-art.png` 的画布（见下）。

storyboard 的编译产物放 `.app` 根目录或 `Base.lproj/` 都能被认到（两个位置都实测过），
手工构建脚本跟 Xcode 一样放根目录。

## 素材：画布留白（决定手机上多大、iPad 上多大）

`splash-art.png`（1149×2253，透明底）：图案本身 775×1301，占画布宽的 **67.4%**、画布高的 **57.8%**，
四周留透明。画布宽高比 **0.51** 是唯一的旋钮——它刻意落在手机屏幕（宽高比 ≈0.46）与 iPad 屏幕
（≈0.69~0.75）之间，于是「铺满整屏等比缩放」在两类设备上走不同的边：

| 设备屏幕 | 宽高比 vs 0.51 | 怎么贴满 | 图案实测 |
| --- | --- | --- | --- |
| iPhone 17 Pro 1206×2622 | 0.46 < 0.51 | 按**宽度**贴满 | 宽 813px = 屏宽 0.674，高 = 屏高 0.521 |
| iPhone 17e 1170×2532 | 0.462 < 0.51 | 按**宽度**贴满 | 与 17 Pro 同一条规则（屏宽 ≈0.674） |
| iPad Pro 11" 1668×2420 | 0.689 > 0.51 | 按**高度**贴满 | 宽 832px = 屏宽 0.499，高 = 屏高 0.577 |

也就是：**手机比例不变，iPad 自动缩到约一半屏宽**（改之前 iPad 上占屏宽 67.5%、屏高 78%，几乎顶满，
偏大）。更宽的 iPad（13" 0.75）会更小（约屏宽 0.46），这条规则对所有比例单调，不用逐机型调。

想整体放大/缩小图案，改的是**画布高宽比**（= 图案宽 / 图案占画布宽的比例 / 目标比例）或图案在
画布里的占比，**不是**去改 storyboard——那里写不了相对尺寸（见上面第 2 条）。

重做素材（先裁掉图案四周的透明边，再贴到算好的画布上、居中）：

```bash
python3 - <<'PY'
from PIL import Image
art = Image.open('裁好的图案.png').convert('RGBA')   # 已裁掉透明边的图案
canvas_w = round(art.width / 0.674)                 # 图案占画布宽 67.4%
canvas_h = round(canvas_w / 0.51)                   # 画布高宽比 0.51（手机 / iPad 的分界）
canvas = Image.new('RGBA', (canvas_w, canvas_h), (0, 0, 0, 0))
canvas.paste(art, ((canvas_w - art.width) // 2, (canvas_h - art.height) // 2), art)
canvas.save('iOSResources/splash-art.png', optimize=True)
PY
```

素材用 `optimize=True` 存 PNG，当前 466KB。这一份同时被两层读：storyboard 按文件名读包里的文件，
遮罩层用 `UIImage(contentsOfFile:)` 读**同一个**文件（SwiftUI 的 `Image("splash-art.png")` 解析不到
包里的散文件，只有 `Assets.car` 里的资源名才行）。两层引用同一份文件是刻意的：换图时不会一边换一边没换。

## 两层必须同步改

改动布局规则时，两处要一起改，否则交接那一瞬间会看到跳变：

- storyboard：整屏 `imageView` + `contentMode="scaleAspectFit"`；
- 遮罩层：整屏 `ZStack` + `Image(uiImage:).resizable().scaledToFit()`。

## 构建与失效

- `scripts/build_ios_app.sh`：`ibtool` 把 `iOSResources/LaunchScreen.storyboard` 编成
  `.app/LaunchScreen.storyboardc`，把 `iOSResources/splash-art.png` 拷到 `.app` 根目录；
  `Xcode/Info.plist` 与脚本生成的 plist 都写 `UILaunchStoryboardName = LaunchScreen`。
- Xcode 那条路径：`project.yml` 里 storyboard 与散图都作为资源引用，Xcode 自己会编会拷；
  **改完 `project.yml` 要重跑 `xcodegen generate`**（否则 pbxproj 里没有新资源，构建会静默少文件）。
- 系统会缓存启动屏快照：换图后重装才会刷新（模拟器上 `xcrun simctl uninstall` 再 `install`）。
- `assets/LaunchScreen.xcassets` 现在只有命名色 `LaunchBackground`（白/暗底两档）。
  **`actool` 不接受 webp 且不报错**：catalog 里放 webp 会直接不产出 `Assets.car`，启动屏静默失去图案。
  所以图案走散图（PNG），只有颜色留在 catalog 里。

## 开屏现在不可配置（这是代价，说清楚）

上一版设置里有过 `splashImage`（`random` / `off` / `poster1`…`poster5`），现在**已整体删掉**：

- 系统启动屏是编译期定死的静态图，读不到设置、关不掉，也没法随机——而这层必须从第一帧就显示图案；
- 要「可关闭 / 可随机」就得把图案从系统启动屏撤回到只由应用内遮罩负责，那样冷启动会先看到纯底色再
  冒出图案（就是被否掉的那一版）。

于是现在只保留一张（**2233 款式一**），另外四张（`SplashPoster2`…`5`）连同 `SplashPoster.swift`、
设置项、设置面板里的「开屏」分组一并删除。

## 复验方法

录屏 + 抽帧 + 与「同一份素材按同一条规则合成」的图比残差（<4 且 α≈1 即完全一致），
同时量图案尺寸：手机应 ≈ 0.674 × 屏宽（图案高 ≈ 0.52 × 屏高），iPad 应 ≈ 0.50 × 屏宽（图案高 ≈ 0.58 × 屏高）；浅色与深色外观各跑一次（深色应看到纯黑底 `#000000`）。
