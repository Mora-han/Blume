#!/bin/bash
# 打包 iPadOS / iOS 版本（照 MeloX 的 build_ios_unsigned.sh 思路）。
#
#   ./scripts/build_ios_app.sh                 # 真机 arm64，产出未签名 IPA
#   ./scripts/build_ios_app.sh --simulator     # 模拟器 arm64，产出可装进 iPad/iPhone 模拟器的 .app
#   ./scripts/build_ios_app.sh debug           # debug 配置
#
# 产物（默认写 dist/ios/，不覆盖 macOS 的 dist/BilibiliClient.app）：
#   dist/ios/BilibiliClient.app                App 包
#   dist/ios/BilibiliClient-unsigned.ipa       未签名 IPA（真机构建时）
#
# 与 macOS 的 scripts/build_app.sh 完全独立：那边仍然只用 swift build 打 macOS 包，
# 本脚本不参与、也不影响 macOS 的构建、签名与发布流程。
set -euo pipefail

cd "$(dirname "$0")/.."

APP_NAME="BilibiliClient"
PRODUCT="BilibiliClientiOS"          # Package.swift 里的 iOS executableTarget
ICON_NAME="Bilibiliclient"
ICON_SOURCE="assets/Bilibiliclient.icon"
# 备用图标（设置里可切换的浅色版）：名字必须与 AppIconStore 里的
# `alternateName` 一致，也决定 Info.plist 里 CFBundleAlternateIcons 的键。
ALTERNATE_ICON_NAME="BilibiliclientLight"
ALTERNATE_ICON_SOURCE="assets/BilibiliclientLight.icon"
# 启动屏底色（命名色 LaunchBackground，白/黑两种外观）：storyboard 按名字引用，必须编进
# Assets.car，做法是与图标同一趟 actool。
ASSET_CATALOG="assets/LaunchScreen.xcassets"
# 设置页的图标预览图集（AppIconPrimary / AppIconLight）。也走同一趟 actool，
# 免得为了两张缩略图再编一次 Assets.car（同一个包里两份 Assets.car 会互相覆盖）。
ICON_PREVIEW_CATALOG="assets/AppIconPreviews.xcassets"
ACTOOL="${ACTOOL:-/Applications/Xcode-beta.app/Contents/Developer/usr/bin/actool}"
# 系统启动屏本体（storyboard 源文件）。iOS 只认编译产物，必须用 ibtool 编出来再放进包：
# 放在包根目录与 Base.lproj/ 都能被认到（两个位置都实测过），这里跟 Xcode 自己编译 storyboard
# 的产物布局保持一致，放包根。
STORYBOARD_SOURCE="iOSResources/LaunchScreen.storyboard"
STORYBOARD_NAME="LaunchScreen"
IBTOOL="${IBTOOL:-/Applications/Xcode-beta.app/Contents/Developer/usr/bin/ibtool}"
# 开屏图案。实测这个渲染器取得到**包里的散图**，取不到 Assets.car 里按名字引用的图案
# （image="SplashArt" 与 <imageReference> 两种写法都试过，启动屏那几帧一片空白且不报错），
# 所以它作为散图拷进 .app 根目录、storyboard 用 image="splash-art.png" 引用；应用内遮罩
# 也读同一份文件，不做两份图。
SPLASH_ART="iOSResources/splash-art.png"
VERSION="$(cat version.txt)"
BUILD="${BUILD:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"

CONFIG="release"
SDK_KIND="iphoneos"
while [ $# -gt 0 ]; do
  case "$1" in
    release|debug) CONFIG="$1" ;;
    --simulator)   SDK_KIND="iphonesimulator" ;;
    -h|--help)     sed -n '2,16p' "$0"; exit 0 ;;
    *) echo "未知参数：$1（可用：release|debug、--simulator）" >&2; exit 1 ;;
  esac
  shift
done

