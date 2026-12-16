"""整工具结果复用（core/memo.py）：输入没变直接用上一轮结果，任何输入一变就重算；宁可漏用，不返回旧值。"""

import json
import os
import sqlite3
import tempfile
from datetime import timedelta
from unittest import mock

from collector.core import ledger as ledger_module
from collector.core import memo
from collector.core.ledger import Ledger
from collector.core.pricing import PriceBook
from collector.tools import claude, gemini
from rewrite_support import CollectorTestCase, fixed_ranges


class MemoTestCase(CollectorTestCase):
    def setUp(self):
        super().setUp()
        os.environ.pop("TOKEI_NO_SCAN_MEMO", None)   # 基类为工具测试关掉了，这里要开
        self.calls = 0
        self.addCleanup(ledger_module.deactivate)

    def compute(self, value=None):
        def run():
            self.calls += 1
            return value if value is not None else {"n": self.calls}
        return run

    def run_memo(self, parts=None, value=None, book=None, ranges=None):
        return memo.run("demo", parts or {"files": "a"}, self.compute(value), book or self.book,
                        ranges or self.ranges, self.cache)


class MemoRules(MemoTestCase):
    def test_same_inputs_reuse_the_result(self):
        self.assertEqual(self.run_memo(), {"n": 1})
        self.assertEqual(self.run_memo(), {"n": 1})
        self.assertEqual(self.calls, 1)

    def test_changed_parts_recompute(self):
        self.run_memo({"files": "a"})
        self.assertEqual(self.run_memo({"files": "b"}), {"n": 2})

    def test_changed_prices_recompute(self):
        self.run_memo()
        other = PriceBook(catalog={}, overrides={"x/model": {"in": 1, "out": 2}}, official={})
        self.assertEqual(self.run_memo(book=other), {"n": 2})

    def test_a_new_day_recomputes(self):
        self.run_memo()
        tomorrow = fixed_ranges()
        tomorrow.today = tomorrow.today + timedelta(days=1)
        self.assertEqual(self.run_memo(ranges=tomorrow), {"n": 2})

    def test_changed_code_recomputes(self):
        self.run_memo()
        with mock.patch.dict(memo._CODE, {"value": "different"}):
            self.assertEqual(self.run_memo(), {"n": 2})

    def test_switch_off(self):
        os.environ["TOKEI_NO_SCAN_MEMO"] = "1"
        self.run_memo()
        self.run_memo()
        self.assertEqual(self.calls, 2)

    def test_unserializable_result_is_not_stored(self):
        self.run_memo(value={"s": {1, 2}})
        self.run_memo(value={"s": {1, 2}})
        self.assertEqual(self.calls, 2)

    def test_incomplete_scan_is_not_stored(self):
        """有输入这一轮没读成功（库被锁等）：结果照常返回，但下一轮必须重读，不能把残缺结果一直用下去。"""
        def partial():
            self.calls += 1
            if self.calls == 1:
                memo.mark_incomplete()
            return {"n": self.calls}

        self.assertEqual(memo.run("demo", {"files": "a"}, partial, self.book, self.ranges, self.cache), {"n": 1})
        self.assertEqual(memo.run("demo", {"files": "a"}, partial, self.book, self.ranges, self.cache), {"n": 2})
        self.assertEqual(memo.run("demo", {"files": "a"}, partial, self.book, self.ranges, self.cache), {"n": 2})

    def test_broken_memo_file_is_ignored(self):
        self.run_memo()
        path = os.path.join(self.cache, "memo", "demo.no-ledger.json")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write("{broken")
        self.assertEqual(self.run_memo(), {"n": 2})


