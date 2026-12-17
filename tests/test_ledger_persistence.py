"""账本写盘失败要报出来，并保留待写状态。"""
import importlib.util
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import codex_support  # noqa: F401  先把 tests/collector 放进导入路径
from collector.core import ledger as ledger_module
from collector.core.ledger import Ledger


class LedgerFlushFailureTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.path = os.path.join(self.tmp.name, "ledger.json")
        self.ledger = Ledger(self.path).open()
        self.ledger.data = {"v": ledger_module.VERSION, "tools": {"claude": {"2026-12-01": {"in": 5}}}}
        self.ledger.dirty = self.ledger.urgent = True

    def test_failed_write_is_reported_and_stays_pending(self):
        with mock.patch.object(ledger_module.os, "replace", side_effect=OSError(28, "No space left")):
            error = self.ledger.flush()
        self.assertIsNotNone(error)
        self.assertIn("No space left", error)
        self.assertTrue(self.ledger.dirty)
        self.assertFalse(os.path.exists(self.path))
        self.assertEqual([n for n in os.listdir(self.tmp.name) if n.startswith(".ledger-")], [])

    def test_successful_write_clears_pending_flag(self):
        self.assertIsNone(self.ledger.flush())
        self.assertFalse(self.ledger.dirty)
        with open(self.path) as handle:
            self.assertEqual(json.load(handle)["tools"]["claude"]["2026-12-01"]["in"], 5)


class BackfillLedgerReadTests(unittest.TestCase):
    def setUp(self):
        spec = importlib.util.spec_from_file_location(
            "tokei_backfill_ledger", Path(__file__).resolve().parents[1] / "scripts" / "backfill_ledger.py")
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
