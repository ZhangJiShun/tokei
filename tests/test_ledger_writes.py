"""账本落盘的节奏：没有真实变化就不要整份重写。
采集器活跃时每 30 秒一轮，账本约 1 MB。曾经有三种情况让它每轮都被判成「变了」：
过了保留期的天落盘时裁掉来源明细、下一轮又补回来；来源「先减后加」差一个浮点末位；
总量不变的更新（模型名规范化、补速度字段）落盘时被「只收更大的数」挡掉，永远不收敛。"""
import os, tempfile, time, unittest
from datetime import date as Date, timedelta
import unittest.mock as mock
import codex_support  # noqa: F401  先把 tests/collector 放进导入路径
from collector.core import ledger as ledger_module
from collector.core.ledger import Ledger

TODAY = Date(2026, 12, 15)
class LedgerFlushTests(unittest.TestCase):
    def setUp(self) -> None:
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.tmp = folder
        self.path = os.path.join(self.tmp.name, "ledger.json")
        self.today = TODAY.isoformat()
        self.ledger = self.open()

    def open(self):
        return Ledger(self.path, today=TODAY).open()
    def mtime(self):
        return os.stat(self.path).st_mtime_ns
    def reopen_after_flush(self):
        self.ledger.flush()
        self.ledger = self.open()
        return self.ledger.data
    def test_editing_only_today_waits_for_the_flush_interval(self):
        self.ledger.reconcile("grok", {self.today: {"in": 10}})
        self.ledger.flush()
        written = self.mtime()
        self.ledger.reconcile("grok", {self.today: {"in": 20}})
        self.ledger.flush()
        self.assertEqual(self.mtime(), written, "只改了今天，十分钟内不重写")
        old = time.time() - ledger_module.TODAY_FLUSH_INTERVAL - 1
        os.utime(self.path, times=(old, old))
        self.ledger.reconcile("grok", {self.today: {"in": 30}})
        self.assertEqual(30, self.reopen_after_flush()["tools"]["grok"][self.today]["in"])
    def test_zero_interval_flushes_even_when_the_file_clock_runs_ahead(self):
        self.ledger.reconcile("grok", {self.today: {"in": 10}})
        self.ledger.flush()
        ahead = time.time() + 10
        os.utime(self.path, times=(ahead, ahead))
        with mock.patch.object(ledger_module, "TODAY_FLUSH_INTERVAL", 0):
            self.ledger.reconcile("grok", {self.today: {"in": 20}})
            self.assertEqual(20, self.reopen_after_flush()["tools"]["grok"][self.today]["in"])
    def test_editing_an_earlier_day_is_written_immediately(self):
        yesterday = (TODAY - timedelta(days=1)).isoformat()
        self.ledger.reconcile("grok", {self.today: {"in": 10}})
        self.ledger.flush()
        self.ledger.reconcile("grok", {self.today: {"in": 10}, yesterday: {"in": 5}})
        self.assertEqual(5, self.reopen_after_flush()["tools"]["grok"][yesterday]["in"])
    def test_days_beyond_source_retention_are_stable_after_a_single_write(self):
        old_day = (TODAY - timedelta(days=ledger_module.SOURCES_RETAIN_DAYS + 5)).isoformat()
        day = {"in": 100, "cost": 0.30000000000000004}  # 0.1 + 0.2 的浮点结果
        sources = {"a": {old_day: day}, "b": {old_day: {"in": 0}}}
        self.ledger.reconcile("claude", {old_day: day}, sources)
        self.reopen_after_flush()   # 落盘时把 _sources 裁掉了
        self.ledger.reconcile("claude", {old_day: day}, sources)
        self.assertFalse(self.ledger.dirty, "只差来源明细或浮点末位，不算改动")
    def test_a_same_total_rewrite_is_saved_once_and_then_stays_quiet(self):
        self.ledger.reconcile("hermes", {self.today: {"in": 10, "models": {"grok-4.3": {"in": 10}}}})
        self.reopen_after_flush()
        renamed = {"models": {"x-ai/grok-4.3": {"in": 10}}, "in": 10}
        self.ledger.reconcile("hermes", {self.today: renamed})
        self.ledger.urgent = True
        saved = self.reopen_after_flush()["tools"]["hermes"][self.today]
        self.assertEqual(renamed["models"], saved["models"], "总量一样也要写进去")
        self.ledger.reconcile("hermes", {self.today: renamed})
        self.assertFalse(self.ledger.dirty)
    def test_last_bit_float_noise_does_not_make_a_day_different(self):
        self.assertTrue(ledger_module.same({"cost": 9.181908201215737}, {"cost": 9.181908201215736}))
        self.assertFalse(ledger_module.same({"cost": 9.18}, {"cost": 9.19}))
        self.assertTrue(ledger_module.same({"in": 1, "_sources": {"a": 1}}, {"in": 1}, ("_sources",)))
