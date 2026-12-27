#!/bin/bash
# 打包 iPadOS / iOS 版本（照 MeloX 的 build_ios_unsigned.sh 思路）。
#
#   ./scripts/build_ios_app.sh                 # 真机 arm64，产出未签名 IPA
#   ./scripts/build_ios_app.sh --simulator     # 模拟器 arm64，产出可装进 iPad/iPhone 模拟器的 .app
#   ./scripts/build_ios_app.sh debug           # debug 配置
#
# 产物（默认写 dist/ios/，不覆盖 macOS 的 dist/Blume.app）：
#   dist/ios/Blume.app                App 包
#   dist/ios/Blume-unsigned.ipa       未签名 IPA（真机构建时）
#
# 与 macOS 的 scripts/build_app.sh 完全独立：那边仍然只用 swift build 打 macOS 包，
# 本脚本不参与、也不影响 macOS 的构建、签名与发布流程。
set -euo pipefail

cd "$(dirname "$0")/.."

APP_NAME="Blume"
PRODUCT="BlumeiOS"          # Package.swift 里的 iOS executableTarget
ICON_NAME="Bilibiliclient"
ICON_SOURCE="assets/Bilibiliclient.icon"
# 启动屏底色（命名色 LaunchBackground，白/黑两种外观）：storyboard 按名字引用，必须编进
# Assets.car，做法是与图标同一趟 actool。
ASSET_CATALOG="assets/LaunchScreen.xcassets"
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

MIN_IOS="15.0"
case "$SDK_KIND" in
  iphoneos)        TRIPLE="arm64-apple-ios${MIN_IOS}";            SDK_NAME="iphoneos";        LD_PLATFORM="ios" ;;
  iphonesimulator) TRIPLE="arm64-apple-ios${MIN_IOS}-simulator";  SDK_NAME="iphonesimulator"; LD_PLATFORM="ios-simulator" ;;
esac

# 生成构建信息（版本号单点来源：version.txt，与 macOS 侧共用同一份）
mkdir -p "Sources/BlumeCore/Generated"
cat > "Sources/BlumeCore/Generated/BuildInfo.generated.swift" <<SWIFT
// 由 scripts/build_app.sh / scripts/build_ios_app.sh 自动生成，请勿手改。
public enum BuildInfo {
    public static let version = "$VERSION"
    public static let build = "$BUILD"
}
SWIFT

SDKROOT_PATH="$(xcrun --sdk "$SDK_NAME" --show-sdk-path)"
# 显式传入 -platform_version：Swift 6.4 的 swiftbuild 后端会把 LC_BUILD_VERSION.sdk
# 错写成 minos（15.0），导致 iOS 26/27 将本 App 判定为 iOS 15 世代老应用而回退旧 UI。
SDK_VERSION="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["Version"])' "$SDKROOT_PATH/SDKSettings.json" 2>/dev/null || xcrun --sdk "$SDK_NAME" --show-sdk-version)"
LINKER_FLAGS=(-Xlinker -platform_version -Xlinker "$LD_PLATFORM" -Xlinker "$MIN_IOS" -Xlinker "$SDK_VERSION")
echo "Using SDK: $SDKROOT_PATH ($TRIPLE, minos=$MIN_IOS, sdk=$SDK_VERSION)"

# 注意：不要 export SDKROOT —— SwiftPM 连 manifest 都会用它编译，会被 iOS SDK 带偏。
swift build -c "$CONFIG" \
  --disable-automatic-resolution --disable-sandbox \
  --triple "$TRIPLE" --sdk "$SDKROOT_PATH" \
  "${LINKER_FLAGS[@]}" \
  --product "$PRODUCT"

