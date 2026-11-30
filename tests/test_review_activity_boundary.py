import unittest

from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class ReviewActivityBoundaryTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_stickiness_boundary_enabled_changes_sleep_and_midnight(self):
        result = run_swift_check(
            [
                SRC / "ToolActivity.swift",
                SWIFT_TESTS_DIR / "ReviewActivityBoundaryCheck.swift",
            ]
        )
        self.assertIn("activity boundary checks passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
