import unittest

from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class LedgerBackupTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_backup_validation_preview_restore_and_interruption(self):
        result = run_swift_check(
            [
                SRC / "LedgerBackup.swift",
                SRC / "JSONIntegrity.swift",
                SRC / "QuotaHistoryStore.swift",
                SWIFT_TESTS_DIR / "LedgerBackupCheck.swift",
            ]
        )
        self.assertIn("ledger backup checks passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
