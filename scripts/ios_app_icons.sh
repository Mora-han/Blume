#!/bin/bash
# iOS App 图标补全：让 iOS 15 / 16 的「换图标」真正可用。
#
#   ./scripts/ios_app_icons.sh <App.app> [--platform iphoneos|iphonesimulator]
#   ./scripts/ios_app_icons.sh --refresh-assets [--platform iphoneos]
#
# ── 为什么需要它（iOS 15 报「未能完成操作（OSStatus 错误 -54）」的根因）──
#
# iOS 15 的图标服务走**旧管线**：读 `CFBundleIcons` / `CFBundleIcons~ipad` 里
# `CFBundlePrimaryIcon` 与 `CFBundleAlternateIcons` 的 `CFBundleIconFiles`，
# 按里面的**基名 + 设备倍率**去包根找散图（`<基名>@2x.png` / `<基名>@3x.png` /
# `<基名>@2x~ipad.png`）。找不到就抛 permErr，即 -54。
#
# 两个坑叠在一起：
#   1) actool 在 `--minimum-deployment-target >= 11.0` 下**只**产 60x60@2x 与
#      76x76@2x~ipad 两张散图（实测分水岭：10.3 出全套 14 张含 @3x，11.0 起只剩 2 张）。
#      3x 机型要 `@3x`，包里没有 → -54。
#   2) `--alternate-app-icon` 只往 Assets.car 里写一张 rendition，**不**产散图、
#      也**不**给 CFBundleAlternateIcons 写 CFBundleIconFiles。
#      以前的补丁只补了 `60x60` 一个基名（且不含 @3x），所以 3x 机型依旧失败。
#
# ── 做法 ──
#   * `--refresh-assets` 把两份 `.icon` 各自按 10.3 编一趟，把 actool 自己给的
#     **全套散图**落到受版本控制的 `assets/AppIconFiles/{primary,alternate}/`，
#     并把备用图标的老式 iconset 刷成 `assets/AppIconAlt.xcassets`
#     （car 里存多尺寸 rendition，而不是新式的一张 1024）。
#   * 普通模式：把那两套散图拷进 `.app` 根目录，按同一份清单补全四种组合的
#     `CFBundleIconFiles`（主/备 × iPhone/iPad），最后逐个基名自检文件存在。
#     全程不依赖 actool，所以 Xcode 的 post-build phase 也能直接调。
set -euo pipefail

cd "$(dirname "$0")/.."

PRIMARY_ICON_NAME="Bilibiliclient"
PRIMARY_ICON_SOURCE="assets/Bilibiliclient.icon"
ALTERNATE_ICON_NAME="BilibiliclientLight"
ALTERNATE_ICON_SOURCE="assets/BilibiliclientLight.icon"
ALT_CATALOG="assets/AppIconAlt.xcassets"
ICON_FILES_ROOT="assets/AppIconFiles"
ACTOOL="${ACTOOL:-$(xcrun --find actool)}"

# 10.3 是 actool 还会输出「全套老式散图」的最高部署目标来得稳的一档；
# 11.0 起它就只留 2 张，正是 iOS 15 换图标失败的来源。
LEGACY_TARGET="10.3"

APP_DIR=""
PLATFORM="iphoneos"
REFRESH_ASSETS=0
RESIGN_IDENTITY=""
while [ $# -gt 0 ]; do
  case "$1" in
    --refresh-assets) REFRESH_ASSETS=1; shift ;;
    --platform)       PLATFORM="$2"; shift 2 ;;
    # 作为 Xcode 的 post-build 阶段跑时，包已经签过名了：改完必须用同一身份重签，
    # 否则真机上会被判「签名与内容不符」而拒绝启动。
    --resign)         RESIGN_IDENTITY="${2:-}"; shift 2 ;;
    -h|--help)        sed -n '2,14p' "$0"; exit 0 ;;
    *)                APP_DIR="$1"; shift ;;
  esac
done

