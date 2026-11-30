import unittest

from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class AccountQuotaLogicTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_account_quota_logic(self):
        result = run_swift_check(
            [
                SRC / "AccountQuotaLogic.swift",
                SWIFT_TESTS_DIR / "AccountQuotaLogicCheck.swift",
            ]
        )
        self.assertIn("account quota logic checks passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
