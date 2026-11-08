import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SOURCES = ROOT / "Tokei/Sources/Tokei"


class BrightnessLogicTests(unittest.TestCase):
    def test_ddc_packets_and_percent_math(self):
        """DDC 数据包字节、校验、回包解析、百分比换算、档位匹配（纯逻辑，不碰显示器）。"""
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / "brightness-logic-check"
            subprocess.run(
                [
                    "swiftc",
                    "-parse-as-library",
                    "-module-cache-path", str(Path(tmp) / "module-cache"),
                    str(SOURCES / "BrightnessLogic.swift"),
                    str(ROOT / "tests/swift/BrightnessLogicCheck.swift"),
                    "-o", str(binary),
                ],
                check=True,
                cwd=ROOT,
            )
            result = subprocess.run([str(binary)], check=True, capture_output=True, text=True)
            self.assertIn("brightness logic checks passed", result.stdout)

    def test_logic_file_touches_no_system_interfaces(self):
        """纯逻辑文件只能依赖 Foundation，才能单独编译检查。"""
        text = (SOURCES / "BrightnessLogic.swift").read_text(encoding="utf-8")
        self.assertNotIn("import AppKit", text)
        self.assertNotIn("import IOKit", text)
        self.assertNotIn("import SwiftUI", text)


if __name__ == "__main__":
    unittest.main()
