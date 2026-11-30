import unittest

from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class QuotaAlertPolicyTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_identity_cycles_freshness_quiet_activity_prediction_and_deduplication(self):
        result = run_swift_check(
            [
                SRC / "QuotaAlertPolicy.swift",
                SWIFT_TESTS_DIR / "QuotaAlertPolicyCheck.swift",
            ]
        )
        self.assertIn("quota alert policy checks passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