class MemoAndLedger(MemoTestCase):
    def open_ledger(self, tools):
        path = os.path.join(self.work, "ledger.json")
        with open(path, "w", encoding="utf-8") as handle:
            json.dump({"v": 1, "tools": tools}, handle)
        ledger_module.activate(Ledger(path).open())
        return ledger_module.active()

    def test_changed_ledger_section_recomputes(self):
        book = self.open_ledger({"demo": {}})
        self.run_memo()
        book.data["tools"]["demo"]["2026-12-01"] = {"in": 5}
        self.assertEqual(self.run_memo(), {"n": 2})

    def test_result_is_not_stored_when_the_scan_changed_the_ledger(self):
        book = self.open_ledger({"demo": {}})

        def scan_that_writes():
            self.calls += 1
            book.data["tools"]["demo"][f"2026-12-0{self.calls}"] = {"in": self.calls}
            return {"n": self.calls}

        memo.run("demo", {"files": "a"}, scan_that_writes, self.book, self.ranges, self.cache)
        memo.run("demo", {"files": "a"}, scan_that_writes, self.book, self.ranges, self.cache)
        self.assertEqual(self.calls, 2)


    def test_runs_with_and_without_ledger_keep_their_own_results(self):
        """主刷新（带账本）和统计类命令（不带）轮流跑，不互相顶掉对方的结果。"""
        book = self.open_ledger({"demo": {}})
        self.run_memo()
        ledger_module.deactivate()
        self.run_memo()
        ledger_module.activate(book)
        self.run_memo()
        self.assertEqual(self.calls, 2)

    def test_extra_ledger_sections_are_checked(self):
        """Codex 的结果也依赖账本里 codex_reserve 一段，那段变了要重算。"""
        book = self.open_ledger({"demo": {}, "demo_reserve": {}})
        sections = ("demo", "demo_reserve")
        memo.run("demo", {"files": "a"}, self.compute(), self.book, self.ranges, self.cache, ledger_tools=sections)
        book.data["tools"]["demo_reserve"]["2026-12-01"] = {"in": 5}
        result = memo.run("demo", {"files": "a"}, self.compute(), self.book, self.ranges, self.cache,
                          ledger_tools=sections)
        self.assertEqual(result, {"n": 2})


class ClaudeUsesMemo(MemoTestCase):
    def scan(self):
        return claude.scan(self.book, self.ranges, cache_dir=self.cache, root=self.claude_root())

    def test_unchanged_logs_skip_the_scan_and_give_the_same_result(self):
        self.install_claude_fixture()
        first = self.scan()
        with mock.patch.object(claude, "_scan", side_effect=AssertionError("不该重扫")):
            self.assertEqual(json.dumps(self.scan(), sort_keys=True), json.dumps(first, sort_keys=True))

    def test_touched_log_rescans(self):
        target = self.install_claude_fixture()
        self.scan()
        log = next(os.path.join(target, name) for name in os.listdir(target) if name.endswith(".jsonl"))
        with open(log, "a", encoding="utf-8") as handle:
            handle.write("\n")
        with mock.patch.object(claude, "_scan", wraps=claude._scan) as rescan:
            self.scan()
        rescan.assert_called_once()


class GeminiUsesMemo(MemoTestCase):
    """Antigravity：没有用量的库（自动唤醒建的、空会话）是长期状态，不能挡住复用；库被锁这种临时失败才要重读。"""

    def setUp(self):
        super().setUp()
        from test_rewrite_gemini import epoch, field, generation, make_database
        folder = self.path(".gemini", "antigravity", "conversations")
        stamp = epoch("2026-12-14T10:00:00+08:00")
        make_database(os.path.join(folder, "conv-1.db"),
                      [field(1, generation("gemini-3.1-pro", 8000, 900, 2000, 300, epoch=stamp))])
        make_database(os.path.join(folder, "wake.db"),
                      [field(1, generation("gemini-3.1-pro", 5000, 5000, 0, 0, epoch=stamp))], wake=True)
        make_database(os.path.join(folder, "empty.db"), [])

    def scan(self):
        return gemini.scan(self.book, self.ranges, cache_dir=self.cache)

    def test_databases_without_usage_do_not_block_reuse(self):
        first = self.scan()
        with mock.patch.object(gemini, "_scan", side_effect=AssertionError("不该重扫")):
            self.assertEqual(json.dumps(self.scan(), sort_keys=True), json.dumps(first, sort_keys=True))

    def test_locked_database_is_read_again_next_time(self):
        real_open = gemini._shared.open_sqlite

        def locked(path, *args, **kwargs):
            if path.endswith("conv-1.db"):
                raise sqlite3.OperationalError("database is locked")
            return real_open(path, *args, **kwargs)

        with mock.patch.object(gemini._shared, "open_sqlite", side_effect=locked):
            self.scan()
        with mock.patch.object(gemini, "_scan", wraps=gemini._scan) as rescan:
            self.scan()
        rescan.assert_called_once()
