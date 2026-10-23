#!/bin/bash
# 把图标散图与 CFBundleIconFiles 补进已构建的 .app（iOS 15 / 16 换图标必需）。
#
#   ./scripts/ios_app_icons.sh <App.app> [--platform iphoneos|iphonesimulator] [--resign ID]
#
# ── 这一步在补什么 ──
#
# iOS 15 / 16 的图标服务走旧管线：读 CFBundleIcons / CFBundleIcons~ipad 里
# CFBundlePrimaryIcon 与 CFBundleAlternateIcons 的 CFBundleIconFiles，
# 按**基名 + 设备倍率**去包根找散图（<基名>@2x.png / @3x.png / @2x~ipad.png）。
#
# 而 actool 在部署目标 15.0 下只产 60x60@2x 与 76x76@2x~ipad 两张散图，
# 备用图标更是一张都不产。所以 setAlternateIconName 在 3x 机型上找不到
# <基名>@3x.png，回 permErr（OSStatus -54）。
#
# 散图由 scripts/gen_ios_appicons.sh 生成（受版本控制）：
#   assets/AppIconFiles/primary/   主图标的散图
#   assets/AppIconFiles/alternate/ 备用图标的散图
# 本脚本只搬运 + 按实际文件写清单 + 自检，不依赖 actool。
set -euo pipefail

cd "$(dirname "$0")/.."

PRIMARY_ICON_NAME="Bilibiliclient"
ALTERNATE_ICON_NAME="BilibiliclientLight"
ICON_FILES_ROOT="assets/AppIconFiles"

APP_DIR=""
PLATFORM="iphoneos"
RESIGN_IDENTITY=""
while [ $# -gt 0 ]; do
  case "$1" in
    --platform) PLATFORM="$2"; shift 2 ;;
    # 作为 Xcode 的 post-build 阶段跑时包已签过名，改完必须用同一身份重签。
    --resign)   RESIGN_IDENTITY="${2:-}"; shift 2 ;;
    -h|--help)  sed -n '2,20p' "$0"; exit 0 ;;
    *)          APP_DIR="$1"; shift ;;
  esac
done

if [ -z "$APP_DIR" ] || [ ! -d "$APP_DIR" ]; then
  echo "用法：$0 <App.app> [--platform iphoneos|iphonesimulator] [--resign ID]" >&2
  exit 1
fi
if [ ! -d "$ICON_FILES_ROOT/primary" ] || [ ! -d "$ICON_FILES_ROOT/alternate" ]; then
  echo "缺少 ${ICON_FILES_ROOT}，先跑：./scripts/gen_ios_appicons.sh" >&2
  exit 1
fi

copied=0
for dir in "$ICON_FILES_ROOT/primary" "$ICON_FILES_ROOT/alternate"; do
  for png in "$dir"/*.png; do
    [ -f "$png" ] || continue
    cp "$png" "$APP_DIR/"
    copied=$((copied + 1))
  done
done
echo "图标散图：$copied 张"

python3 - "$APP_DIR" "$PRIMARY_ICON_NAME" "$ALTERNATE_ICON_NAME" <<'PY'
import io
import os
import plistlib
import re
import sys

app_dir, primary_name, alternate_name = sys.argv[1:4]
info_path = os.path.join(app_dir, "Info.plist")
with open(info_path, "rb") as f:
    info = plistlib.load(f)

# 基名从**实际落进包里**的文件反推：<图标名><尺寸>@<倍率>[@~ipad].png -> 基名。
# 清单永远与包内容一致，不会出现「清单写了但没有文件」。
pattern = re.compile(r"^(.+?)(\d+(?:\.\d+)?x\d+(?:\.\d+)?)@\d+x(~ipad)?\.png$")


def bases_for(icon_name, ipad):
    found = set()
    for filename in os.listdir(app_dir):
        match = pattern.match(filename)
        if not match:
            continue
        name, size, ipad_suffix = match.group(1), match.group(2), bool(match.group(3))
        if name != icon_name or ipad_suffix != ipad:
            continue
        found.add(size)
    return sorted(found, key=lambda value: float(value.split("x")[0]))


changed = []
for key, ipad in (("CFBundleIcons", False), ("CFBundleIcons~ipad", True)):
    block = info.get(key)
    if not block:
        continue

    primary = block.get("CFBundlePrimaryIcon") or {}
    primary_files = [f"{primary_name}{size}" for size in bases_for(primary_name, ipad)]
    if primary_files and primary.get("CFBundleIconFiles") != primary_files:
        primary["CFBundleIconFiles"] = primary_files
        block["CFBundlePrimaryIcon"] = primary
        changed.append(f"{key}/CFBundlePrimaryIcon")

    alternates = block.get("CFBundleAlternateIcons") or {}
    alternate_files = [f"{alternate_name}{size}" for size in bases_for(alternate_name, ipad)]
    for name, entry in alternates.items():
        if not isinstance(entry, dict) or not alternate_files:
            continue
        if entry.get("CFBundleIconFiles") != alternate_files:
            entry["CFBundleIconFiles"] = alternate_files
            changed.append(f"{key}/CFBundleAlternateIcons/{name}")

# 内容没变就不写：post-build 每次都跑，保持字节稳定，别动已签好的包。
with open(info_path, "rb") as f:
    original = f.read()
buffer = io.BytesIO()
plistlib.dump(info, buffer, sort_keys=True)
if buffer.getvalue() != original:
    with open(info_path, "wb") as f:
        f.write(buffer.getvalue())
print("补全图标清单：" + ("、".join(changed) if changed else "无改动（已完整）"))
PY

python3 - "$APP_DIR" <<'PY'
import os
import plistlib
import sys

app_dir = sys.argv[1]
with open(os.path.join(app_dir, "Info.plist"), "rb") as f:
    info = plistlib.load(f)

problems = []
for key in ("CFBundleIcons", "CFBundleIcons~ipad"):
    block = info.get(key)
    if not block:
        continue
    groups = {
        "CFBundlePrimaryIcon": block.get("CFBundlePrimaryIcon") or {},
        "CFBundleAlternateIcons": block.get("CFBundleAlternateIcons") or {},
    }
    for kind, group in groups.items():
        for name, entry in group.items():
            if not isinstance(entry, dict):
                continue
            for base in entry.get("CFBundleIconFiles") or []:
                candidates = [f"{base}@2x.png", f"{base}@3x.png", f"{base}.png"]
                if key.endswith("~ipad"):
                    candidates.append(f"{base}@2x~ipad.png")
                if not any(os.path.isfile(os.path.join(app_dir, c)) for c in candidates):
                    problems.append(f"{key}/{kind}/{name}: 缺 {base} 的散图")

if problems:
    print("错误：图标散图不全，iOS 15 换图标仍会报 -54：", file=sys.stderr)
    for problem in problems:
        print("  " + problem, file=sys.stderr)
    sys.exit(1)
print("图标自检：OK")
PY

if [ -n "$RESIGN_IDENTITY" ]; then
  if [ "$RESIGN_IDENTITY" = "-" ]; then
    codesign --force --sign - "$APP_DIR"
  else
    codesign --force --sign "$RESIGN_IDENTITY" \
      --preserve-metadata=entitlements,flags,identifier "$APP_DIR"
  fi
  echo "已重签：${RESIGN_IDENTITY}"
fi
