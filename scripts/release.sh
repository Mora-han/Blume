#!/bin/bash
# 打包一个可被 Sparkle 自动更新的版本。
#
#   ./scripts/release.sh 1.7.3            # 只生成本地发布物（dist/release/）
#   ./scripts/release.sh 1.7.3 --publish  # 同时用 gh 上传 GitHub Release 并更新 docs/appcast.xml
#
# 产物：
#   dist/release/Blume-<version>.zip   替换用更新包（appcast 指向它）
#   dist/release/appcast.xml                    更新源（EdDSA 签名，放到 docs/ 后即可作为 SUFeedURL）
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${1:-}"
PUBLISH="${2:-}"
if [ -z "$VERSION" ]; then
  echo "用法: ./scripts/release.sh <version> [--publish]" >&2
  exit 1
fi
if ! printf '%s' "$VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+([+-][0-9A-Za-z.-]+)?$'; then
  echo "版本号格式非法：$VERSION（需要 semver，例如 1.12.78）" >&2
  exit 1
fi

BIN_DIR="$("./scripts/sparkle_tools.sh")"
RELEASE_DIR="dist/release"
ZIP_NAME="Blume-${VERSION}.zip"

echo "==> 构建 $VERSION"
printf '%s' "$VERSION" > version.txt
NO_OPEN=1 ./scripts/build_app.sh release

echo "==> 打包 zip"
mkdir -p "$RELEASE_DIR"
ditto -c -k --sequesterRsrc --keepParent "dist/Blume.app" "$RELEASE_DIR/$ZIP_NAME"

echo "==> 生成 / 更新 appcast（EdDSA 签名）"
# 仅对本次发布目录生成条目，避免把 dist/release 里历史版本的 zip 下载前缀覆盖成最新 tag
STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT
cp "$RELEASE_DIR/$ZIP_NAME" "$STAGE_DIR/$ZIP_NAME"
if [ -f "$RELEASE_DIR/${ZIP_NAME%.zip}.md" ]; then
  cp "$RELEASE_DIR/${ZIP_NAME%.zip}.md" "$STAGE_DIR/"
fi
"$BIN_DIR/generate_appcast" "$STAGE_DIR" \
  --download-url-prefix "https://github.com/Mora-han/BilibiliClient/releases/download/v${VERSION}/"
cp "$STAGE_DIR/appcast.xml" "$RELEASE_DIR/appcast.xml"

echo "==> 本地发布物："
ls -lh "$RELEASE_DIR"/appcast.xml "$RELEASE_DIR/$ZIP_NAME"

if [ "$PUBLISH" = "--publish" ]; then
  echo "==> 上传 GitHub Release v$VERSION"
  if ! command -v gh >/dev/null; then
    echo "错误：未安装 gh（brew install gh），中止 --publish 以免写出指向不存在资产的 appcast.xml。" >&2
    exit 1
  fi
  gh release create "v$VERSION" "$RELEASE_DIR/$ZIP_NAME" \
    --title "v$VERSION" --notes "见 docs/appcast.xml"
  echo "==> 更新 docs/appcast.xml（本地 raw 地址即 SUFeedURL）"
  mkdir -p docs
  cp "$RELEASE_DIR/appcast.xml" docs/appcast.xml
  echo "别忘了：git add docs/appcast.xml && git commit && git push（feed 才能生效）"
fi

echo
echo "提示：App 的 SUFeedURL 默认指向"
echo "  https://raw.githubusercontent.com/Mora-han/BilibiliClient/main/docs/appcast.xml"
