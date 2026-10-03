import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class ReviewSyncMergeTests(unittest.TestCase):
    def test_reserve_respects_stale_range_mapping_and_peer_order(self):
        with tempfile.TemporaryDirectory() as directory:
            binary = str(Path(directory) / "sync-merge-check")
            files = [ROOT / "Tokei/Sources/Tokei" / name for name in
                     ("Model.swift", "L10n.swift", "SyncManager.swift")]
            files.append(ROOT / "tests/swift/SyncManagerMergeCheck.swift")
            result = subprocess.run(["swiftc", "-parse-as-library", *map(str, files), "-o", binary],
                                    capture_output=True, text=True, timeout=60)
            self.assertEqual(result.returncode, 0, result.stderr)
            result = subprocess.run([binary], capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("Sync merge checks passed", result.stdout)
