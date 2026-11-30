import unittest

from _swift_harness import CORE_SRC, ROOT, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift

SOURCES = SRC


class DisplayLayoutTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_main_display_origin_math(self):
        """切主屏的坐标换算：选中的屏到原点，其余平移，相对位置不变（纯逻辑，不碰显示器）。"""
        result = run_swift_check(
            [
                CORE_SRC / "DisplayLayoutLogic.swift",
                SWIFT_TESTS_DIR / "DisplayLayoutCheck.swift",
            ]
        )
        self.assertIn("display layout checks passed", result.stdout)

    def test_logic_file_is_pure(self):
        text = (CORE_SRC / "DisplayLayoutLogic.swift").read_text(encoding="utf-8")
        for bad in ("import AppKit", "import CoreGraphics", "import SwiftUI"):
            self.assertNotIn(bad, text)

    def test_panel_wires_main_display(self):
        panel = "\n".join(p.read_text(encoding="utf-8") for p in sorted((SOURCES).glob("PanelView*.swift")))
        self.assertIn("MainDisplay.shared", panel)
        # 页眉的互换图标已收进「快捷」弹层（QuickTile）
        quick = (SOURCES / "BrightnessPopover.swift").read_text(encoding="utf-8")
        self.assertIn("mainDisplay.swap()", quick, "快捷弹层有一键互换")
        self.assertIn("mainDisplay.setMain", panel, "工具页有主显示器选择")


if __name__ == "__main__":
    unittest.main()
