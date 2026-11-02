import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
TOKEI_SRC = ROOT / "Tokei" / "Sources" / "Tokei"


class MiniPanelTests(unittest.TestCase):
    @unittest.skipUnless(sys.platform == "darwin", "Native Swift app tests require macOS")
    def test_mini_panel_rows_verdict_and_identity(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / "mini-panel-check"
            subprocess.run(
                [
                    "swiftc",
                    "-parse-as-library",
                    "-module-name",
                    "MiniPanelCheck",
                    # QuotaPace.duration 转发到 Fmt（在 Model.swift）
                    str(TOKEI_SRC / "Model.swift"),
                    str(TOKEI_SRC / "L10n.swift"),
                    str(TOKEI_SRC / "QuotaPace.swift"),
                    str(TOKEI_SRC / "MiniPanel.swift"),
                    str(ROOT / "tests/swift/MiniPanelCheck.swift"),
                    "-o",
                    str(binary),
                ],
                check=True,
                cwd=ROOT,
            )
            result = subprocess.run([str(binary)], check=True, capture_output=True, text=True)
            self.assertIn("mini panel checks passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
