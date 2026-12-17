#!/usr/bin/env python3
"""生成安装盘（DMG）的背景图 dmg_background.png：暖色浅底，左边放 App、右边放 Applications，中间一支渐变箭头。"""
import os

from PIL import Image, ImageDraw, ImageFilter, ImageFont

WIDTH, HEIGHT = 660, 400
SIZE = (WIDTH, HEIGHT)
PAPER = (245, 242, 238)
CORAL = (235, 120, 90)
CORAL_SOFT = (245, 165, 130)

CJK_FONTS = [
    "/System/Library/Fonts/STHeiti Medium.ttc",
    "/System/Library/Fonts/Hiragino Sans GB.ttc",
    "/System/Library/Fonts/Supplemental/Songti.ttc",
    "/Library/Fonts/Arial Unicode.ttf",
]
MONO_FONTS = [
    "/System/Library/Fonts/Menlo.ttc",
    "/System/Library/Fonts/Monaco.dfont",
    "/System/Library/Fonts/Supplemental/Courier New.ttf",
]


def load_font(candidates, size):
    """取第一个能打开的字体；一个都没有就退回内置的点阵字体。"""
    for path in candidates:
        if not os.path.exists(path):
            continue
        try:
            return ImageFont.truetype(path, size)
        except Exception:
            continue
    fallback = ImageFont.load_default()
    return fallback


def blank():
    return Image.new("RGBA", SIZE, (0, 0, 0, 0))


def lerp(a, b, t):
    return int(a + t * (b - a))


def paper_gradient():
    """从上到下略微变深的暖白底。"""
    canvas = Image.new("RGBA", SIZE, (0, 0, 0, 0))
    pen = ImageDraw.Draw(canvas)
    for y in range(HEIGHT):
        t = y / HEIGHT
        tone = (int(245 - t * 12), int(242 - t * 16), int(238 - t * 20), 255)
        pen.line([(0, y), (WIDTH, y)], fill=tone)
    return canvas


def add_glow(base, center, radius, rgb, strength):
    """在 center 处叠一团柔和的圆形光晕。"""
    layer = blank()
    pen = ImageDraw.Draw(layer)
    cx, cy = center
    for r in range(radius, 0, -1):
        falloff = 1 - (r / radius) ** 2
        pen.ellipse([cx - r, cy - r, cx + r, cy + r], fill=(*rgb, int(strength * falloff)))
    return Image.alpha_composite(base, layer.filter(ImageFilter.GaussianBlur(radius // 3)))


def add_arrow(base, y, x_from, x_to):
    # 先垫一层模糊的投影
    shade = blank()
    ImageDraw.Draw(shade).line([(x_from, y + 3), (x_to, y + 3)], fill=(180, 140, 120, 30), width=8)
    base = Image.alpha_composite(base, shade.filter(ImageFilter.GaussianBlur(6)))

    layer = blank()
    pen = ImageDraw.Draw(layer)
    segments = 80
    shaft = x_to - x_from - 20
    for i in range(segments):
        t = i / segments
        colour = tuple(lerp(CORAL_SOFT[k], CORAL[k], t) for k in range(3))
        left = int(x_from + t * shaft)
        right = int(x_from + (i + 1) / segments * shaft)
        pen.line([(left, y), (right, y)], fill=(*colour, 220), width=3)

    tip = x_to - 8
    pen.polygon([(tip + 18, y), (tip - 2, y - 13), (tip - 2, y + 13)], fill=(*CORAL, 230))
    pen.polygon([(tip + 14, y - 1), (tip + 2, y - 8), (tip + 2, y - 1)], fill=(255, 180, 160, 70))
    return Image.alpha_composite(base, layer)


def text_width(pen, text, font):
    left, _, right, _ = pen.textbbox((0, 0), text, font=font)
    return right - left


def add_install_hint(base, arrow_y):
    """箭头下方的小代码框：被系统拦截时在终端里跑的那条命令。"""
    x, y, w, h = 265, arrow_y + 45, 370, 52
    card = blank()
    ImageDraw.Draw(card).rounded_rectangle([x, y, x + w, y + h], radius=6,
                                           fill=(60, 55, 50, 22), outline=(180, 160, 140, 50), width=1)
    base = Image.alpha_composite(base, card)
    pen = ImageDraw.Draw(base)

    small = load_font(CJK_FONTS, 10)
    mono = load_font(MONO_FONTS, 9)
    tiny = load_font(CJK_FONTS, 9)
    pen.text((x + 10, y + 6), "首次被拦截? 终端运行:", fill=(150, 130, 110, 180), font=small)
    pen.text((x + 10, y + 22), "sudo xattr -rd com.apple.quarantine", fill=(200, 120, 80, 200), font=mono)
    pen.text((x + 10, y + 36), "/Applications/Tokei.app", fill=(200, 120, 80, 160), font=mono)

    note = "详见 安装说明.txt"
    pen.text((x + w - text_width(pen, note, tiny) - 8, y + h - 14), note,
             fill=(160, 145, 130, 120), font=tiny)
    return base


def main():
    icon_row = 190
    img = paper_gradient()
    img = add_glow(img, (150, icon_row), 70, (255, 200, 170), 35)
    img = add_glow(img, (510, icon_row), 70, (200, 210, 240), 30)
    arrow_row = icon_row + 5
    img = add_arrow(img, arrow_row, 220, 440)

    pen = ImageDraw.Draw(img)
    heading = load_font(CJK_FONTS, 13)
    caption = "拖入 Applications 安装"
    pen.text(((WIDTH - text_width(pen, caption, heading)) // 2, arrow_row - 38), caption,
             fill=(120, 100, 90, 200), font=heading)

    img = add_install_hint(img, arrow_row)

    pen = ImageDraw.Draw(img)
    brand = "Tokei · AI Coding Usage Monitor"
    brand_font = load_font(CJK_FONTS, 10)
    pen.text(((WIDTH - text_width(pen, brand, brand_font)) // 2, 10), brand,
             fill=(170, 155, 145, 130), font=brand_font)

    flat = Image.new("RGB", SIZE, PAPER)
    flat.paste(img, mask=img)
    flat.save(os.path.join(os.path.dirname(os.path.abspath(__file__)), "dmg_background.png"), quality=95)
    print("Generated dmg_background.png")


if __name__ == "__main__":
    main()
