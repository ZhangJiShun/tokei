import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "Tokei/Sources/Tokei"


class RefreshPolicyTests(unittest.TestCase):
    @unittest.skipUnless(sys.platform == "darwin", "Native Swift app tests require macOS")
    def test_refresh_policy(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / "refresh-policy-check"
            subprocess.run(
                ["swiftc", "-parse-as-library", "-module-cache-path", str(Path(tmp) / "mc"),
                 str(SRC / "RefreshPolicy.swift"), str(ROOT / "tests/swift/RefreshPolicyCheck.swift"),
                 "-o", str(binary)],
                check=True, cwd=ROOT)
            r = subprocess.run([str(binary)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("refresh policy checks passed", r.stdout)

    def test_open_panel_refreshes_immediately(self):
        main = (SRC / "main.swift").read_text()
        self.assertIn("store.refresh(prewarmQuotaDetail: true)", main)


if __name__ == "__main__":
    unittest.main()
