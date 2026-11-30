import unittest

from _swift_harness import ROOT, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class RefreshPolicyTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_refresh_policy(self):
        r = run_swift_check(
            [
                SRC / "RefreshPolicy.swift",
                SWIFT_TESTS_DIR / "RefreshPolicyCheck.swift",
            ]
        )
        self.assertIn("refresh policy checks passed", r.stdout)

    def test_open_panel_refreshes_immediately(self):
        main = (SRC / "AppDelegate.swift").read_text()
        self.assertIn("store.refresh(prewarmQuotaDetail: true)", main)


if __name__ == "__main__":
    unittest.main()
