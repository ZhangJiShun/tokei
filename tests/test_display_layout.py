import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCES = ROOT / "Tokei/Sources/Tokei"


class DisplayLayoutTests(unittest.TestCase):
    def test_main_display_origin_math(self):
        """切主屏的坐标换算：选中的屏到原点，其余平移，相对位置不变（纯逻辑，不碰显示器）。"""
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / "display-layout-check"
            subprocess.run(
                ["swiftc", "-parse-as-library", "-module-cache-path", str(Path(tmp) / "mc"),
                 str(SOURCES / "DisplayLayoutLogic.swift"),
                 str(ROOT / "tests/swift/DisplayLayoutCheck.swift"), "-o", str(binary)],
                check=True, cwd=ROOT)
            result = subprocess.run([str(binary)], check=True, capture_output=True, text=True)
            self.assertIn("display layout checks passed", result.stdout)

    def test_logic_file_is_pure(self):
        text = (SOURCES / "DisplayLayoutLogic.swift").read_text(encoding="utf-8")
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
