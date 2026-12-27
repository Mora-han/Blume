#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."

APP_NAME="Blume"
CONFIG="${1:-release}"
VERSION="$(cat version.txt)"
BUILD="${BUILD:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"
MIN_MACOS="13.0"
ICON_SOURCE="assets/Bilibiliclient.icon"
ICON_NAME="Bilibiliclient"
ACTOOL="${ACTOOL:-/Applications/Xcode-beta.app/Contents/Developer/usr/bin/actool}"

# Prefer a CLT SDK that matches the installed compiler; fall back to xcrun.
if [ -z "${SDKROOT:-}" ]; then
  if [ -d "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk" ]; then
    export SDKROOT="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
  else
    export SDKROOT="$(xcrun --show-sdk-path)"
  fi
fi

# 从实际 SDKROOT 读取 SDK 版本号（而非硬编码）。
# Swift 6.4 默认的 swiftbuild 后端会把 Mach-O LC_BUILD_VERSION.sdk 错写成 minos（13.0），
# 导致 macOS 26/27 将本 App 判定为 Ventura 时代的老应用而整套回退旧 UI。
# 显式传入 -platform_version 可保留 minos=13.0（兼容旧系统）同时把 sdk 写回真实版本，
# 让同一个 .app 在不同 macOS 上自动启用对应世代的原生控件。
SDK_VERSION="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["Version"])' "$SDKROOT/SDKSettings.json" 2>/dev/null || xcrun --sdk macosx --show-sdk-version)"
LINKER_FLAGS=(-Xlinker -platform_version -Xlinker macos -Xlinker "$MIN_MACOS" -Xlinker "$SDK_VERSION")

echo "Using SDK: $SDKROOT (minos=$MIN_MACOS, sdk=$SDK_VERSION)"

# 生成构建信息（版本号单点来源：version.txt）
mkdir -p "Sources/BlumeCore/Generated"
cat > "Sources/BlumeCore/Generated/BuildInfo.generated.swift" <<SWIFT
// 由 scripts/build_app.sh / scripts/build_ios_app.sh 自动生成，请勿手改。
public enum BuildInfo {
    public static let version = "$VERSION"
    public static let build = "$BUILD"
}
SWIFT

if ! build_log=$(swift build -c "$CONFIG" --product Blume --disable-sandbox "${LINKER_FLAGS[@]}" 2>&1); then
  # 沙箱环境偶发阻止 dSYM 生成：只要 release 二进制已产出且失败点确实是 dSYM，就直接使用
  if [ "$CONFIG" = "release" ] && [ -x ".build/out/Products/Release/$APP_NAME" ] \
     && printf '%s' "$build_log" | grep -q "GenerateDSYMFile"; then
    echo "Release 二进制已生成（仅 dSYM 符号文件被环境沙箱阻止，已跳过）"
  elif [ "$CONFIG" = "release" ]; then
    echo "Release build failed, 回退到 debug 构建..."
    CONFIG="debug"
    swift build -c "$CONFIG" --product Blume --disable-sandbox "${LINKER_FLAGS[@]}"
  else
    printf '%s\n' "$build_log" | tail -30
    exit 1
  fi
fi

OUT_DIR="$(pwd)/dist"
APP_DIR="$OUT_DIR/$APP_NAME.app"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

cp ".build/$CONFIG/$APP_NAME" "$APP_DIR/Contents/MacOS/$APP_NAME"
# 发布 App 不需要调试符号；剥离后保留完整运行时功能并降低分发体积。
if [ "$CONFIG" = "release" ]; then
  strip -x "$APP_DIR/Contents/MacOS/$APP_NAME" 2>/dev/null || true
fi