case "$SDK_KIND" in
  # 这里的版本必须与 Package.swift 的 `.iOS(.v15)` 以及下面 Info.plist 里的
  # MinimumOSVersion 保持一致。曾经写死成 ios27.0，导致 Mach-O 的 minos 变成
  # 27.0：包在 iOS 26 上装得上（plist 写着 26.0）却一启动就崩，报 SwiftUI 符号缺失。
  # 用新版 Xcode SDK 编译时，部署目标决定编译器走不走向后兼容路径，所以这行
  # 不该跟着 SDK 版本水涨船高。现在统一为 15.0：新系统仍走原生新 UI，
  # 旧系统由 Support/Compatibility.swift 的运行时双档降级。
  iphoneos)        TRIPLE="arm64-apple-ios15.0";            SDK_NAME="iphoneos" ;;
  iphonesimulator) TRIPLE="arm64-apple-ios15.0-simulator";  SDK_NAME="iphonesimulator" ;;
esac

# 生成构建信息（版本号单点来源：version.txt，与 macOS 侧共用同一份）
mkdir -p "Sources/BilibiliClientCore/Generated"
cat > "Sources/BilibiliClientCore/Generated/BuildInfo.generated.swift" <<SWIFT
// 由 scripts/build_app.sh / scripts/build_ios_app.sh 自动生成，请勿手改。
public enum BuildInfo {
    public static let version = "$VERSION"
    public static let build = "$BUILD"
}
SWIFT

SDKROOT_PATH="$(xcrun --sdk "$SDK_NAME" --show-sdk-path)"
echo "Using SDK: $SDKROOT_PATH ($TRIPLE)"

# 注意：不要 export SDKROOT —— SwiftPM 连 manifest 都会用它编译，会被 iOS SDK 带偏。
swift build -c "$CONFIG" \
  --disable-automatic-resolution --disable-sandbox \
  --triple "$TRIPLE" --sdk "$SDKROOT_PATH" \
  --product "$PRODUCT"

BIN_PATH="$(swift build -c "$CONFIG" \
  --disable-automatic-resolution --disable-sandbox \
  --triple "$TRIPLE" --sdk "$SDKROOT_PATH" \
  --show-bin-path)/$PRODUCT"

if [ ! -x "$BIN_PATH" ]; then
  # 兜底：不同 SwiftPM 后端的产物目录略有差异
  BIN_PATH="$(find .build -type f -name "$PRODUCT" -perm -111 \
    -path "*$SDK_NAME*" -newer "version.txt" 2>/dev/null | head -1)"
fi
if [ -z "${BIN_PATH:-}" ] || [ ! -x "$BIN_PATH" ]; then
  echo "找不到 iOS 可执行产物 $PRODUCT" >&2
  exit 1
fi
echo "Binary: $BIN_PATH"

OUT_DIR="$(pwd)/dist/ios"
APP_DIR="$OUT_DIR/$APP_NAME.app"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR"
cp "$BIN_PATH" "$APP_DIR/$APP_NAME"

# ---- 内嵌 Swift 运行时的向后兼容库（旧系统启动崩溃的根因） ----
# 用 Xcode 27 的 toolchain 编出来的产物会带 `@rpath/libswiftCompatibilitySpan.dylib`
# 这条**强依赖**（`OutputSpan` 相关的符号），而 iOS 15 / 16 / 17 的系统里没有这个库——
# 它只存在于 Xcode 的 toolchain 目录：dyld 找不到就直接杀进程，表现为「点了图标就闪退」，
# 连一行日志都留不下。
#
# `swift build` 不像 Xcode 的建置过程那样自动把这类库拷进 App，所以这里手工补：
# 找 toolchain 里与本产物架构一致的副本，放进 Frameworks/，再给可执行文件补一条
# `@executable_path/Frameworks` 的 rpath（必须在签名之前改，否则签名会被破坏）。
# toolchain 目录从 `swift` 本体反推（不硬编码 Xcode-beta 路径）：
#   …/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift
#     -> …/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift-<ver>/<sdk>
SWIFT_BIN_PATH="$(xcrun --find swift 2>/dev/null || command -v swift)"
TOOLCHAIN_USR="$(cd "$(dirname "$SWIFT_BIN_PATH")/.." && pwd)"
# swift-<ver> 的版本号随 toolchain 变化，取目录里最新的那个
SWIFT_RUNTIME_ROOT="$(ls -d "$TOOLCHAIN_USR"/lib/swift-* 2>/dev/null | sort -V | tail -1)"
SWIFT_RUNTIME_DIR="$SWIFT_RUNTIME_ROOT/$SDK_NAME"

