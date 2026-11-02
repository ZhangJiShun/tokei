import unittest
from pathlib import Path

SRC = Path(__file__).resolve().parents[1] / "Tokei" / "Sources" / "Tokei"


class MenuBarAlignmentTests(unittest.TestCase):
    def test_active_style_text_is_centered_on_the_icon_geometrically(self):
        """「在用」样式：图标和数字合成一张图，数字中线按字体 capHeight 正对图标中心（不再靠按钮排版和经验偏移）。"""
        dyn = (SRC / "MenuBarDynamic.swift").read_text()
        start = dyn.index("let title = NSMutableAttributedString(string: text")
        code = "\n".join(l for l in dyn[start:start + 1000].splitlines() if not l.strip().startswith("//"))
        self.assertNotIn(".baselineOffset", code)
        self.assertIn("font.capHeight", dyn[dyn.index("enum MenuBarComposite"):])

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

    def test_number_and_icon_are_one_image_colored_at_draw_time(self):
        """图标黑、数字白的根因：数字作为按钮标题，颜色得提前定死。现在图标 + 数字合成一张图，
        颜色在真正绘制时取，菜单栏深浅变了两者一起变；不再需要提前猜外观的那套代码。"""
        main = (SRC / "main.swift").read_text()
        dyn = (SRC / "MenuBarDynamic.swift").read_text()
        self.assertIn("MenuBarComposite.image(presentation.image, title: title)", main)
        self.assertIn("b.imagePosition = image == nil ? .noImage : .imageOnly", main)
        self.assertNotIn("attributedTitle", main)
        for gone in ("MenuBarAppearanceProbe", "resolvedTitle", "statusAppearanceObservation"):
            self.assertNotIn(gone, main + dyn)
        composite = dyn[dyn.index("enum MenuBarComposite"):]
        self.assertIn("NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in", composite)
        self.assertIn("title.draw(at:", composite)
        # 模板图（Tokei 标）画进普通图里不会被系统染色，要自己按 labelColor 染
        self.assertIn("icon.isTemplate", composite)

if __name__ == "__main__":
    unittest.main()
