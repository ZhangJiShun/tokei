"""Tokei 的品牌标（应用图标、菜单栏、标题栏、久坐提醒）只能用自绘的 BrandMark。

苹果 SF Symbols 条款不允许系统符号及相似图形用作应用图标和 logo，所以代码里不能再直接拿系统的
"timer" 符号当品牌标。界面里把它当普通功能图标（比如「首字时间」那一行）不受影响，那里走的是
数据驱动的图标名，不是下面这两种直接写法。
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "Tokei" / "Sources" / "Tokei"

BANNED = (
    re.compile(r'Image\(\s*systemName:\s*"timer"\s*\)'),
    re.compile(r'systemSymbolName:\s*"timer"'),
)


class BrandMarkTests(unittest.TestCase):
    def test_brand_places_do_not_use_system_timer_symbol(self):
        hits = []
        for path in sorted(SRC.glob("*.swift")):
            for lineno, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
                if any(p.search(line) for p in BANNED):
                    hits.append(f"{path.name}:{lineno}: {line.strip()}")
        self.assertEqual(
            hits, [],
            "品牌标不能用系统的 timer 符号（苹果条款禁止系统符号做图标和 logo）。"
            "改用 BrandMarkShape / BrandTile / BrandMark.menuBarImage：\n" + "\n".join(hits))

    def test_brand_entry_points_use_brand_mark(self):
        expectations = {
            "Design.swift": "BrandTile(size: 28)",          # 面板标题栏 + 分享图头部
            "SitReminder.swift": "BrandTile(size: 44)",     # 久坐提醒
            "MenuBarDynamic.swift": "BrandMark.menuBarImage(dot: dot, ink: { MenuBarInk.color })",  # 菜单栏
            "MenuBarIdle.swift": "BrandMarkShape(style: .compact)",      # 设置里的菜单栏预览
            "AppShotHarness.swift": "BrandMarkShape(style: style)",      # 应用图标
        }
        for name, needle in expectations.items():
            with self.subTest(file=name):
                self.assertIn(needle, (SRC / name).read_text(encoding="utf-8"))

    def test_panel_tiles_use_thin_glyph_at_original_size(self):
        # 28pt 标题栏套加粗版时秒表白色面积比原来多一半，看着发胀；方块一律用细线版、圆角 8/28。
        text = (SRC / "BrandMark.swift").read_text(encoding="utf-8")
        tile = text[text.index("struct BrandTile"):]
        tile = tile[:tile.index("\n}\n")]
        self.assertIn("BrandMarkShape(style: .detail)", tile)
        self.assertNotIn(".compact", tile)
        self.assertIn("tileCornerRatio: CGFloat = 8.0 / 28.0", text)
        self.assertIn("tileGlyphRatio: CGFloat = 0.64", text)


if __name__ == "__main__":
    unittest.main()
