"""历史账本：对账结果与旧脚本一致（期望值是旧脚本在同一输入上算出来的），以及文件层面的行为。

fixtures/ledger/cases.json：24 组「账本起点 + 实时数据 + 来源快照」→「合并结果 + 写回的账本」，日期用"距今天数"（dN）
记，测试时换成真实日期。永久测试不依赖旧脚本。
"""

import copy
import json
import os
import shutil
import tempfile
import unittest
from datetime import date, timedelta

from collector.core import ledger as ledger_module
from collector.core.ledger import Ledger, LedgerReadError, validate
from collector.core.pricing import PriceBook

CASES = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fixtures", "ledger", "cases.json")
TODAY = date.today()


def real(day_key):
    return (TODAY - timedelta(days=int(day_key[1:]))).isoformat()


def offset(day_key):
    return f"d{(TODAY - date.fromisoformat(day_key)).days}"


def to_real(days):
    return {real(key): value for key, value in (days or {}).items()}


def to_offset(days):
    return {offset(key): value for key, value in days.items()}


def plain(value):
    return json.loads(json.dumps(value, default=sorted))


class LedgerTestCase(unittest.TestCase):
    def setUp(self):
        self.work = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.work, True)
        self.path = os.path.join(self.work, "ledger.json")
        self.addCleanup(ledger_module.deactivate)

    def write(self, data):
        with open(self.path, "w", encoding="utf-8") as handle:
            json.dump(data, handle)

    def read(self):
        with open(self.path, encoding="utf-8") as handle:
            return json.load(handle)


class ReconcileMatchesOldScript(LedgerTestCase):
    def test_golden_cases(self):
        with open(CASES, encoding="utf-8") as handle:
            cases = json.load(handle)
        self.assertGreaterEqual(len(cases), 24)
        for case in cases:
            with self.subTest(tool=case["tool"], seed=case["seed"]):
                self.write({"v": 1, "tools": {case["tool"]: to_real(case["stored"])}})
                book = Ledger(self.path).open()
                sources = None
                if case["source_days"] is not None:
                    sources = {name: to_real(days) for name, days in case["source_days"].items()}
                merged = book.reconcile(case["tool"], to_real(copy.deepcopy(case["live"])), sources)
                self.assertEqual(to_offset(plain(merged)), case["merged"])
                self.assertEqual(book.flush(), case["error"])
                self.assertEqual(to_offset(self.read()["tools"][case["tool"]]), case["written"])


