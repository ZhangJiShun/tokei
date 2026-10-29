import unittest
from pathlib import Path

SRC = Path(__file__).resolve().parents[1] / "Tokei" / "Sources" / "Tokei"


class MenuBarAlignmentTests(unittest.TestCase):
    def test_active_style_text_sits_half_a_point_low(self):
        """「在用」样式（图标在左、数字在右）：数字压 0.5pt 才和外圈环中心对齐（macOS 27 真机截图量得：
        不偏移时数字比环中心高 1 像素）。不要抬到 +1pt（会比环高）。"""
        dyn = (SRC / "MenuBarDynamic.swift").read_text()
        start = dyn.index("let title = NSMutableAttributedString(string: text")
        code = "\n".join(l for l in dyn[start:start + 1000].splitlines() if not l.strip().startswith("//"))
        self.assertIn(".baselineOffset: -0.5", code)
        self.assertNotIn(".baselineOffset: 1", code)

    def test_idle_rings_text_is_centered_on_the_ring_attachment(self):
        """空闲样式的环是嵌在文字里的附件：数字偏移 0.6（离屏样本量出来最接近居中），不是 1。"""
        idle = (SRC / "MenuBarIdle.swift").read_text()
        start = idle.index("case .rings(let rings):")
        block = idle[start:start + 1800]
        self.assertIn(".baselineOffset: 0.6", block)
        self.assertNotIn(".baselineOffset: 1", block)

    def test_muted_claude_icon_follows_the_menu_bar_appearance(self):
        """空闲（静音）样式里 Claude 图标不能是去色的浅灰：亮色菜单栏上看不见。要染成 labelColor。"""
        dyn = (SRC / "MenuBarDynamic.swift").read_text()
        start = dyn.index("case .shape(let name):")
        block = dyn[start:start + 700]
        self.assertIn("if grayscale", block)
        self.assertIn("tinted(mask, .labelColor)", block)
        self.assertIn("icon: .shape(\"claude-color\")", (SRC / "ToolActivity.swift").read_text())

    def test_status_title_is_redrawn_when_the_menu_bar_appearance_changes(self):
        """自动切换深浅色时，标题文字颜色要跟着重设：指纹里带外观，并监听按钮的 effectiveAppearance。"""
        main = (SRC / "main.swift").read_text()
        self.assertIn("resolveAppearance.bestMatch(from: [.darkAqua, .aqua])", main)
        self.assertIn("b.observe(\\.effectiveAppearance", main)

    def test_status_title_colors_are_resolved_in_the_buttons_own_appearance(self):
        """深色壁纸的菜单栏上数字不能是黑的：动态色要按按钮自己的外观解析成固定色再设给标题。"""
        main = (SRC / "main.swift").read_text()
        self.assertIn("static func resolvedTitle(", main)
        self.assertIn("performAsCurrentDrawingAppearance", main[main.index("static func resolvedTitle("):][:600])
        self.assertIn("Self.resolvedTitle(presentation.title, in: resolveAppearance)", main)

    def test_title_color_follows_the_appearance_measured_at_draw_time(self):
        """浅色模式 + 深色壁纸：按钮自称浅色、菜单栏却是白字。要用环图片绘制时量到的外观解析数字颜色。"""
        main = (SRC / "main.swift").read_text()
        dyn = (SRC / "MenuBarDynamic.swift").read_text()
        self.assertIn("MenuBarAppearanceProbe.appearance(fallback: b.effectiveAppearance)", main)
        self.assertIn("MenuBarAppearanceProbe.onChange", main)
        self.assertEqual(dyn.count("MenuBarAppearanceProbe.report()"), 2)


if __name__ == "__main__":
    unittest.main()
