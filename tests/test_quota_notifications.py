import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

from _swift_harness import ROOT, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class QuotaNotificationTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_default_off_permission_failure_retry_and_private_notification_content(self):
        spec = importlib.util.spec_from_file_location('synthetic_render_fixture', ROOT / 'scripts/render_review_matrix.py')
        fixtures = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(fixtures)
        with tempfile.TemporaryDirectory() as tmp:
            fixture = Path(tmp, 'usage.json')
            fixture.write_text(json.dumps(fixtures.fixture()))
            run = run_swift_check(
                [
                    SRC / "Model.swift",
                    SRC / "L10n.swift",
                    SRC / "LedgerBackup.swift",
                    SRC / "QuotaAlertPolicy.swift",
                    SRC / "JSONIntegrity.swift",
                    SRC / "QuotaFeatures.swift",
                    SWIFT_TESTS_DIR / "QuotaNotificationCheck.swift",
                ],
                args=(str(fixture),),
            )
            self.assertIn("quota notification mock checks passed", run.stdout)


if __name__ == "__main__":
    unittest.main()
