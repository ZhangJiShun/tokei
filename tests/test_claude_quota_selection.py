import unittest

from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class ClaudeQuotaSelectionTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_winning_observation_owns_identity(self):
        run = run_swift_check(
            [
                SRC / "ClaudeQuotaSelection.swift",
                SWIFT_TESTS_DIR / "ClaudeQuotaSelectionCheck.swift",
            ]
        )
        self.assertIn("winner identity checks passed", run.stdout)


if __name__ == "__main__":
    unittest.main()
