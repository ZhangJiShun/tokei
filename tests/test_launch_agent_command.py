import os
import signal
import subprocess
import unittest

from _swift_harness import SRC, SWIFT_TESTS_DIR, compile_swift, skip_unless_macos_swift


@skip_unless_macos_swift("macOS native login item test")
class LaunchAgentCommandTests(unittest.TestCase):
    def test_large_output_stderr_and_exit_status(self):
        binary = compile_swift(
            [
                SRC / "LoginItemManager.swift",
                SRC / "L10n.swift",
                SWIFT_TESTS_DIR / "LaunchAgentCommandCheck.swift",
            ]
        )
        process = subprocess.Popen(
            [str(binary)],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            start_new_session=True,
        )
        try:
            stdout, stderr = process.communicate(timeout=10)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGKILL)
            process.communicate()
            self.fail("Command output blocked app startup/settings for over 10 seconds")
        self.assertEqual(process.returncode, 0, stdout + stderr)
        self.assertIn("launch agent command checks passed", stdout)


if __name__ == "__main__":
    unittest.main()
