import importlib.util
import json
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class QuotaNotificationTests(unittest.TestCase):
    def test_default_off_permission_failure_retry_and_private_notification_content(self):
        spec = importlib.util.spec_from_file_location('synthetic_render_fixture', ROOT / 'scripts/render_review_matrix.py')
        fixtures = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(fixtures)
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp, 'check'); fixture = Path(tmp, 'usage.json')
            fixture.write_text(json.dumps(fixtures.fixture()))
            sources = ['Tokei/Sources/Tokei/Model.swift', 'Tokei/Sources/Tokei/L10n.swift',
                       'Tokei/Sources/Tokei/LedgerBackup.swift', 'Tokei/Sources/Tokei/QuotaAlertPolicy.swift',
                       'Tokei/Sources/Tokei/JSONIntegrity.swift',
                       'Tokei/Sources/Tokei/QuotaFeatures.swift', 'tests/swift/QuotaNotificationCheck.swift']
            result = subprocess.run(['swiftc', '-parse-as-library', *[str(ROOT / p) for p in sources],
                                     '-o', str(binary)], capture_output=True, text=True, timeout=60)
            self.assertEqual(result.returncode, 0, result.stderr)
            run = subprocess.run([str(binary), str(fixture)], capture_output=True, text=True, timeout=15)
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertIn('quota notification mock checks passed', run.stdout)