# ─────────────────────────── 刷新受版本控制的素材 ───────────────────────────
if [ "$REFRESH_ASSETS" = "1" ]; then
  PM_DIR="$(mktemp -d)"
  AL_DIR="$(mktemp -d)"
  trap 'rm -rf "$PM_DIR" "$AL_DIR"' EXIT

  harvest() {
    local name="$1" source="$2" out="$3"
    "$ACTOOL" --compile "$out" \
      --platform "$PLATFORM" \
      --minimum-deployment-target "$LEGACY_TARGET" \
      --app-icon "$name" \
      --output-partial-info-plist "$out/partial.plist" \
      "$source" >/dev/null
    test -f "$out/partial.plist"
  }

  harvest "$PRIMARY_ICON_NAME" "$PRIMARY_ICON_SOURCE" "$PM_DIR"
  harvest "$ALTERNATE_ICON_NAME" "$ALTERNATE_ICON_SOURCE" "$AL_DIR"

  for pair in "primary:$PM_DIR" "alternate:$AL_DIR"; do
    slug="${pair%%:*}"
    dir="${pair##*:}"
    rm -rf "$ICON_FILES_ROOT/$slug"
    mkdir -p "$ICON_FILES_ROOT/$slug"
    cp "$dir"/*.png "$ICON_FILES_ROOT/$slug/"
    # actool 的清单是「这套图标当主图标时系统该找哪些文件」的权威答案，
    # 存一份随素材一起版本控制，补 plist 时直接读，不再重算。
    cp "$dir/partial.plist" "$ICON_FILES_ROOT/$slug/iconfiles.plist"
  done

  python3 - "$ALT_CATALOG" "$ALTERNATE_ICON_NAME" "$ICON_FILES_ROOT/alternate" <<'PY'
import json, os, shutil, sys

catalog, name, src = sys.argv[1:4]
set_dir = os.path.join(catalog, f"{name}.appiconset")
shutil.rmtree(catalog, ignore_errors=True)
os.makedirs(set_dir, exist_ok=True)

# 显式登记，不从像素反推：~ipad 后缀与 83.5x83.5 这种非整数尺寸反推必错。
spec = [
    ("iphone", "20x20", "2x"), ("iphone", "20x20", "3x"),
    ("iphone", "29x29", "2x"), ("iphone", "29x29", "3x"),
    ("iphone", "40x40", "2x"), ("iphone", "40x40", "3x"),
    ("iphone", "60x60", "2x"), ("iphone", "60x60", "3x"),
    ("ipad", "20x20", "2x"), ("ipad", "29x29", "2x"),
    ("ipad", "40x40", "2x"), ("ipad", "76x76", "2x"),
    ("ipad", "83.5x83.5", "2x"),
    ("ios-marketing", "1024x1024", "1x"),
]

images = []
for idiom, size, scale in spec:
    suffix = "~ipad" if idiom == "ipad" else ""
    filename = f"{size}@{scale}{suffix}.png"
    src_path = os.path.join(src, f"{name}{filename}")
    if not os.path.isfile(src_path):
        continue
    shutil.copy(src_path, os.path.join(set_dir, filename))
    images.append({"filename": filename, "idiom": idiom, "scale": scale, "size": size})

with open(os.path.join(set_dir, "Contents.json"), "w") as f:
    json.dump({"images": images, "info": {"author": "xcode", "version": 1}}, f, indent=2)
with open(os.path.join(catalog, "Contents.json"), "w") as f:
    json.dump({"info": {"author": "xcode", "version": 1}}, f, indent=2)
print(f"刷新 {set_dir}：{len(images)} 张")
PY

  echo "素材已刷新：${ICON_FILES_ROOT}、${ALT_CATALOG}"
  [ -z "$APP_DIR" ] && exit 0
fi

# ─────────────────────────── 补进 .app ───────────────────────────
if [ -z "$APP_DIR" ]; then
  echo "用法：$0 <App.app> [--platform iphoneos|iphonesimulator]" >&2
  echo "      $0 --refresh-assets [--platform iphoneos]" >&2
  exit 1
fi
if [ ! -d "$APP_DIR" ]; then
  echo "找不到 $APP_DIR" >&2
  exit 1
fi
if [ ! -d "$ICON_FILES_ROOT/primary" ] || [ ! -d "$ICON_FILES_ROOT/alternate" ]; then
  echo "缺少 ${ICON_FILES_ROOT}，先跑：$0 --refresh-assets" >&2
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
echo "iOS 图标散图：$copied 张"

python3 - "$APP_DIR" "$ICON_FILES_ROOT/primary/iconfiles.plist" \
         "$ICON_FILES_ROOT/alternate/iconfiles.plist" \
         "$PRIMARY_ICON_NAME" "$ALTERNATE_ICON_NAME" <<'PY'
import io, os, plistlib, sys

app_dir, primary_path, alternate_path, primary_name, alternate_name = sys.argv[1:6]
info_path = os.path.join(app_dir, "Info.plist")
with open(info_path, "rb") as f:
    info = plistlib.load(f)
with open(primary_path, "rb") as f:
    primary = plistlib.load(f)
with open(alternate_path, "rb") as f:
    alternate = plistlib.load(f)

changed = []
for key in ("CFBundleIcons", "CFBundleIcons~ipad"):
    block = info.get(key)
    if not block:
        continue
    # 主图标：直接把 actool 的权威条目整体换上（含 CFBundleIconFiles 与 CFBundleIconName）。
    authoritative_primary = primary.get(key, {}).get("CFBundlePrimaryIcon")
    if authoritative_primary:
        if block.get("CFBundlePrimaryIcon") != authoritative_primary:
            block["CFBundlePrimaryIcon"] = dict(authoritative_primary)
            changed.append(f"{key}/CFBundlePrimaryIcon/{primary_name}")

    # 备用图标：系统要求「名字 + 文件清单」，名字是 plist 的键，文件清单取同一族主图标的清单。
    alternates = block.get("CFBundleAlternateIcons") or {}
    files = (alternate.get(key, {}).get("CFBundlePrimaryIcon") or {}).get("CFBundleIconFiles")
    for name, entry in alternates.items():
        if not isinstance(entry, dict):
            continue
        if files and entry.get("CFBundleIconFiles") != files:
            entry["CFBundleIconFiles"] = list(files)
            changed.append(f"{key}/CFBundleAlternateIcons/{name}")

# 内容没变就不写：post-build 阶段每次都会跑，保持 Info.plist 字节稳定，
# 才不会把已经签好的包弄成「内容变了但签名没跟着变」。
with open(info_path, "rb") as f:
    original = f.read()
buf = io.BytesIO()
plistlib.dump(info, buf, sort_keys=True)
if buf.getvalue() != original:
    with open(info_path, "wb") as f:
        f.write(buf.getvalue())
print("补全图标清单：" + ("、".join(changed) if changed else "无改动（已完整）"))
PY

python3 - "$APP_DIR" <<'PY'
import os, plistlib, sys

app_dir = sys.argv[1]
with open(os.path.join(app_dir, "Info.plist"), "rb") as f:
    info = plistlib.load(f)

problems = []
for key in ("CFBundleIcons", "CFBundleIcons~ipad"):
    block = info.get(key)
    if not block:
        continue
    groups = {"CFBundlePrimaryIcon": block.get("CFBundlePrimaryIcon") or {},
              "CFBundleAlternateIcons": block.get("CFBundleAlternateIcons") or {}}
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
    for p in problems:
        print("  " + p, file=sys.stderr)
    sys.exit(1)
print("iOS 图标自检：OK")
PY

# ─────────────────────────── 重签（供 Xcode post-build 用） ───────────────────────────
if [ -n "$RESIGN_IDENTITY" ]; then
  if [ "$RESIGN_IDENTITY" = "-" ]; then
    codesign --force --sign - "$APP_DIR"
  else
    codesign --force --sign "$RESIGN_IDENTITY" \
      --preserve-metadata=entitlements,flags,identifier "$APP_DIR"
  fi
  echo "已重签：${RESIGN_IDENTITY}"
fi
