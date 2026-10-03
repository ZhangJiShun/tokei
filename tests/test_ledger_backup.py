import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class LedgerBackupTests(unittest.TestCase):
    def test_backup_validation_preview_restore_and_interruption(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp, 'check')
            files = ['Tokei/Sources/Tokei/LedgerBackup.swift',
                     'Tokei/Sources/Tokei/JSONIntegrity.swift',
                     'Tokei/Sources/Tokei/QuotaHistoryStore.swift',
                     'tests/swift/LedgerBackupCheck.swift']
            subprocess.run(['swiftc', '-parse-as-library', *[str(ROOT / p) for p in files],
                            '-o', str(binary)], check=True, capture_output=True, text=True, timeout=60)
            result = subprocess.run([str(binary)], check=True, capture_output=True, text=True, timeout=15)
            self.assertIn('ledger backup checks passed', result.stdout)
