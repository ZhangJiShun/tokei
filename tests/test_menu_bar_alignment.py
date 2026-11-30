import unittest
from pathlib import Path

SRC = Path(__file__).resolve().parents[1] / "Tokei" / "Sources" / "Tokei"


class MenuBarAlignmentTests(unittest.TestCase):
    def test_active_style_text_is_centered_on_the_icon_geometrically(self):
        """「在用」样式：图标和数字合成一张图，数字中线按字体 capHeight 正对图标中心（不再靠按钮排版和经验偏移）。"""
        dyn = (SRC / "MenuBarDynamic.swift").read_text()
        start = dyn.index("static func presentation(")
        code = "\n".join(l for l in dyn[start:start + 1600].splitlines() if not l.strip().startswith("//"))
        self.assertNotIn(".baselineOffset", code)
        self.assertIn("font.capHeight", dyn[dyn.index("enum MenuBarComposite"):])

    def test_idle_rings_are_segments_not_text_attachments(self):
        """空闲样式和在用样式走同一条合成路径：每个额度来源一组「图标 + 文字」，不再把环嵌进文字当附件，
        所以不需要任何 baselineOffset 去凑居中。"""
        idle = (SRC / "MenuBarIdle.swift").read_text()
        start = idle.index("case .rings(let rings):")
        block = idle[start:start + 1800]
        self.assertNotIn(".baselineOffset", block)
        self.assertNotIn("NSTextAttachment", idle)
        self.assertIn(".init(image: image, title: title, bar: bar)", block)

    def test_menu_bar_is_single_colour_and_quota_is_a_bar_under_icon_and_number(self):
        """菜单栏一律单色（额度告急也不变橙、红）；额度画成图标 + 数字下方的一条细条，不再是图标外的环
        （Codex、豆包的图形缩进 8.5pt 的环里认不出是谁）。"""
        dyn = (SRC / "MenuBarDynamic.swift").read_text()
        idle = (SRC / "MenuBarIdle.swift").read_text()
        quota = (SRC / "MenuBarQuota.swift").read_text()
        self.assertNotIn("alarmColor", dyn + idle)
        self.assertNotIn("systemOrange", idle)
        self.assertNotIn("systemRed", idle)
        self.assertNotIn("case warning", quota)
        self.assertNotIn("critical", quota)
        ring = dyn[dyn.index("static func ringImage("):dyn.index("private static func badge(")]
        self.assertNotIn("appendArc", ring)
        self.assertIn("ToolIcons.drawMark(tool, in: rect", ring)
        composite = dyn[dyn.index("enum MenuBarComposite"):]
        self.assertIn("drawBar(bar, in:", composite)
        self.assertIn("MenuBarInk.color", composite[composite.index("private static func drawBar"):])

    def test_mark_follows_the_menu_bar_ink(self):
        """环中央的单色图形只取透明度，按 MenuBarInk 上色：亮色菜单栏上也看得见，模板模式下是纯黑。"""
        dyn = (SRC / "ToolIcons.swift").read_text()
        start = dyn.index("static func drawMark(")
        block = dyn[start:start + 600]
        self.assertIn("tinted(mask, MenuBarInk.color)", block)
        self.assertIn("mark: \"claude-color\"", (SRC / "ToolActivity.swift").read_text())

    def test_number_and_icon_are_one_image_colored_at_draw_time(self):
        """图标黑、数字白的根因：数字作为按钮标题，颜色得提前定死。现在图标 + 数字合成一张图，
        颜色在真正绘制时取，菜单栏深浅变了两者一起变；不再需要提前猜外观的那套代码。"""
        main = (SRC / "AppDelegate.swift").read_text()
        dyn = (SRC / "MenuBarDynamic.swift").read_text()
        self.assertIn("MenuBarComposite.image(segments, template:", main)
        self.assertIn("b.imagePosition = image == nil ? .noImage : .imageOnly", main)
        self.assertNotIn("attributedTitle", main)
        for gone in ("MenuBarAppearanceProbe", "resolvedTitle", "statusAppearanceObservation"):
            self.assertNotIn(gone, main + dyn)
        composite = dyn[dyn.index("enum MenuBarComposite"):]
        self.assertIn("NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in", composite)
        self.assertIn("inked(title).draw(at:", composite)
        # 模板图（Tokei 标）画进普通图里不会被系统染色，要自己按墨色染
        self.assertIn("icon.isTemplate", composite)


if __name__ == "__main__":
    unittest.main()
