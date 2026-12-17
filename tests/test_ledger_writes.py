"""账本不该每轮都整份重写。

活跃时采集器每 30 秒跑一轮。以前账本（约 1 MB）每轮都被认为「变了」而重写：
过了保留期的天落盘时裁掉来源明细、下一轮又加回来；来源「先减后加」差一个浮点末位；
同总量的更新（模型名规范化、补上速度字段）落盘时又被「只收更大的数」挡掉，永远收敛不了。
"""
import os
import tempfile
import time
import unittest
from datetime import date, timedelta
from unittest import mock

import codex_support  # noqa: F401  先把 tests/collector 放进导入路径
from collector.core import ledger as ledger_module
from collector.core.ledger import Ledger

TODAY = date(2026, 12, 15)


class LedgerWriteTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.path = os.path.join(self.tmp.name, "ledger.json")
        self.today = TODAY.isoformat()
        self.ledger = self.open()

    def open(self):
        return Ledger(self.path, today=TODAY).open()

    def mtime(self):
        return os.stat(self.path).st_mtime_ns

    def flush_and_reload(self):
        self.ledger.flush()
        self.ledger = self.open()
        return self.ledger.data

    def test_a_change_to_today_only_waits_for_the_next_interval(self):
        self.ledger.reconcile("grok", {self.today: {"in": 10}})
        self.ledger.flush()
        written = self.mtime()

        self.ledger.reconcile("grok", {self.today: {"in": 20}})
        self.ledger.flush()
        self.assertEqual(self.mtime(), written, "只改了今天，十分钟内不重写")

        old = time.time() - ledger_module.TODAY_FLUSH_INTERVAL - 1
        os.utime(self.path, (old, old))
        self.ledger.reconcile("grok", {self.today: {"in": 30}})
        self.assertEqual(self.flush_and_reload()["tools"]["grok"][self.today]["in"], 30)

    def test_disabled_interval_flushes_even_if_file_time_is_ahead(self):
        self.ledger.reconcile("grok", {self.today: {"in": 10}})
        self.ledger.flush()
        future = time.time() + 10
        os.utime(self.path, (future, future))
        with mock.patch.object(ledger_module, "TODAY_FLUSH_INTERVAL", 0):
            self.ledger.reconcile("grok", {self.today: {"in": 20}})
            self.assertEqual(self.flush_and_reload()["tools"]["grok"][self.today]["in"], 20)

    def test_a_change_to_a_past_day_is_written_at_once(self):
        yesterday = (TODAY - timedelta(days=1)).isoformat()
        self.ledger.reconcile("grok", {self.today: {"in": 10}})
        self.ledger.flush()
        self.ledger.reconcile("grok", {self.today: {"in": 10}, yesterday: {"in": 5}})
        self.assertEqual(self.flush_and_reload()["tools"]["grok"][yesterday]["in"], 5)

    def test_days_past_source_retention_settle_after_one_write(self):
        old_day = (TODAY - timedelta(days=ledger_module.SOURCES_RETAIN_DAYS + 5)).isoformat()
        day = {"in": 100, "cost": 0.1 + 0.2}
        sources = {"a": {old_day: day}, "b": {old_day: {"in": 0}}}
        self.ledger.reconcile("claude", {old_day: day}, sources)
        self.flush_and_reload()   # 落盘时裁掉了 _sources
        self.ledger.reconcile("claude", {old_day: day}, sources)
        self.assertFalse(self.ledger.dirty, "只差来源明细或浮点末位，不算改动")

    def test_an_equal_total_update_is_persisted_so_it_stops_changing(self):
        self.ledger.reconcile("hermes", {self.today: {"in": 10, "models": {"grok-4.3": {"in": 10}}}})
        self.flush_and_reload()
        renamed = {"in": 10, "models": {"x-ai/grok-4.3": {"in": 10}}}
        self.ledger.reconcile("hermes", {self.today: renamed})
        self.ledger.urgent = True
        stored = self.flush_and_reload()["tools"]["hermes"][self.today]
        self.assertEqual(stored["models"], renamed["models"], "总量一样也要写进去")
        self.ledger.reconcile("hermes", {self.today: renamed})
        self.assertFalse(self.ledger.dirty)

    def test_floats_differing_in_the_last_bit_are_the_same_day(self):
        self.assertTrue(ledger_module.same({"cost": 9.181908201215737}, {"cost": 9.181908201215736}))
        self.assertFalse(ledger_module.same({"cost": 9.18}, {"cost": 9.19}))
        self.assertTrue(ledger_module.same({"in": 1, "_sources": {"a": 1}}, {"in": 1}, ("_sources",)))


if __name__ == "__main__":
    unittest.main()
