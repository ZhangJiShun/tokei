import json
from pathlib import Path
import subprocess
import sys
import unittest

ROOT = Path(__file__).resolve().parents[1]


class CollectorBenchmarkTests(unittest.TestCase):
    def test_synthetic_cold_hot_append_delete_are_consistent(self):
        result = subprocess.run([sys.executable, str(ROOT / "scripts/collector_benchmark.py"),
                                 "--files", "2", "--records", "3"],
                                capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        rows = json.loads(result.stdout)["working_tree"]["results"]
        self.assertEqual([r["tokens"] for r in rows], [720, 720, 840, 840])
        self.assertEqual([r["log_files_opened"] for r in rows], [2, 0, 1, 0])
        self.assertEqual(rows[1]["sharded_save_calls"], 0)

    def test_worker_rejects_unmarked_home(self):
        result = subprocess.run([sys.executable, str(ROOT / "scripts/collector_benchmark.py"),
            "--worker", str(ROOT / "usage.30s.py"), "/synthetic/nonexistent", "cold"],
            capture_output=True, text=True, timeout=10)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("marked synthetic HOME", result.stderr)