class OpenAndFlush(LedgerTestCase):
    def day(self, tokens=100):
        return {"in": tokens, "out": 10, "cr": 0, "cw": 0, "reason": 0, "cost": 1.0, "models": {}}

    def test_corrupt_ledger_is_never_overwritten(self):
        with open(self.path, "w") as handle:
            handle.write('{"v":1,"tools":')
        book = Ledger(self.path).open()
        self.assertTrue(book.load_error.startswith("LedgerReadError: "))
        book.reconcile("claude", {TODAY.isoformat(): self.day()})
        self.assertIsNone(book.flush())
        with open(self.path) as handle:
            self.assertEqual(handle.read(), '{"v":1,"tools":')

    def test_unknown_version_is_refused(self):
        self.write({"v": 2, "tools": {}})
        self.assertIn("Unsupported ledger version", Ledger(self.path).open().load_error)

    def test_history_survives_when_logs_are_gone(self):
        old = (TODAY - timedelta(days=10)).isoformat()
        self.write({"v": 1, "tools": {"claude": {old: self.day(500)}}})
        book = Ledger(self.path).open()
        merged = book.reconcile("claude", {})
        self.assertEqual(merged[old]["in"], 500)

    def test_smaller_live_day_does_not_shrink_history(self):
        old = (TODAY - timedelta(days=10)).isoformat()
        self.write({"v": 1, "tools": {"gemini": {old: self.day(500)}}})
        book = Ledger(self.path).open()
        merged = book.reconcile("gemini", {old: self.day(100)})
        self.assertEqual(merged[old]["in"], 500)
        self.assertIsNone(book.flush())
        self.assertEqual(self.read()["tools"]["gemini"][old]["in"], 500)

    def test_bigger_live_day_raises_history(self):
        old = (TODAY - timedelta(days=10)).isoformat()
        self.write({"v": 1, "tools": {"gemini": {old: self.day(100)}}})
        book = Ledger(self.path).open()
        book.reconcile("gemini", {old: self.day(900)})
        self.assertIsNone(book.flush())
        self.assertEqual(self.read()["tools"]["gemini"][old]["in"], 900)

    def test_days_outside_the_valid_window_are_not_stored(self):
        book = Ledger(self.path).open()
        merged = book.reconcile("gemini", {"2024-01-08": self.day(), (TODAY + timedelta(days=5)).isoformat(): self.day()})
        self.assertEqual(len(merged), 2)       # 本轮照常显示
        self.assertIsNone(book.flush())
        stored = self.read()["tools"]["gemini"] if os.path.exists(self.path) else {}
        self.assertEqual(stored, {})

    def test_today_only_change_is_throttled_but_history_change_is_not(self):
        self.write({"v": 1, "tools": {"gemini": {}}})
        book = Ledger(self.path).open()
        book.reconcile("gemini", {TODAY.isoformat(): self.day()})
        self.assertIsNone(book.flush())
        self.assertEqual(self.read()["tools"]["gemini"], {})    # 账本刚写过，今天的变化先不落盘
        book = Ledger(self.path).open()
        book.reconcile("gemini", {(TODAY - timedelta(days=3)).isoformat(): self.day()})
        self.assertIsNone(book.flush())
        self.assertEqual(len(self.read()["tools"]["gemini"]), 1)

    def test_flush_merges_with_what_another_process_wrote(self):
        first = (TODAY - timedelta(days=5)).isoformat()
        second = (TODAY - timedelta(days=6)).isoformat()
        self.write({"v": 1, "tools": {"gemini": {}}})
        mine = Ledger(self.path).open()
        mine.reconcile("gemini", {first: self.day(100)})
        other = Ledger(self.path).open()
        other.reconcile("gemini", {second: self.day(200)})
        self.assertIsNone(other.flush())
        self.assertIsNone(mine.flush())
        self.assertEqual(set(self.read()["tools"]["gemini"]), {first, second})

    def test_write_failure_is_reported_not_raised(self):
        directory = os.path.join(self.work, "locked")
        os.makedirs(directory)
        path = os.path.join(directory, "ledger.json")
        book = Ledger(path).open()
        book.reconcile("gemini", {(TODAY - timedelta(days=3)).isoformat(): self.day()})
        open(path + ".lock", "w").close()      # 锁文件已在：拿得到锁，写账本本身失败
        os.chmod(directory, 0o500)
        self.addCleanup(os.chmod, directory, 0o700)
        if os.access(directory, os.W_OK):
            return      # 以 root 运行时目录权限不起作用，这一项测不了
        message = book.flush()
        self.assertTrue(message and message.startswith("账本写入失败,本轮历史用量未保存: "))

    def test_restore_generation_on_disk_wins(self):
        day = (TODAY - timedelta(days=4)).isoformat()
        self.write({"v": 1, "tools": {"gemini": {}}, "_restore_generation": "a"})
        book = Ledger(self.path).open()
        book.reconcile("gemini", {day: self.day()})
        self.write({"v": 1, "tools": {"gemini": {}}, "_restore_generation": "b"})
        self.assertIsNone(book.flush())
        self.assertEqual(self.read()["tools"]["gemini"], {})

    def test_written_file_is_compact_and_valid(self):
        book = Ledger(self.path).open()
        book.reconcile("gemini", {(TODAY - timedelta(days=3)).isoformat(): self.day()})
        self.assertIsNone(book.flush())
        with open(self.path) as handle:
            text = handle.read()
        self.assertNotIn(", ", text)
        self.assertNotIn(": ", text)
        validate(json.loads(text))

    def test_model_hours_are_added_hour_by_hour(self):
        day = (TODAY - timedelta(days=3)).isoformat()
        first = dict(self.day(), model_hours={"m": [1] * 24})
        second = dict(self.day(), model_hours={"m": [2] * 24})
        merged = ledger_module.combine(first, second)
        self.assertEqual(merged["model_hours"], {"m": [3] * 24})
        validate({"v": 1, "tools": {"x": {day: merged}}})

    def test_no_active_ledger_means_no_disk(self):
        live = {TODAY.isoformat(): self.day()}
        self.assertIs(ledger_module.reconcile("claude", live), live)
        self.assertFalse(os.path.exists(self.path))

    def test_validate_rejects_bad_numbers(self):
        for bad in (-1, float("inf")):
            with self.assertRaises(LedgerReadError):
                validate({"v": 1, "tools": {"x": {"2026-01-01": {"in": bad}}}})


if __name__ == "__main__":
    unittest.main()


class UnpricedMigrationRunsOnce(LedgerTestCase):
    """无单价成本迁移只对名单里的工具做，做完的标记落盘，下一轮不再标脏（否则每次刷新都重写账本）。"""

    def test_tool_outside_the_list_is_not_migrated(self):
        self.write({"v": 1, "tools": {}})
        book = Ledger(self.path).open()
        book.prepare_unpriced("codebuddy", PriceBook())
        self.assertFalse(book.dirty)
        self.assertNotIn("codebuddy_unpriced_schema", book.data)

    def test_listed_tool_migrates_once(self):
        self.write({"v": 1, "tools": {"workbuddy": {}}})
        book = Ledger(self.path).open()
        book.prepare_unpriced("workbuddy", PriceBook())
        self.assertTrue(book.dirty)
        self.assertIsNone(book.flush())
        self.assertEqual(self.read()["workbuddy_unpriced_schema"], ledger_module.UNPRICED_COST_SCHEMA)
        again = Ledger(self.path).open()
        again.prepare_unpriced("workbuddy", PriceBook())
        self.assertFalse(again.dirty)
