import unittest
from pathlib import Path

SRC = Path(__file__).resolve().parents[1] / "Tokei" / "Sources" / "Tokei"


class MenuBarAlignmentTests(unittest.TestCase):
    def test_text_next_to_an_icon_is_not_lifted(self):
        """图标在左、数字在右的两种菜单栏样式不加 baselineOffset：真机量过，加 1pt 数字比环高 1pt。"""
        dyn = (SRC / "MenuBarDynamic.swift").read_text()
        start = dyn.index("let title = NSMutableAttributedString(string: text")
        self.assertNotIn("baselineOffset", dyn[start:start + 400])
        idle = (SRC / "MenuBarIdle.swift").read_text()
        start = idle.index("case .mark(let text):")
        self.assertNotIn("baselineOffset", idle[start:start + 600])


if __name__ == "__main__":
    unittest.main()
