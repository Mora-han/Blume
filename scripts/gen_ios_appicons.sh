#!/bin/bash
# iOS App 图标：用 Icon Composer 的**图层素材**合成平面 PNG，完全不经过 `.icon` 打包。
#
#   ./scripts/gen_ios_appicons.sh
#
# ── 为什么彻底弃用 `.icon` ──
#
# `.icon` 是 iOS 26 的新格式。它的 icon.json 里带着激活的
# `glass`、`shadow`（opacity 0.5）、`translucency`（0.3）和 `fill: system-light`
# （底色由系统给）。actool 会把这些效果**烘进**渲染出的像素，连圆角遮罩都画死在图里。
# iOS 15/16 没有这套渲染管线，拿到这种图判图标无效，
# `setAlternateIconName` 回 permErr（OSStatus -54）。
#
# 所以这里回到最古老也最稳的官方做法：**一张平铺的 PNG，圆角由系统去切**。
#   - 美术资源仍留在 `assets/*.icon/Assets/`（Icon Composer 照常维护）；
#   - 合成本脚本自己做：底色 + 图层 alpha 叠加 + 图层填充色，
#     **不带**玻璃、阴影、半透明、圆角；
#   - 输出标准 appiconset（assets/AppIcons.xcassets）与包根散图（assets/AppIconFiles）。
set -euo pipefail

cd "$(dirname "$0")/.."

CATALOG="assets/AppIcons.xcassets"
ICON_FILES_ROOT="assets/AppIconFiles"

# name|source|底色|用途
# 底色取 icon.json 里基础层（无 appearance 变体）的 fill。
ICONS=(
  "Bilibiliclient|assets/Bilibiliclient.icon|#E1588B|主图标（经典）"
  "BilibiliclientLight|assets/BilibiliclientLight.icon|#FBFBFB|备用图标（浅色）"
)

python3 - "$CATALOG" "$ICON_FILES_ROOT" "${ICONS[@]}" <<'PY'
import json
import os
import shutil
import sys

from PIL import Image

catalog, icon_files_root = sys.argv[1], sys.argv[2]
items = sys.argv[3:]

# 官方 appiconset 的完整尺寸表（iPhone / iPad / App Store）。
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

# 包根散图：iOS 15 的旧管线按 CFBundleIconFiles 的基名 + 倍率去找这些名字。
LOOSE = [
    "20x20@2x", "20x20@3x", "29x29@2x", "29x29@3x",
    "40x40@2x", "40x40@3x", "60x60@2x", "60x60@3x",
    "76x76@2x~ipad", "83.5x83.5@2x~ipad", "1024x1024",
    "20x20@2x~ipad", "29x29@2x~ipad",
]


def hex_rgb(value):
    value = value.lstrip("#")
    return tuple(int(value[i:i + 2], 16) for i in (0, 2, 4))


def p3_to_srgb(r, g, b):
    """Display-P3 -> sRGB（icon.json 里的填充色是 P3 空间）。"""
    def lin(v):
        return v / 12.92 if v <= 0.04045 else ((v + 0.055) / 1.055) ** 2.4

    def gam(v):
        v = max(0.0, min(1.0, v))
        return v * 12.92 if v <= 0.0031308 else 1.055 * (v ** (1 / 2.4)) - 0.055

    lr, lg, lb = lin(r), lin(g), lin(b)
    # P3 -> XYZ -> sRGB 线性矩阵
    x = 0.4865709 * lr + 0.2656677 * lg + 0.1982173 * lb
    y = 0.2289746 * lr + 0.6917385 * lg + 0.0792869 * lb
    z = 0.0000000 * lr + 0.0451134 * lg + 1.0439444 * lb
    sr = 3.2404542 * x - 1.5371385 * y - 0.4985314 * z
    sg = -0.9692660 * x + 1.8760108 * y + 0.0415560 * z
    sb = 0.0556434 * x - 0.2040259 * y + 1.0572252 * z
    return gam(sr), gam(sg), gam(sb)


def parse_color(spec):
    """解析 icon.json 里的颜色字符串，返回 (r, g, b, a) 0-255。"""
    if spec.startswith("display-p3:"):
        parts = [float(x) for x in spec.split(":", 1)[1].split(",")]
        r, g, b = p3_to_srgb(*parts[:3])
        a = parts[3] if len(parts) > 3 else 1.0
        return (round(r * 255), round(g * 255), round(b * 255), round(a * 255))
    if spec.startswith("extended-gray:"):
        parts = [float(x) for x in spec.split(":", 1)[1].split(",")]
        v = round(parts[0] * 255)
        a = parts[1] if len(parts) > 1 else 1.0
        return (v, v, v, round(a * 255))
    if spec.startswith("#"):
        rgb = hex_rgb(spec)
        return rgb + (255,)
    return None