BIN_PATH="$(swift build -c "$CONFIG" \
  --disable-automatic-resolution --disable-sandbox \
  --triple "$TRIPLE" --sdk "$SDKROOT_PATH" \
  "${LINKER_FLAGS[@]}" \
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
ICON_BUILD_DIR="$(mktemp -d)"
# 校验 linked SDK 版本，防止回归到 swiftbuild 把 sdk 错写成 minos 的问题。
MACHO_VER="$(otool -l "$APP_DIR/$APP_NAME" | awk '/LC_BUILD_VERSION/{f=1} f&&/minos /{m=$2} f&&/sdk /{s=$2; print m"/"s; exit}')"
echo "LC_BUILD_VERSION (minos/sdk): $MACHO_VER"
if [ "$MACHO_VER" != "$MIN_IOS/$SDK_VERSION" ]; then
  echo "错误：期望 LC_BUILD_VERSION=$MIN_IOS/$SDK_VERSION，实际为 $MACHO_VER" >&2
  exit 1
fi

"$ACTOOL" --compile "$ICON_BUILD_DIR" \
  --platform "$SDK_NAME" \
  --minimum-deployment-target "$MIN_IOS" \
  --app-icon "$ICON_NAME" \
  --output-partial-info-plist "$ICON_BUILD_DIR/partial.plist" \
  "$ICON_SOURCE" \
  "$ASSET_CATALOG" >/dev/null
test -f "$ICON_BUILD_DIR/Assets.car"
cp "$ICON_BUILD_DIR/Assets.car" "$APP_DIR/Assets.car"
# 只把图标那几张散落 PNG 拷到 .app 根目录：partial.plist 的 CFBundleIcons 是按文件名引用的，
# 缺了它们图标不显示。启动屏资源留在 Assets.car 里按名字取，不需要散拷。
for png in "$ICON_BUILD_DIR"/"$ICON_NAME"*.png; do
  [ -f "$png" ] && cp "$png" "$APP_DIR/"
done

# actool 产出的 CFBundleIcons / CFBundleIcons~ipad 直接并进 Info.plist
ICON_PLIST="$ICON_BUILD_DIR/partial.plist"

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
BUNDLE_ID="${BUNDLE_ID:-com.mora.Blume}"

MIN_IOS="$MIN_IOS" python3 - "$APP_DIR/Info.plist" "$ICON_PLIST" "$VERSION" "$BUILD" "$BUNDLE_ID" "$APP_NAME" <<'PY'
import os, plistlib, sys

out_path, icon_plist_path, version, build, bundle_id, app_name = sys.argv[1:7]
with open(icon_plist_path, "rb") as f:
    icons = plistlib.load(f)

plist = {
    "CFBundleDevelopmentRegion": "zh_CN",
    "CFBundleLocalizations": ["zh-Hans"],
    "CFBundleDisplayName": "Blume",
    "CFBundleName": app_name,
    "CFBundleExecutable": app_name,
    "CFBundleIdentifier": bundle_id,
    "CFBundlePackageType": "APPL",
    "CFBundleShortVersionString": version,
    "CFBundleVersion": build,
    "CFBundleInfoDictionaryVersion": "6.0",
    "LSRequiresIPhoneOS": True,
    "MinimumOSVersion": os.environ["MIN_IOS"],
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
    # 下载产物写在 Documents 下（见 DownloadOptions.defaultOutputDirectory）：
    # 缺这两个键，那些 mp4 在「文件」App 里根本看不到，等于下载进了黑洞。
    "UIFileSharingEnabled": True,
    "LSSupportsOpeningDocumentsInPlace": True,
    # 后台继续播放（与 macOS 的「关闭窗口后行为」无关，是 iOS 必需的能力）
    "UIBackgroundModes": ["audio"],
    "NSUserActivityTypes": ["com.mora.blume.viewVideo", "com.mora.blume.viewLive"],
    "CFBundleURLTypes": [
        {
            "CFBundleURLName": "com.mora.blume",
            "CFBundleURLSchemes": ["blume", "bilibiliclient"],
        }
    ],
    "NSPhotoLibraryAddUsageDescription": "用于将动态与评论中的图片保存到系统相册",
}
plist.update(icons)

with open(out_path, "wb") as f:
    plistlib.dump(plist, f)
print("Wrote", out_path)
PY

# ---- 签名 ----
# 模拟器包必须 ad-hoc 签名才能装；真机未签包也做 ad-hoc 便于自签工具识别并重写。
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
