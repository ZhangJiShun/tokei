import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class QuotaAlertPolicyTests(unittest.TestCase):
    def test_identity_cycles_freshness_quiet_activity_prediction_and_deduplication(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp, 'check')
            subprocess.run(['swiftc', '-parse-as-library',
                            str(ROOT / 'Tokei/Sources/Tokei/QuotaAlertPolicy.swift'),
                            str(ROOT / 'tests/swift/QuotaAlertPolicyCheck.swift'), '-o', str(binary)],
                           check=True, capture_output=True, text=True, timeout=60)
            result = subprocess.run([str(binary)], check=True, capture_output=True, text=True, timeout=15)
            self.assertIn('quota alert policy checks passed', result.stdout)
