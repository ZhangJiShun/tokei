import unittest

from _swift_harness import ROOT, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class QuotaHistoryTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_minute_aggregation_activity_and_retention(self):
        result = run_swift_check(
            [
                SRC / "QuotaHistoryStore.swift",
                SRC / "LedgerBackup.swift",
                SRC / "JSONIntegrity.swift",
                SRC / "QuotaHistoryProjection.swift",
                SRC / "L10n.swift",
                SWIFT_TESTS_DIR / "QuotaHistoryStoreCheck.swift",
            ],
            frameworks=("Combine",),
        )
        self.assertIn("quota history store checks passed", result.stdout)

    def test_views_never_index_window_names_by_fixed_position(self):
        """Grok 只有一个额度窗口，写死 windowNames[1] 会在额度页越界闪退（2026-10-30 崩溃）。"""
        import re
        view = (ROOT / "Tokei/Sources/Tokei/QuotaHistoryView.swift").read_text()
        self.assertEqual(re.findall(r"windowNames\[\d+\]", view), [])


if __name__ == "__main__":
    unittest.main()
