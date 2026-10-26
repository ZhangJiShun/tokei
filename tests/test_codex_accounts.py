import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class CodexAccountsTests(unittest.TestCase):
    def test_save_switch_write_back_and_permissions(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary = str(Path(tmp) / "codex-accounts-check")
            result = subprocess.run([
                "swiftc", "-parse-as-library",
                str(ROOT / "Tokei/Sources/Tokei/CodexAccounts.swift"),
                str(ROOT / "Tokei/Sources/Tokei/CodexAccountQuota.swift"),
                str(ROOT / "Tokei/Sources/Tokei/CodexWakeup.swift"),
                str(ROOT / "Tokei/Sources/Tokei/CodexCockpitImport.swift"),
                str(ROOT / "tests/swift/CodexAccountsCheck.swift"), "-o", binary,
            ], capture_output=True, text=True, timeout=120)
            self.assertEqual(result.returncode, 0, result.stderr)
            result = subprocess.run([binary], capture_output=True, text=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("Codex accounts checks passed", result.stdout)
