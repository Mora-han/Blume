#!/bin/bash
# iOS App 图标：从 Icon Composer 素材生成官方经典 appiconset。
#
#   ./scripts/gen_ios_appicons.sh          # 全量重新生成
#
# ── 为什么不再直接用 Icon Composer 的 `.icon` ──
#
# Xcode 27 把 `.icon` 编进 Assets.car 时，只写**一张 1024 的新式 rendition**，
# 并把 car 标成 StorageVersion 17 / CoreUIVersion 1010。iOS 17+ 读得懂，
# 但 iOS 15 / 16 的 CoreUI 老得多，读到这种 rendition 直接判图标无效 ——
# `setAlternateIconName` 于是回 permErr（OSStatus -54），报文只有一句
# 「未能完成操作（OSStatus 错误 -54）」，和「文件缺失」的表现一模一样，
# 所以前两次往包里补散图都没能修好。
#
# 官方经典做法是 **appiconset**：每个尺寸一张 PNG，编进 car 后是一组老式
# rendition，从 iOS 7 到 26 都能读。这里把两份 `.icon` 用 actool 渲染成
# 全尺寸 PNG，再组装成 `assets/AppIcons.xcassets` 里两个 appiconset：
#
#   Bilibiliclient      主图标（经典：粉底白 logo）
#   BilibiliclientLight 备用图标（浅底粉 logo，设置里可切换）
#
# 同时按 Apple 的图标规范去掉 alpha 通道：带透明度的 App 图标在部分系统版本上
# 会被拒（「App icons should not have alpha」），而这里的素材本身已经铺满画布，
# 去掉 alpha 不改变任何可见像素。
set -euo pipefail

cd "$(dirname "$0")/.."

CATALOG="assets/AppIcons.xcassets"
ACTOOL="${ACTOOL:-$(xcrun --find actool)}"
# 和 build_ios_app.sh 同一档：只要 actool 愿意在这一档输出全尺寸散图即可，
# 生成的是母版 PNG，与最终包的部署目标无关。
RENDER_TARGET="10.3"
PLATFORM="iphoneos"

# name|source|slug|role
ICONS=(
  "Bilibiliclient|assets/Bilibiliclient.icon|primary|主图标（经典）"
  "BilibiliclientLight|assets/BilibiliclientLight.icon|alternate|备用图标（浅色）"
)

RENDER_ROOT="$(mktemp -d)"
trap 'rm -rf "$RENDER_ROOT"' EXIT

for item in "${ICONS[@]}"; do
  IFS='|' read -r name source slug role <<< "$item"
  out="$RENDER_ROOT/$name"
  mkdir -p "$out"
  echo "渲染 ${name}（${role}）…"
  "$ACTOOL" --compile "$out" \
    --platform "$PLATFORM" \
    --minimum-deployment-target "$RENDER_TARGET" \
    --app-icon "$name" \
    --output-partial-info-plist "$out/partial.plist" \
    "$source" >/dev/null
  test -f "$out/partial.plist" || { echo "actool 没有产出 $name 的清单" >&2; exit 1; }
done

python3 - "$CATALOG" "$RENDER_ROOT" "${ICONS[@]}" <<'PY'
import json, os, shutil, sys
from PIL import Image

catalog, render_root = sys.argv[1], sys.argv[2]
items = sys.argv[3:]

# 官方 appiconset 的**完整**尺寸表（iPhone / iPad / App Store）。
# 全部由 1024 母版缩放生成，而不是只挑 actool 恰好渲染出来的那些：
# iPad 的 1x 档（20/29/40/76）actool 在 10.3 目标下不产，靠它挑就会缺项。
SPEC = [
    ("iphone", "20x20", "2x", 40), ("iphone", "20x20", "3x", 60),
    ("iphone", "29x29", "2x", 58), ("iphone", "29x29", "3x", 87),
    ("iphone", "40x40", "2x", 80), ("iphone", "40x40", "3x", 120),
    ("iphone", "60x60", "2x", 120), ("iphone", "60x60", "3x", 180),
    ("ipad", "20x20", "1x", 20), ("ipad", "20x20", "2x", 40),
    ("ipad", "29x29", "1x", 29), ("ipad", "29x29", "2x", 58),
    ("ipad", "40x40", "1x", 40), ("ipad", "40x40", "2x", 80),
    ("ipad", "76x76", "1x", 76), ("ipad", "76x76", "2x", 152),
    ("ipad", "83.5x83.5", "2x", 167),
    ("ios-marketing", "1024x1024", "1x", 1024),
]

