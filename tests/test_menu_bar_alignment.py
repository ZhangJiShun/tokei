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


if __name__ == "__main__":
    unittest.main()
