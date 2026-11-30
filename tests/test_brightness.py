import unittest

from _swift_harness import ROOT, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift

SOURCES = SRC


class BrightnessLogicTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_ddc_packets_and_percent_math(self):
        """DDC 数据包字节、校验、回包解析、百分比换算、档位匹配（纯逻辑，不碰显示器）。"""
        result = run_swift_check(
            [
                SOURCES / "BrightnessLogic.swift",
                SWIFT_TESTS_DIR / "BrightnessLogicCheck.swift",
            ]
        )
        self.assertIn("brightness logic checks passed", result.stdout)

    def test_logic_file_touches_no_system_interfaces(self):
        """纯逻辑文件只能依赖 Foundation，才能单独编译检查。"""
        text = (SOURCES / "BrightnessLogic.swift").read_text(encoding="utf-8")
        self.assertNotIn("import AppKit", text)
        self.assertNotIn("import IOKit", text)
        self.assertNotIn("import SwiftUI", text)


if __name__ == "__main__":
    unittest.main()