shutil.rmtree(catalog, ignore_errors=True)
os.makedirs(catalog, exist_ok=True)
with open(os.path.join(catalog, "Contents.json"), "w") as f:
    json.dump({"info": {"author": "xcode", "version": 1}}, f, indent=2)

for item in items:
    name, source, slug, role = item.split("|")
    set_dir = os.path.join(catalog, f"{name}.appiconset")
    os.makedirs(set_dir, exist_ok=True)

    master_path = os.path.join(render_root, name, f"{name}1024x1024.png")
    if not os.path.isfile(master_path):
        sys.exit(f"{name}: 拿不到 1024 母版（{master_path}）")
    master = Image.open(master_path).convert("RGB")

    entries = []
    for idiom, size, scale, px in SPEC:
        suffix = "~ipad" if idiom == "ipad" else ""
        dst_name = f"{size}@{scale}{suffix}.png"
        master.resize((px, px), Image.LANCZOS).save(os.path.join(set_dir, dst_name), "PNG")
        entries.append({"filename": dst_name, "idiom": idiom, "scale": scale, "size": size})

    with open(os.path.join(set_dir, "Contents.json"), "w") as f:
        json.dump({"images": entries, "info": {"author": "xcode", "version": 1}}, f, indent=2)
    print(f"{name}: {len(entries)} 个尺寸（{role}）")
PY

# ---- 包根散图：直接取 actool 自己的产物 ----
#
# iOS 15/16 换图标还要求包根有散图，文件名由 actool 决定
# （`<图标名>60x60@2x.png`、`<图标名>76x76@2x~ipad.png`，且它**不**产出 @1x~ipad）。
# 这里不再自己拼名字：actool 输出的每一张原样搬过去，清单也搬过去，
# 打包脚本只管往 .app 里拷。
ICON_FILES_ROOT="assets/AppIconFiles"
rm -rf "$ICON_FILES_ROOT"
for item in "${ICONS[@]}"; do
  IFS='|' read -r name source slug role <<< "$item"
  dst="$ICON_FILES_ROOT/$slug"
  mkdir -p "$dst"
  cp "$RENDER_ROOT/$name"/*.png "$dst/"
  cp "$RENDER_ROOT/$name/partial.plist" "$dst/iconfiles.plist"
  # 包根散图也要去 alpha：系统那条旧管线读的就是这些文件。
  python3 - "$dst" <<'PY'
import glob, os, sys
from PIL import Image
for path in glob.glob(os.path.join(sys.argv[1], "*.png")):
    im = Image.open(path)
    if im.mode != "RGBA":
        continue
    alpha = im.getchannel("A")
    if alpha.getextrema() != (255, 255):
        bg = Image.new("RGB", im.size, (255, 255, 255))
        bg.paste(im, mask=alpha)
        bg.save(path, "PNG")
    else:
        im.convert("RGB").save(path, "PNG")
PY
  echo "$slug: $(ls "$dst"/*.png | wc -l | tr -d ' ') 张散图 + 清单"
done

# 去掉 alpha 通道：Apple 要求 App 图标不透明；这里素材已铺满画布，
# 去 alpha 不改动任何可见像素，只是把 RGBA 存成 RGB。
python3 - "$CATALOG" <<'PY'
import glob, os, sys
from PIL import Image

total = flattened = 0
for path in glob.glob(os.path.join(sys.argv[1], "*.appiconset", "*.png")):
    total += 1
    im = Image.open(path)
    if im.mode == "RGBA":
        alpha = im.getchannel("A")
        if alpha.getextrema() != (255, 255):
            # 真的有透明像素：铺白底再合成，别丢内容。
            bg = Image.new("RGB", im.size, (255, 255, 255))
            bg.paste(im, mask=alpha)
            out = bg
        else:
            out = im.convert("RGB")
        out.save(path, "PNG")
        flattened += 1
print(f"去 alpha：{flattened}/{total} 张")
PY

echo "生成完毕：$CATALOG"
ls "$CATALOG"
