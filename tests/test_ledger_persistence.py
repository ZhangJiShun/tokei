"""账本写盘失败要报出来，并保留待写状态。"""
import json
import os
import tempfile
import unittest
from unittest import mock

from test_codex_limits import USAGE


class LedgerFlushFailureTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.old_file = USAGE._LEDGER_FILE
        self.old_cache = dict(USAGE._LEDGER_CACHE)
        USAGE._LEDGER_FILE = os.path.join(self.tmp.name, "ledger.json")
        USAGE._LEDGER_CACHE.update(
            data={"v": USAGE._LEDGER_VERSION,
                  "tools": {"claude": {"2026-12-01": {"in": 5}}}},
            dirty=True, urgent=True, readonly=False)

    def tearDown(self):
        USAGE._LEDGER_FILE = self.old_file
        USAGE._LEDGER_CACHE.clear()
        USAGE._LEDGER_CACHE.update(self.old_cache)
        self.tmp.cleanup()

    def test_failed_write_is_reported_and_stays_pending(self):
        with mock.patch.object(USAGE.os, "replace", side_effect=OSError(28, "No space left")):
            error = USAGE.ledger_flush()
        self.assertIsNotNone(error)
        self.assertIn("No space left", error)
        self.assertTrue(USAGE._LEDGER_CACHE["dirty"])
        self.assertFalse(os.path.exists(USAGE._LEDGER_FILE))
        self.assertEqual(
            [n for n in os.listdir(self.tmp.name) if n.startswith(".ledger-")], [])

    def test_successful_write_clears_pending_flag(self):
        self.assertIsNone(USAGE.ledger_flush())
        self.assertFalse(USAGE._LEDGER_CACHE["dirty"])
        with open(USAGE._LEDGER_FILE) as f:
            self.assertEqual(json.load(f)["tools"]["claude"]["2026-12-01"]["in"], 5)


class BackfillLedgerReadTests(unittest.TestCase):
    def setUp(self):
        import importlib.util
        from pathlib import Path as _P
        spec = importlib.util.spec_from_file_location(
            "tokei_backfill_ledger", _P(__file__).resolve().parents[1] / "scripts" / "backfill_ledger.py")
        self.backfill = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.backfill)

    def test_missing_ledger_starts_empty(self):
        with tempfile.TemporaryDirectory() as tmp:
            ledger, error = self.backfill.read_ledger_for_merge(os.path.join(tmp, "ledger.json"))
        self.assertIsNone(error)
        self.assertEqual(ledger, {"v": 1, "tools": {}})

    def test_corrupt_ledger_is_refused_not_replaced(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "ledger.json")
            with open(path, "w") as f:
                f.write("{broken")
            ledger, error = self.backfill.read_ledger_for_merge(path)
            self.assertIsNone(ledger)
            self.assertIsNotNone(error)
            with open(path) as f:
                self.assertEqual(f.read(), "{broken")


if __name__ == "__main__":
    unittest.main()