# SwiftPM 的二进制依赖（Sparkle.framework）不会自动进 .app：手动嵌入 + 补 rpath。
# rpath 必须在签名之前加，否则会破坏签名。
SPARKLE_SRC=".build/$CONFIG/Sparkle.framework"
if [ -d "$SPARKLE_SRC" ]; then
  mkdir -p "$APP_DIR/Contents/Frameworks"
  ditto "$SPARKLE_SRC" "$APP_DIR/Contents/Frameworks/Sparkle.framework"
  if ! otool -l "$APP_DIR/Contents/MacOS/$APP_NAME" | grep -q "@executable_path/../Frameworks"; then
    install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP_DIR/Contents/MacOS/$APP_NAME"
  fi
  echo "Embedded: Sparkle.framework"
fi
# 使用 Icon Composer 原生资源编译流程，保留 macOS 26 的分层、明暗和材质效果。
ICON_BUILD_DIR="$(mktemp -d)"
# 编译前校验 linked SDK 版本，防止回归到 swiftbuild 把 sdk 错写成 minos 的问题。
MACHO_VER="$(otool -l "$APP_DIR/Contents/MacOS/$APP_NAME" | awk '/LC_BUILD_VERSION/{f=1} f&&/minos /{m=$2} f&&/sdk /{s=$2; print m"/"s; exit}')"
echo "LC_BUILD_VERSION (minos/sdk): $MACHO_VER"
if [ "$MACHO_VER" != "$MIN_MACOS/$SDK_VERSION" ]; then
  echo "错误：期望 LC_BUILD_VERSION=$MIN_MACOS/$SDK_VERSION，实际为 $MACHO_VER" >&2
  exit 1
fi

"$ACTOOL" --compile "$ICON_BUILD_DIR" \
  --platform macosx \
  --minimum-deployment-target "$MIN_MACOS" \
  --app-icon "$ICON_NAME" \
  --output-partial-info-plist "$ICON_BUILD_DIR/partial.plist" \
  "$ICON_SOURCE" >/dev/null
test -f "$ICON_BUILD_DIR/Assets.car"
cp "$ICON_BUILD_DIR/Assets.car" "$APP_DIR/Contents/Resources/Assets.car"

# 自动更新（Sparkle）：feed 地址与公钥。SPARKLE_FEED_URL 可用环境变量覆盖，
# 便于本地起一个 http 服务做端到端演示（本地地址会自动放开 ATS 本地网络限制）。
SPARKLE_FEED_URL="${SPARKLE_FEED_URL:-https://raw.githubusercontent.com/Mora-han/Blume/main/docs/appcast.xml}"
SPARKLE_PUBLIC_KEY="${SPARKLE_PUBLIC_KEY:-9cFE7AG3SzRLHsDfRsNHfPJeJ8Za/oH6Yrz4kYGoUwQ=}"
SPARKLE_ATS=""
SPARKLE_HOST="$(python3 -c 'import urllib.parse,sys; print(urllib.parse.urlparse(sys.argv[1]).hostname or "")' "$SPARKLE_FEED_URL")"
case "$SPARKLE_HOST" in
  127.0.0.1|localhost|::1) SPARKLE_ATS='    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsLocalNetworking</key>
        <true/>
    </dict>' ;;
esac
xml_escape() {
  python3 -c 'import html,sys; print(html.escape(sys.argv[1], quote=True))' "$1"
}
SPARKLE_FEED_URL_XML="$(xml_escape "$SPARKLE_FEED_URL")"
SPARKLE_PUBLIC_KEY_XML="$(xml_escape "$SPARKLE_PUBLIC_KEY")"

cat > "$APP_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIconName</key>
    <string>${ICON_NAME}</string>
    <key>CFBundleExecutable</key>
    <string>Blume</string>
    <!-- 声明为简体中文 App：系统提供的菜单（编辑/显示/窗口/帮助等）随之汉化 -->
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>zh-Hans</string>
    </array>
    <key>CFBundleIdentifier</key>
    <string>com.mora.Blume</string>
    <key>CFBundleName</key>
    <string>Blume</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD}</string>
    <key>LSMinimumSystemVersion</key>
    <string>${MIN_MACOS}</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleURLName</key>
            <string>com.mora.blume</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>blume</string>
                <string>bilibiliclient</string>
            </array>
        </dict>
    </array>
    <!-- 自动更新：appcast 地址、EdDSA 公钥、自动检查 -->
    <key>SUFeedURL</key>
    <string>${SPARKLE_FEED_URL_XML}</string>
    <key>SUPublicEDKey</key>
    <string>${SPARKLE_PUBLIC_KEY_XML}</string>
    <key>SUEnableAutomaticChecks</key>
    <true/>
    <key>SUScheduledCheckInterval</key>
    <integer>86400</integer>
