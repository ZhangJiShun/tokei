import unittest

from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class InfraConcurrencyTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_subprocess_atomic_store_rotating_log_and_fsevent_watcher(self):
        result = run_swift_check(
            [
                SRC / "SubprocessRunner.swift",
                SRC / "AtomicFileStore.swift",
                SRC / "FSEventWatcher.swift",
                SWIFT_TESTS_DIR / "InfraConcurrencyCheck.swift",
            ]
        )
        self.assertIn("infra concurrency checks passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
