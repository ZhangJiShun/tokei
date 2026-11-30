import subprocess
import tempfile
import unittest

from _swift_harness import SRC, SWIFT_TESTS_DIR, compile_swift, skip_unless_macos_swift


@skip_unless_macos_swift("macOS Swift/Combine integration")
class CodexResetAnnouncementTests(unittest.TestCase):
    def test_feed_timing_and_network_cache(self):
        self.run_swift_check("CodexResetAnnouncementCheck.swift")

    def test_network_security_controls(self):
        self.run_swift_check("CodexResetNetworkSecurityCheck.swift", ("sizes", "redirects"))

    def run_swift_check(self, check, groups=(None,)):
        binary = compile_swift(
            [
                SRC / "CodexResetFeed.swift",
                SRC / "CodexResetMonitor.swift",
                SWIFT_TESTS_DIR / check,
            ]
        )
        with tempfile.TemporaryDirectory() as temp:
            for group in groups:
                with self.subTest(group=group):
                    args = [str(binary), temp] + ([group] if group else [])
                    result = subprocess.run(args, capture_output=True, text=True, timeout=30)
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertIn("checks passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