EMBEDDED_COMPAT=""
if [ -d "$SWIFT_RUNTIME_DIR" ]; then
  mkdir -p "$APP_DIR/Frameworks"
  # 只拷产物真正依赖的那几个（用 otool 读出来，不猜）
  for lib in $(otool -L "$APP_DIR/$APP_NAME" | grep "@rpath/" | awk '{print $1}' | sort -u); do
    name="$(basename "$lib")"
    src="$SWIFT_RUNTIME_DIR/$name"
    if [ -f "$src" ]; then
      cp "$src" "$APP_DIR/Frameworks/$name"
      chmod 755 "$APP_DIR/Frameworks/$name"
      EMBEDDED_COMPAT="$EMBEDDED_COMPAT $name"
    else
      echo "警告：产物依赖 $name，但 toolchain 里找不到它（$SWIFT_RUNTIME_DIR）" >&2
    fi
  done
fi

if [ -n "$EMBEDDED_COMPAT" ]; then
  if ! otool -l "$APP_DIR/$APP_NAME" | grep -q "@executable_path/Frameworks"; then
    install_name_tool -add_rpath "@executable_path/Frameworks" "$APP_DIR/$APP_NAME"
  fi
  echo "Embedded Swift compat:${EMBEDDED_COMPAT}"

  # 清掉指向本机 Xcode / Metal toolchain 的绝对路径 rpath：真机上那些目录不存在，
  # 留着既无用又会把本机路径打进分发产物。`/usr/lib/swift` 与 `@loader_path` 保留
  # （前者是系统 Swift 运行时，后者是包内查找）。
  while IFS= read -r bad_rpath; do
    [ -z "$bad_rpath" ] && continue
    install_name_tool -delete_rpath "$bad_rpath" "$APP_DIR/$APP_NAME" 2>/dev/null || true
  done < <(otool -l "$APP_DIR/$APP_NAME" | awk '/LC_RPATH/{f=1} f&&/path /{print $2; f=0}' \
             | grep -E '^/Applications/|/var/run/com.apple.security.cryptexd/')
else
  rmdir "$APP_DIR/Frameworks" 2>/dev/null || true
fi

# ---- 图标 + 启动屏资源：图标沿用 macOS 的 Icon Composer 资源，actool 直接出 iOS 尺寸与
# ---- CFBundleIcons；启动屏的命名色与图案在同一趟里编进同一个 Assets.car ----
#
# 备用图标（设置里可切换，见 AppIconStore）：`--alternate-app-icon` 会把
# `assets/$ALTERNATE_ICON_NAME.icon` 一并编进 Assets.car，并在 partial.plist 里写出
# `CFBundleAlternateIcons` 那一项 —— 系统据此支持运行时换图标（`setAlternateIconName`）。
# 预览图（设置页里显示的两张缩略图）由同一份 .icon 单独编译取 120/152pt 散图，
# 拷进 assets/AppIconPreviews.xcassets 的对应图片集；两份图标素材不重复维护。
ICON_BUILD_DIR="$(mktemp -d)"
"$ACTOOL" --compile "$ICON_BUILD_DIR" \
  --platform "$SDK_NAME" \
  --minimum-deployment-target 15.0 \
  --app-icon "$ICON_NAME" \
  --alternate-app-icon "$ALTERNATE_ICON_NAME" \
  --output-partial-info-plist "$ICON_BUILD_DIR/partial.plist" \
  "$ICON_SOURCE" \
  "$ALTERNATE_ICON_SOURCE" \
  "$ASSET_CATALOG" \
  "$ICON_PREVIEW_CATALOG" >/dev/null
test -f "$ICON_BUILD_DIR/Assets.car"
cp "$ICON_BUILD_DIR/Assets.car" "$APP_DIR/Assets.car"
# 只把**主图标**那几张散落 PNG 拷到 .app 根目录：partial.plist 的 CFBundlePrimaryIcon
# 是按文件名引用的，缺了它们图标不显示。启动屏资源留在 Assets.car 里按名字取。
for png in "$ICON_BUILD_DIR"/"$ICON_NAME"*.png; do
  [ -f "$png" ] && cp "$png" "$APP_DIR/"
done

