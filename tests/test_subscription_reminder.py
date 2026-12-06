import unittest

from _swift_harness import CORE_SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class SubscriptionReminderTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_subscription_reminder_logic(self):
        result = run_swift_check(
            [
                CORE_SRC / "AccountQuotaLogic.swift",
                CORE_SRC / "SubscriptionReminderLogic.swift",
                SWIFT_TESTS_DIR / "SubscriptionReminderCheck.swift",
            ]
        )
        self.assertIn("subscription reminder checks passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
