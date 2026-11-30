import unittest

from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class ClaudeAccountsTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_accounts_registry_and_payload(self):
        run = run_swift_check(
            [
                SRC / "ClaudeAccounts.swift",
                SWIFT_TESTS_DIR / "ClaudeAccountsCheck.swift",
            ]
        )
        self.assertIn("Claude accounts checks passed", run.stdout)


if __name__ == "__main__":
    unittest.main()
