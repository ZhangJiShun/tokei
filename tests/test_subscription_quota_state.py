import unittest

from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class SubscriptionQuotaStateTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_swift_state_checks(self):
        result = run_swift_check(
            [
                SRC / "SubscriptionQuotaState.swift",
                SRC / "L10n.swift",
                SWIFT_TESTS_DIR / "SubscriptionQuotaStateCheck.swift",
            ],
            parse_as_library=False,
        )
        self.assertIn("subscription quota state checks passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