def layer_tint(layer):
    """图层的填充色：只取基础变体（无 appearance），忽略 dark / tinted。

    渐变按起点色近似 —— 图标本来就靠图案辨识，渐变方向对成品观感影响极小，
    而完整实现渐变插值不值得：我们要的是「平面、无特效」的经典图标。
    """
    for specialization in layer.get("fill-specializations") or []:
        if specialization.get("appearance"):
            continue
        value = specialization.get("value") or {}
        if "solid" in value:
            return parse_color(value["solid"])
        gradient = value.get("linear-gradient")
        if gradient:
            return parse_color(gradient[0])
    return None


def compose(icon_dir, base_color):
    """把图层压成一张 1024 平面图：无玻璃、无阴影、无半透明、无圆角。"""
    with open(os.path.join(icon_dir, "icon.json")) as f:
        meta = json.load(f)

    canvas = Image.new("RGB", (1024, 1024), hex_rgb(base_color))

    for group in meta.get("groups", []):
        # icon.json 的 layers 顺序是**自下而上**（第一个是最底层），
        # 贴图必须反序，否则前景会被背景盖住。
        for layer in reversed(group.get("layers", [])):
            if layer.get("hidden"):
                continue
            image_name = layer.get("image-name")
            if not image_name:
                continue
            art_path = os.path.join(icon_dir, "Assets", image_name)
            if not os.path.isfile(art_path):
                continue

            art = Image.open(art_path).convert("RGBA")
            position = layer.get("position") or {}
            scale = float(position.get("scale") or 1.0)
            if scale != 1.0:
                art = art.resize(
                    (max(1, round(art.width * scale)), max(1, round(art.height * scale))),
                    Image.LANCZOS,
                )

            tint = layer_tint(layer)
            if tint:
                # 用图层自身的 alpha 当蒙版，染成填充色（忽略其内部像素的颜色）；
                # 填充色自带的不透明度也要乘进来（浅色版的灰框是半透明的）。
                tinted = Image.new("RGBA", art.size, tint[:3] + (255,))
                alpha = art.getchannel("A")
                if tint[3] < 255:
                    alpha = alpha.point(lambda v: v * tint[3] // 255)
                tinted.putalpha(alpha)
                art = tinted

            translation = position.get("translation-in-points") or [0, 0]
            offset = (
                (canvas.width - art.width) // 2 + round(translation[0]),
                (canvas.height - art.height) // 2 + round(translation[1]),
            )
            canvas.paste(art, offset, art)

    return canvas


shutil.rmtree(catalog, ignore_errors=True)
shutil.rmtree(icon_files_root, ignore_errors=True)
os.makedirs(catalog, exist_ok=True)
with open(os.path.join(catalog, "Contents.json"), "w") as f:
    json.dump({"info": {"author": "xcode", "version": 1}}, f, indent=2)

for item in items:
    name, source, base_color, role = item.split("|")
    master = compose(source, base_color)

    set_dir = os.path.join(catalog, f"{name}.appiconset")
    os.makedirs(set_dir, exist_ok=True)

    entries, rendered = [], {}
    for idiom, size, scale, px in SPEC:
        suffix = "~ipad" if idiom == "ipad" else ""
        filename = f"{size}@{scale}{suffix}.png"
        image = master.resize((px, px), Image.LANCZOS)
        # RGB：App 图标不能带 alpha。
        image.save(os.path.join(set_dir, filename), "PNG")
        rendered[f"{size}@{scale}{suffix}"] = image
        entries.append({"filename": filename, "idiom": idiom, "scale": scale, "size": size})

    with open(os.path.join(set_dir, "Contents.json"), "w") as f:
        json.dump({"images": entries, "info": {"author": "xcode", "version": 1}}, f, indent=2)

    slot = "alternate" if name.endswith("Light") else "primary"
    loose_dir = os.path.join(icon_files_root, slot)
    os.makedirs(loose_dir, exist_ok=True)
    written = 0
    for key in LOOSE:
        image = rendered.get(key)
        if image is None:
            continue
        image.save(os.path.join(loose_dir, f"{name}{key}.png"), "PNG")
        written += 1

    print(f"{name}: {len(entries)} 个尺寸 + {written} 张散图（{role}）")

master_dir = os.path.join(icon_files_root, "preview")
os.makedirs(master_dir, exist_ok=True)
PY

echo "生成完毕：$CATALOG / $ICON_FILES_ROOT"
