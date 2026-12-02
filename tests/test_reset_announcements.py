import subprocess
import tempfile
import unittest

from _swift_harness import CORE_SRC, SRC, SWIFT_TESTS_DIR, compile_swift, skip_unless_macos_swift


@skip_unless_macos_swift("macOS Swift/Combine integration")
class ResetAnnouncementTests(unittest.TestCase):
    """AIHOT 额外重置：Codex、Antigravity、Claude、Grok Bot 四家公开接口。"""

    def test_feed_timing_and_network_cache(self):
        self.run_swift_check("ResetAnnouncementCheck.swift")

    def test_network_security_controls(self):
        self.run_swift_check("ResetNetworkSecurityCheck.swift", ("sizes", "redirects"))

    def run_swift_check(self, check, groups=(None,)):
        binary = compile_swift(
            [
                CORE_SRC / "AppPreferences.swift",
                CORE_SRC / "TokeiPaths.swift",
                SRC / "AIHotClient.swift",
                SRC / "ResetFeed.swift",
                SRC / "ResetLocalEvidence.swift",
                SRC / "ResetMonitor.swift",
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
