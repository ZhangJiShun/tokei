import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class ClaudeQuotaSelectionTests(unittest.TestCase):
    def test_winning_observation_owns_identity(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp, 'check')
            sources = [ROOT / 'Tokei/Sources/Tokei/ClaudeQuotaSelection.swift',
                       ROOT / 'tests/swift/ClaudeQuotaSelectionCheck.swift']
            build = subprocess.run(['swiftc', '-parse-as-library', *map(str, sources), '-o', str(binary)], capture_output=True, text=True, timeout=60)
            self.assertEqual(build.returncode, 0, build.stderr)
            run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=15)
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertIn('winner identity checks passed', run.stdout)
