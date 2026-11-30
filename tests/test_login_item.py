import unittest

from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class LoginItemManagerTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_registration_intent_and_repair(self):
        result = run_swift_check(
            [
                SRC / "LoginItemManager.swift",
                SRC / "L10n.swift",
                SWIFT_TESTS_DIR / "LoginItemManagerCheck.swift",
            ],
            frameworks=("Combine", "ServiceManagement"),
        )
        self.assertIn("login item manager checks passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
