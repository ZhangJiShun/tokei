import unittest

from _swift_harness import SRC, SWIFT_TESTS_DIR, SYNC_SOURCES, run_swift_check, skip_unless_macos_swift


class ReviewSyncMergeTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_reserve_respects_stale_range_mapping_and_peer_order(self):
        result = run_swift_check(
            [
                SRC / "Model.swift",
                SRC / "DashboardModels.swift",
                SRC / "L10n.swift",
                *SYNC_SOURCES,
                SWIFT_TESTS_DIR / "SyncManagerMergeCheck.swift",
            ],
            run_timeout=10,
        )
        self.assertIn("Sync merge checks passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
