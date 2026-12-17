import unittest

from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class QuotaStateSwiftTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_state_machine_checks_pass_under_swift(self):
        result = run_swift_check(
            [
                SRC / "SubscriptionQuotaState.swift",
                SRC / "L10n.swift",
                SWIFT_TESTS_DIR / "SubscriptionQuotaStateCheck.swift",
            ],
            parse_as_library=False,
        )
        self.assertIn("subscription quota state checks passed", result.stdout)


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
