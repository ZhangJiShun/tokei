import unittest

from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class ActivityReporterTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_default_on_saved_opt_out_payload_persistence_once_per_launch_and_cancellation(self):
        result = run_swift_check(
            [
                SRC / "ActivityReporter.swift",
                SWIFT_TESTS_DIR / "ActivityReporterCheck.swift",
            ],
            parse_as_library=False,
        )
        self.assertIn("Activity reporter checks passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