# ---- 备用图标的散图（iOS 15/16 换图标必需）----
# 坑位记录：`--alternate-app-icon` 只把备用图标写进 Assets.car，**不**产出它的散图、
# 也**不**在 partial.plist 里给 CFBundleAlternateIcons 写 CFBundleIconFiles。
# 于是 iOS 15 上 `setAlternateIconName` 找不到文件，报
# 「未能完成操作（OSStatus 错误 -54）」（permErr：系统按旧管线逐个找散图，找不到就失败）。
# 所以这里把备用图标当 `--app-icon` 单独编一趟，拿它的散图放进包根，
# 再由下面的 python 步骤给 CFBundleAlternateIcons 补上 CFBundleIconFiles。
ALTERNATE_ICON_DIR="$(mktemp -d)"
"$ACTOOL" --compile "$ALTERNATE_ICON_DIR" \
  --platform "$SDK_NAME" \
  --minimum-deployment-target 15.0 \
  --app-icon "$ALTERNATE_ICON_NAME" \
  --output-partial-info-plist "$ALTERNATE_ICON_DIR/partial.plist" \
  "$ALTERNATE_ICON_SOURCE" >/dev/null
for png in "$ALTERNATE_ICON_DIR"/"$ALTERNATE_ICON_NAME"*.png; do
  [ -f "$png" ] && cp "$png" "$APP_DIR/"
done
# 备用图标的 CFBundleIconFiles 直接取 actool 自己写的那份（它就是「这套图标当主图标时
# 系统该找哪些文件」的权威答案），不要从文件名反推：~ipad 变体在数组里**不带** `~ipad` 后缀，
# 而且 iPhone 与 iPad 两份键的文件清单并不相同（iPad 多一个 76x76），反推必错。
ALTERNATE_ICON_PLIST="$ALTERNATE_ICON_DIR/partial.plist"

# actool 产出的 CFBundleIcons / CFBundleIcons~ipad 直接并进 Info.plist
ICON_PLIST="$ICON_BUILD_DIR/partial.plist"

# ---- 设置页的图标预览图 ----
# 两份 .icon 各自单独编译一趟，取 60pt@2x / 76pt@2x~ipad 两张散图写进图片集。
# 单独编译而不是从主产物里挑：备用图标的尺寸集不会被 actool 写成散图（实测），
# 只有把它当 --app-icon 编译才拿得到。产物是**受版本控制**的（见 assets/AppIconPreviews.xcassets），
# 这里只是刷新它，保证预览与图标本身永远同源。
render_icon_previews() {
  local source="$1" asset_name="$2" file_prefix="$3"
  local out
  out="$(mktemp -d)"
  "$ACTOOL" --compile "$out" \
    --platform "$SDK_NAME" \
    --minimum-deployment-target 15.0 \
    --app-icon "$asset_name" \
    --output-partial-info-plist "$out/partial.plist" \
    "$source" >/dev/null 2>&1 || return 0
  local set_dir="assets/AppIconPreviews.xcassets/$asset_name.imageset"
  [ -d "$set_dir" ] || return 0
  for pair in "60x60@2x:${file_prefix}@2x.png" "76x76@2x~ipad:${file_prefix}@2x~ipad.png"; do
    local src_name="${pair%%:*}" dst_name="${pair##*:}"
    local src="$out/${asset_name}${src_name}.png"
    [ -f "$src" ] && cp "$src" "$set_dir/$dst_name"
  done
}
render_icon_previews "$ICON_SOURCE" "$ICON_NAME" "primary"
render_icon_previews "$ALTERNATE_ICON_SOURCE" "$ALTERNATE_ICON_NAME" "light"

# ---- 系统启动屏：ibtool 编译 storyboard ----
# 编译产物放包根（.storyboardc），与 Xcode 编译同一份源文件的落点一致：
# 源文件在 iOSResources/ 下，与 Xcode 工程共用（project.yml 里作为资源引用，Xcode 自己会编）。
rm -rf "$APP_DIR/$STORYBOARD_NAME.storyboardc"
"$IBTOOL" --compile "$APP_DIR/$STORYBOARD_NAME.storyboardc" "$STORYBOARD_SOURCE" >/dev/null
test -d "$APP_DIR/$STORYBOARD_NAME.storyboardc"
# 图案作为散图放 .app 根目录：storyboard 里那句 image="splash-art.png" 是按文件名找的。
cp "$SPLASH_ART" "$APP_DIR/"

