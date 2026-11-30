import unittest

from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class ActivityWatcherTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_file_events_are_noticed_classified_and_filtered(self):
        result = run_swift_check(
            [
                SRC / "ActivityWatcher.swift",
                SRC / "ToolActivity.swift",
                SWIFT_TESTS_DIR / "ActivityWatcherCheck.swift",
            ],
            run_timeout=60,
        )
        self.assertIn("activity watcher checks passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
