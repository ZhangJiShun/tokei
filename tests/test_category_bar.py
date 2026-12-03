"""日报「今天共 N 条」概览行与分类色板守卫（2026-12-03 用户选定方案 A：去色条极简）。

冷暖拼色横条经近视镜片横向色差折射会产生台阶错位感，故去掉重复的彩色横条，
在「今天共 N 条」右侧改用中性 `rule` 细线；同时把分类色板校准为浅/深等明度双色板。
"""
import re
import unittest

from _swift_harness import CORE_SRC, ROOT, SRC, SWIFT_TESTS_DIR


def _srgb_to_linear(channel: int) -> float:
    c = channel / 255.0
    return c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4


def _cie_lightness(hex_str: str) -> float:
    val = int(hex_str, 16)
    r = (val >> 16) & 0xFF
    g = (val >> 8) & 0xFF
    b = val & 0xFF
    y = 0.2126 * _srgb_to_linear(r) + 0.7152 * _srgb_to_linear(g) + 0.0722 * _srgb_to_linear(b)
    return 116.0 * (y ** (1.0 / 3.0)) - 16.0 if y > 0.008856 else 903.3 * y


class CategoryBarTests(unittest.TestCase):
    def test_daily_overview_uses_neutral_rule_without_color_bar(self):
        page = (SRC / "NewsPageView.swift").read_text(encoding="utf-8")
        self.assertNotIn(
            "CategoryRatioBar",
            page,
            "冷暖拼色横条经镜片折射会产生横向色差台阶，2026-12-03 选定方案 A 去色条改用中性细线",
        )
        self.assertNotIn(
            "CategoryBar",
            page,
            "冷暖拼色横条经镜片折射会产生横向色差台阶，2026-12-03 选定方案 A 去色条改用中性细线",
        )
        overview = page[page.index("private func categoryOverview") : page.index("private func chips")]
        self.assertIn("rule", overview, "2026-12-03 选定方案 A：概览行右侧应使用中性 rule 分隔细线")
        self.assertNotIn(
            "ForEach",
            overview,
            "冷暖拼色横条经镜片折射会产生横向色差台阶，2026-12-03 选定方案 A 去色条改用中性细线",
        )

    def test_category_tones_use_light_dark_balanced_palette(self):
        page = (SRC / "NewsPageView.swift").read_text(encoding="utf-8")
        tone_block = page[page.index("static func category(") : page.index("struct NewsPageView: View {")]
        self.assertNotIn(
            "Color(nsColor: .system",
            tone_block,
            "分类色不能直接使用系统原色，须使用浅/深等明度校准后的 hex 双色板",
        )
        matches = re.findall(
            r"case \.(models|products|industry|papers|tips|flash):\s+return Color\(light:\s*Color\(hex:\s*0x([0-9A-Fa-f]{6})\),\s*dark:\s*Color\(hex:\s*0x([0-9A-Fa-f]{6})\)\)",
            tone_block,
        )
        found = {cat: (light_hex, dark_hex) for cat, light_hex, dark_hex in matches}
        expected = {"models", "products", "industry", "papers", "tips", "flash"}
        self.assertEqual(set(found.keys()), expected, f"6 个分类均需配置浅/深双色板，实际匹配: {sorted(found.keys())}")

        light_l = [_cie_lightness(pair[0]) for pair in found.values()]
        dark_l = [_cie_lightness(pair[1]) for pair in found.values()]
        self.assertLessEqual(max(light_l) - min(light_l), 3.0, f"浅色分类色板 CIE L* 极差应 <= 3.0，实际 {light_l}")
        self.assertLessEqual(max(dark_l) - min(dark_l), 3.0, f"深色分类色板 CIE L* 极差应 <= 3.0，实际 {dark_l}")

    def test_dead_category_bar_files_removed(self):
        self.assertFalse(
            (CORE_SRC / "CategoryBarLayout.swift").exists(),
            "已弃用彩色比例条，应删除 TokeiCore/CategoryBarLayout.swift 避免死代码残留",
        )
        self.assertFalse(
            (SWIFT_TESTS_DIR / "CategoryBarCheck.swift").exists(),
            "已弃用彩色比例条，应删除 tests/swift/CategoryBarCheck.swift",
        )
        arch = (ROOT / "tests" / "test_architecture_boundaries.py").read_text(encoding="utf-8")
        self.assertNotIn("CategoryBarLayout.swift", arch)


if __name__ == "__main__":
    unittest.main()
