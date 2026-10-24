import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class ClaudeAccountsTests(unittest.TestCase):
    def test_accounts_registry_and_payload(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp, 'check')
            sources = [ROOT / 'Tokei/Sources/Tokei/ClaudeAccounts.swift',
                       ROOT / 'tests/swift/ClaudeAccountsCheck.swift']
            build = subprocess.run(['swiftc', '-parse-as-library', *map(str, sources), '-o', str(binary)],
                                   capture_output=True, text=True, timeout=120)
            self.assertEqual(build.returncode, 0, build.stderr)
            run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=15)
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertIn('Claude accounts checks passed', run.stdout)