# 与 Xcode 工程（project.yml 的 PRODUCT_BUNDLE_IDENTIFIER）保持一致，
# 否则侧载装的版本和 Xcode 真机调试的版本会被当成两个不同的 App。
BUNDLE_ID="${BUNDLE_ID:-com.mora.BilibiliClient}"

python3 - "$APP_DIR/Info.plist" "$ICON_PLIST" "$ALTERNATE_ICON_PLIST" "$VERSION" "$BUILD" "$BUNDLE_ID" "$APP_NAME" "$ALTERNATE_ICON_NAME" <<'PY'
import plistlib, sys

(out_path, icon_plist_path, alt_plist_path, version, build, bundle_id, app_name,
 alternate_name) = sys.argv[1:9]
with open(icon_plist_path, "rb") as f:
    icons = plistlib.load(f)
with open(alt_plist_path, "rb") as f:
    alt_icons = plistlib.load(f)

plist = {
    "CFBundleDevelopmentRegion": "zh_CN",
    "CFBundleLocalizations": ["zh-Hans"],
    "CFBundleDisplayName": "Bilibili Client",
    "CFBundleName": app_name,
    "CFBundleExecutable": app_name,
    "CFBundleIdentifier": bundle_id,
    "CFBundlePackageType": "APPL",
    "CFBundleShortVersionString": version,
    "CFBundleVersion": build,
    "CFBundleInfoDictionaryVersion": "6.0",
    "LSRequiresIPhoneOS": True,
    "MinimumOSVersion": "15.0",
    # 1=iPhone、2=iPad（MeloX 同款 1,2）
    "UIDeviceFamily": [1, 2],
    # 启动屏：这个键必须存在，否则会跑在兼容模式（iPhone 应用放大模式）下。
    # 走 storyboard（iOSResources/LaunchScreen.storyboard，由脚本用 ibtool 编成包根的
    # LaunchScreen.storyboardc）而不是 UILaunchScreen 字典：UILaunchScreen 只能表达
    # 「底色 + 一张按原尺寸居中、不拉伸的图」，图案没法跟着屏幕比例缩放；storyboard 里
    # 放一个铺满整屏、等比缩放的 imageView 就能做到（留白烘在素材画布里，见
    # assets/LaunchScreen.README.md）。storyboard 只描述静态版面：图案、底色、占位比例
    # 都与应用内遮罩（LaunchOverlay.swift）逐项对齐，两层交接看不到变化，图案从第一帧就在。
    "UILaunchStoryboardName": "LaunchScreen",
    "UISupportedInterfaceOrientations": [
        "UIInterfaceOrientationPortrait",
        "UIInterfaceOrientationLandscapeLeft",
        "UIInterfaceOrientationLandscapeRight",
    ],
    # iPad 全方向支持，才能用 Split View / Stage Manager / 台前调度
    "UISupportedInterfaceOrientations~ipad": [
        "UIInterfaceOrientationPortrait",
        "UIInterfaceOrientationPortraitUpsideDown",
        "UIInterfaceOrientationLandscapeLeft",
        "UIInterfaceOrientationLandscapeRight",
    ],
    "ITSAppUsesNonExemptEncryption": False,
    # HLSProxy 用 http://127.0.0.1 起本地代理转发 HLS，必须豁免 ATS
    "NSAppTransportSecurity": {
        "NSAllowsLocalNetworking": True,
    },
    # 下载产物写在 Documents 下（见 DownloadOptions.defaultOutputDirectory）：
    # 缺这两个键，那些 mp4 在「文件」App 里根本看不到，等于下载进了黑洞。
    "UIFileSharingEnabled": True,
    "LSSupportsOpeningDocumentsInPlace": True,
    # 后台继续播放（与 macOS 的「关闭窗口后行为」无关，是 iOS 必需的能力）
    "UIBackgroundModes": ["audio"],
}
plist.update(icons)

