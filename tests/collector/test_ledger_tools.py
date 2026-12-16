"""各工具接入账本后的整体行为：日志被清掉后历史不缩水、同样的日志再跑不重复计、逐日带小时和项目。"""

import os
import shutil
from datetime import date

from collector.core import ledger as ledger_module
from collector.core.ledger import Ledger
from collector.tools import cmdcode, hermes, kimicode, openclaw, pi, workbuddy
from rewrite_support import CollectorTestCase

# 工具键 → (样本 HOME 名, 扫描函数, 日志目录（相对 HOME）)
CASES = {
    "cmdcode": ("cmdcode", lambda t: cmdcode.scan(t.book, t.ranges, cache_dir=t.cache), ".commandcode"),
    "workbuddy": ("workbuddy", lambda t: workbuddy.scan(t.book, t.ranges, cache_dir=t.cache), ".workbuddy"),
    "kimicode": ("kimicode", lambda t: kimicode.scan(t.book, t.ranges, cache_dir=t.cache), ".kimi"),
    "pi": ("pi", lambda t: pi.scan(t.book, t.ranges, cache_dir=t.cache), ".pi"),
    "openclaw": ("openclaw", lambda t: openclaw.scan(t.book, t.ranges, cache_dir=t.cache), ".openclaw"),
    "hermes": ("hermes", lambda t: hermes.scan(t.book, t.ranges, cache_dir=t.cache), ".hermes"),
}


class LedgerWithToolsTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.ledger_path = os.path.join(self.work, "ledger.json")
        self.addCleanup(ledger_module.deactivate)

    def run_with_ledger(self, tool, scan):
        book = Ledger(self.ledger_path, today=date(2026, 12, 15)).open()
        ledger_module.activate(book)
        try:
            result = scan(self)
        finally:
            ledger_module.deactivate()
        self.assertIsNone(book.flush())
        return result

    def test_history_survives_deleting_the_logs_and_reruns_do_not_double_count(self):
        for tool, (sample, scan, folder) in CASES.items():
            with self.subTest(tool=tool):
                self.setUp_clean()
                self.install_home(sample)
                first = self.run_with_ledger(tool, scan)["ranges"]["all"]
                self.assertGreater(first["in"] + first["out"], 0)
                again = self.run_with_ledger(tool, scan)["ranges"]["all"]
                self.assertEqual((again["in"], again["out"]), (first["in"], first["out"]))
                saved = self.ledger_text()
                self.run_with_ledger(tool, scan)
                self.assertEqual(self.ledger_text(), saved)
                # 清掉全部日志：合计不变
                shutil.rmtree(self.path(folder), ignore_errors=True)
                shutil.rmtree(self.cache, ignore_errors=True)
                gone = self.run_with_ledger(tool, scan)["ranges"]["all"]
                self.assertEqual((gone["in"], gone["out"]), (first["in"], first["out"]))

    def ledger_text(self):
        with open(self.ledger_path, encoding="utf-8") as handle:
            return handle.read()

    def setUp_clean(self):
        for path in (self.home, self.cache, self.ledger_path):
            if os.path.isdir(path):
                shutil.rmtree(path)
            elif os.path.exists(path):
                os.unlink(path)
        os.makedirs(self.home)

    def test_days_carry_hours_and_projects(self):
        self.install_home("cmdcode")
        day = cmdcode.scan(self.book, self.ranges, cache_dir=self.cache)["days"]["2026-12-15"]
        self.assertEqual(len(day["hours"]), 24)
        self.assertGreater(sum(day["hours"]), 0)
        self.assertEqual(day["projects"], ["/work/demo-cc"])


if __name__ == "__main__":
    import unittest
    unittest.main()
