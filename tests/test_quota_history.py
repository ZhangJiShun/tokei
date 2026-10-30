import sys
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]


class QuotaHistoryTests(unittest.TestCase):
    @unittest.skipUnless(sys.platform == "darwin", "Native Swift app tests require macOS")
    def test_minute_aggregation_activity_and_retention(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / "quota-history-check"
            subprocess.run(
                [
                    "swiftc",
                    "-parse-as-library",
                    "-framework", "Combine",
                    str(ROOT / "Tokei/Sources/Tokei/QuotaHistoryStore.swift"),
                    str(ROOT / "Tokei/Sources/Tokei/LedgerBackup.swift"),
                    str(ROOT / "Tokei/Sources/Tokei/JSONIntegrity.swift"),
                    str(ROOT / "Tokei/Sources/Tokei/QuotaHistoryProjection.swift"),
                    str(ROOT / "Tokei/Sources/Tokei/L10n.swift"),
                    str(ROOT / "tests/swift/QuotaHistoryStoreCheck.swift"),
                    "-o", str(binary),
                ],
                check=True,
                cwd=ROOT,
            )
            result = subprocess.run(
                [str(binary)],
                check=True,
                capture_output=True,
                text=True,
            )
            self.assertIn("quota history store checks passed", result.stdout)

    def test_views_never_index_window_names_by_fixed_position(self):
        """Grok 只有一个额度窗口，写死 windowNames[1] 会在额度页越界闪退（2026-10-30 崩溃）。"""
        import re
        view = (ROOT / "Tokei/Sources/Tokei/QuotaHistoryView.swift").read_text()
        self.assertEqual(re.findall(r"windowNames\[\d+\]", view), [])


if __name__ == "__main__":
    unittest.main()