${SPARKLE_ATS}
</dict>
</plist>
PLIST

# 签名身份优先用固定的开发证书，而不是 ad-hoc。
# 原因：ad-hoc 签名的「设计要求」就是 cdhash，而 cdhash 每次编译都会变，
# macOS 因此把每个新构建都当成另一个 App —— 登录 cookie 存在钥匙串里，
# 于是每编译运行一次就弹一次钥匙串授权框。换成固定证书后该要求稳定在
# identifier + 证书主体上，授权过第一次之后就不再打扰。
# 可用 SIGN_IDENTITY=... 覆盖；找不到证书时退回 ad-hoc（功能不受影响）。
if [ -z "${SIGN_IDENTITY:-}" ]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
    | grep -o '"\(Apple Development\|Developer ID Application\|Mac Developer\)[^"]*"' \
    | head -1 | tr -d '"')"
fi
if [ -n "$SIGN_IDENTITY" ]; then
  # 按由内到外顺序签名（避免 --deep 破坏 Sparkle 嵌套 XPC/Helper 权限）
  SPARKLE_FW="$APP_DIR/Contents/Frameworks/Sparkle.framework"
  if [ -d "$SPARKLE_FW" ]; then
    find "$SPARKLE_FW" -type d \( -name "*.xpc" -o -name "*.app" \) -print0 | while IFS= read -r -d '' nested; do
      codesign --force --options runtime --sign "$SIGN_IDENTITY" "$nested"
    done
    codesign --force --sign "$SIGN_IDENTITY" "$SPARKLE_FW"
  fi
  if [ "$CONFIG" = "release" ]; then
    codesign --force --sign "$SIGN_IDENTITY" "$APP_DIR"
    echo "Signed with: $SIGN_IDENTITY"
  else
    if codesign --force --sign "$SIGN_IDENTITY" "$APP_DIR"; then
      echo "Signed with: $SIGN_IDENTITY"
    else
      codesign --force --sign - "$APP_DIR"
      echo "Signed ad-hoc (开发证书签名失败，仅 debug 回退)"
    fi
  fi
else
  codesign --force --sign - "$APP_DIR"
  echo "Signed ad-hoc (未找到开发证书)"
fi
echo "Built: $APP_DIR"

# 历史版本归档：默认不做。任何版本都能用
#   git checkout vX.Y.Z && NO_OPEN=1 ./scripts/build_app.sh release
# 原样重建出来（实测约 20 秒），本地再堆一份 .app zip 只会白占空间；
# 正式发布的版本由 GitHub Releases 留存。需要临时留档时设 KEEP_ARCHIVE=1。
if [ "${KEEP_ARCHIVE:-0}" = "1" ]; then
  ARCHIVE_DIR="dist/archive/$VERSION"
  mkdir -p "$ARCHIVE_DIR"
  ARCHIVE="$ARCHIVE_DIR/$APP_NAME-v$VERSION.app.zip"
  ditto -c -k --keepParent "$APP_DIR" "$ARCHIVE"
  echo "Archived: $ARCHIVE"
else
  echo "Skipped archive (KEEP_ARCHIVE=1 可保留一份本地归档)"
fi

# 编译完成后自动打开最新的 App 方便查看（设 NO_OPEN=1 可跳过）。
# 先结束正在运行的旧实例，确保打开的是本次编译产物而不是旧二进制。
if [ "${NO_OPEN:-0}" != "1" ]; then
  pkill -f "$APP_DIR/Contents/MacOS/$APP_NAME" 2>/dev/null || true
  sleep 0.3
  open "$APP_DIR"
  echo "Opened: $APP_DIR"
fi