# ---- 备用图标补 CFBundleIconFiles（iOS 15/16 换图标必需）----
# actool 用 `--alternate-app-icon` 只会写出 CFBundleIconName（指向 Assets.car），
# 而 CFBundleIconName 这条路径要 iOS 17 才可靠。iOS 15/16 上系统改图标走旧管线：
# 按 CFBundleIconFiles 里的文件名去包根找散图，找不到就报
# 「未能完成操作（OSStatus 错误 -54）」（实测 iOS 15 就是这个错）。
# 文件清单从「备用图标当主图标编译」的那份 partial.plist 里取（见上面的说明），
# 分别补进 CFBundleIcons 与 CFBundleIcons~ipad，两代系统都能切。
if alternate_name:
    for icons_key in ("CFBundleIcons", "CFBundleIcons~ipad"):
        alternates = plist.get(icons_key, {}).get("CFBundleAlternateIcons")
        if not alternates or alternate_name not in alternates:
            continue
        # 从同名键的主图标条目里取 CFBundleIconFiles（就是该设备族该找的文件清单）。
        source = alt_icons.get(icons_key, {}).get("CFBundlePrimaryIcon", {})
        files = source.get("CFBundleIconFiles")
        if files:
            alternates[alternate_name]["CFBundleIconFiles"] = files

with open(out_path, "wb") as f:
    plistlib.dump(plist, f)
print("Wrote", out_path)
PY

# ---- 签名 ----
# 模拟器包必须 ad-hoc 签名才能装；真机 IPA 保持未签名，交给自签工具处理
# （与 MeloX 的 build_ios_unsigned.sh 一致）。
# 这里**不加** --entitlements：adhoc 签名携带 entitlements（尤其是
# `com.apple.developer.default-data-protection`）会让系统在启动时判定
# 授权与签名不匹配，直接拒绝启动（实测 FBSOpenApplicationServiceErrorDomain /
# RequestDenied）。
#
# 凭证持久化因此不依赖 entitlements —— 主存储是沙盒文件，钥匙串只做副本。
# 真实证书签名（Xcode 真机调试）时，entitlements 由 project.yml 里的
# CODE_SIGN_ENTITLEMENTS 交给 Xcode 处理。
if [ "$SDK_KIND" = "iphonesimulator" ]; then
  codesign --force --sign - "$APP_DIR" 2>/dev/null || true
  echo "Signed ad-hoc (模拟器)"
else
  codesign --force --sign - "$APP_DIR" 2>/dev/null || true
fi


# ---- 自检：产物不得留下「系统里没有的强依赖」 ----
# 历史上踩过两次：
#   1) swift-collections 1.6 的 Deque 用到了 `OutputSpan`，产物带一条
#      `@rpath/libswiftCompatibilitySpan.dylib` 强依赖，iOS 15/16/17 系统里没这个库，
#      dyld 直接杀进程 —— 表现就是「点图标闪退、无日志」；
#   2) 忘记把 rpath 指向包内。
# 这里把它做成构建期检查，而不是等用户装到旧机器上才发现。
MISSING=""
while IFS= read -r dep; do
  case "$dep" in
    @rpath/*)
      lib_name="$(basename "$dep")"
      if [ ! -f "$APP_DIR/Frameworks/$lib_name" ]; then
        MISSING="$MISSING $lib_name"
      fi
      ;;
  esac
done < <(otool -L "$APP_DIR/$APP_NAME" | awk '{print $1}' | grep '^@rpath/')
if [ -n "$MISSING" ]; then
  echo "错误：产物依赖系统里不存在的库，装到旧系统会闪退：$MISSING" >&2
  exit 1
fi
if otool -L "$APP_DIR/$APP_NAME" | grep -q '@rpath/'; then
  if ! otool -l "$APP_DIR/$APP_NAME" | grep -q '@executable_path/Frameworks'; then
    echo "错误：有 @rpath 依赖，但可执行文件缺少 @executable_path/Frameworks" >&2
    exit 1
  fi
fi
echo "Dependency check: OK"

echo "Built: $APP_DIR"

# ---- 未签名 IPA ----
if [ "$SDK_KIND" = "iphoneos" ]; then
  STAGING="$(mktemp -d)"
  mkdir -p "$STAGING/Payload"
  ditto --norsrc "$APP_DIR" "$STAGING/Payload/$APP_NAME.app"
  IPA_PATH="$OUT_DIR/$APP_NAME-unsigned.ipa"
  rm -f "$IPA_PATH"
  ditto -c -k --norsrc --keepParent "$STAGING/Payload" "$IPA_PATH"
  rm -rf "$STAGING"
  unzip -tq "$IPA_PATH"
  ls -lh "$IPA_PATH"
  echo "Generated: $IPA_PATH"
fi
