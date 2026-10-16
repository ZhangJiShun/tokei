import unittest
from pathlib import Path

SRC = Path(__file__).resolve().parents[1] / "Tokei" / "Sources" / "Tokei"


class MenuBarAlignmentTests(unittest.TestCase):
    def test_active_style_text_is_not_offset(self):
        """「在用」样式（图标在左、数字在右）：系统已居中，不加偏移（抬 1pt 比环高，压 0.5pt 比环低）。"""
        dyn = (SRC / "MenuBarDynamic.swift").read_text()
        start = dyn.index("let title = NSMutableAttributedString(string: text")
        code = "\n".join(l for l in dyn[start:start + 700].splitlines() if not l.strip().startswith("//"))
        self.assertNotIn(".baselineOffset", code)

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
        self.assertIn("b.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])", main)
        self.assertIn("b.observe(\\.effectiveAppearance", main)


if __name__ == "__main__":
    unittest.main()
