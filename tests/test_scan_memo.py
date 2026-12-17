"""整工具结果复用（scan memo）与账本合并的正确性。

复用逻辑的底线：输入有任何变化（文件、价格、日期边界、账本、时区、采集器代码本身）都必须重算，
不能返回旧值；账本被这一轮对账改动过时不能存结果。
"""
import json
import os
import random
import unittest
from datetime import date, timedelta
from unittest import mock

from codex_support import ClaudeTestCase, at, claude_assistant, claude_user
from collector.core import ledger as ledger_module
from collector.core import memo
from collector.core.pricing import PriceBook
from collector.tools import claude


def _reference_ledger_values(left, right, subtract=False):
    """两边都有值时的通用合并（慢路径）原文，作为对照。"""
    result = {}
    for key in left.keys() | right.keys():
        if key == "_sources":
            continue
        a, b = left.get(key), right.get(key)
        if key == "perf":
            result[key] = ledger_module._perf_combine(a, b, subtract)
        elif isinstance(a, dict) or isinstance(b, dict):
            result[key] = _reference_ledger_values(a if isinstance(a, dict) else {},
                                                   b if isinstance(b, dict) else {}, subtract)
        elif key.startswith("_"):
            result[key] = max(a or 0, b or 0)
        elif isinstance(a, (int, float)) or isinstance(b, (int, float)):
            result[key] = max((a or 0) - (b or 0), 0) if subtract else (a or 0) + (b or 0)
        elif key == "hours":
            aa, bb = a or [0] * 24, b or [0] * 24
            result[key] = [max(x - y, 0) if subtract else x + y for x, y in zip(aa, bb)]
        elif isinstance(a, (list, set)) or isinstance(b, (list, set)):
            result[key] = sorted(set(a or []) - set(b or []) if subtract else set(a or []) | set(b or []))
        elif a is not None or b is not None:
            result[key] = a if subtract else b if b is not None else a
    return result


def _random_day(rng, depth=0):
    day = {}
    for key in ("in", "out", "cr", "cw", "reason", "cached", "cost", "cost_cny", "credits"):
        if rng.random() < 0.6:
            day[key] = rng.choice([0, 0.0, 1, 7, 12.5, 3.25, True, None])
    if rng.random() < 0.5:
        day["hours"] = [rng.choice([0, 1, 5, 40]) for _ in range(rng.choice([24, 24, 24, 10]))]
    if rng.random() < 0.3:
        day["hours"] = None
    if rng.random() < 0.5:
        day["projects"] = rng.sample(["a", "b", "c", "d"], rng.randint(0, 3))
    if rng.random() < 0.3:
        day["sessions"] = set(rng.sample(["s1", "s2", "s3"], rng.randint(0, 3)))
    for key in ("_accounting_version", "_ledger_version", "_updated"):
        if rng.random() < 0.3:
            day[key] = rng.choice([0, 3, 7, None])
    if rng.random() < 0.3:
        day["note"] = rng.choice(["x", None])
    if rng.random() < 0.2:
        day["_sources"] = {"zzz": {"in": 1}}
    if depth < 2 and rng.random() < 0.6:
        day["models"] = {name: _random_day(rng, depth + 1)
                         for name in rng.sample(["m1", "m2", "_m3", "perf"], rng.randint(0, 3))
                         if name != "perf"}
    if rng.random() < 0.4:
        day["perf"] = {name: {"o": rng.randint(0, 9), "n": rng.randint(0, 9),
                              "g": rng.choice([0, 1.25, 8.5]),
                              **({"t": {"1": rng.randint(0, 3)}} if rng.random() < 0.5 else {})}
                       for name in rng.sample(["m1", "m2"], rng.randint(0, 2))}
    return day


class LedgerOneSideTests(unittest.TestCase):
    def test_one_sided_merge_matches_the_generic_merge(self):
        rng = random.Random(20261109)
        for _ in range(3000):
            day = _random_day(rng)
            self.assertEqual(ledger_module.combine({}, day), _reference_ledger_values({}, day), day)
            self.assertEqual(ledger_module.combine(day, {}), _reference_ledger_values(day, {}), day)

    def test_two_sided_merge_and_subtract_unchanged(self):
        rng = random.Random(7)
        for _ in range(1500):
            left, right = _random_day(rng), _random_day(rng)
            for subtract in (False, True):
                self.assertEqual(ledger_module.combine(left, right, subtract),
                                 _reference_ledger_values(left, right, subtract), (left, right))

    def test_result_never_aliases_input_containers(self):
        day = {"models": {"m": {"in": 1}}, "hours": [1] * 24, "projects": ["a"]}
        merged = ledger_module.combine({}, day)
        merged["models"]["m"]["in"] = 99
        merged["hours"][0] = 99
        self.assertEqual(day["models"]["m"]["in"], 1)
        self.assertEqual(day["hours"][0], 1)


class NormalizeSlashedTests(unittest.TestCase):
    def test_slashed_and_bare_names_resolve_the_same_with_or_without_the_memo(self):
        book = PriceBook(catalog={}, overrides={}, official={})
        for name in ("anthropic/Claude-Opus-4.8", "vercel/meta/muse-spark", "x ai/foo:free",
                     "custom-local:a/b", "openai/gpt-5.5", "bare-model"):
            with self.subTest(name):
                fresh = PriceBook(catalog={}, overrides={}, official={})
                self.assertEqual(book.identity(name), fresh._identity(name))
                self.assertEqual(book.identity(name), book.identity(name))   # 第二次走记忆，结果不变

    def test_the_memo_belongs_to_one_book_so_a_new_alias_takes_effect_in_a_new_book(self):
        before = PriceBook(catalog={}, overrides={}, official={})
        self.assertEqual(before.identity("bare-model"), before.identity("bare-model"))
        after = PriceBook(catalog={}, overrides={"aliases": {"bare-model": "openai/gpt-5.5"}}, official={})
        self.assertNotEqual(after.identity("bare-model"), before.identity("bare-model"))


class ScanMemoCodecTests(ClaudeTestCase):
    def test_a_stored_result_reads_back_equal_to_a_fresh_scan(self):
        # 旧脚本的结果里有集合，存盘要编码；新采集器的扫描结果全是 JSON 能表示的类型，原样存读
        os.environ.pop("TOKEI_NO_SCAN_MEMO", None)
        self.write("p/s.jsonl", [claude_user("u0", self.now), claude_assistant("m0", self.now, inp=100, out=1)])
        first = self.scan_all()
        self.assertEqual(json.loads(json.dumps(first)), first)
        again = self.scan_all()
        self.assertEqual(again, first)
        self.assertIsInstance(again["ranges"]["all"]["sessions"], int)


class ScanMemoReuseTests(ClaudeTestCase):
    def setUp(self):
        super().setUp()
        os.environ.pop("TOKEI_NO_SCAN_MEMO", None)   # 基类为工具测试关掉了，这里要开
        self.addCleanup(ledger_module.deactivate)
        self.use_ledger()
        self.session = self.write_events([100])

    def write_events(self, tokens, mtime_bump=0):
        lines = []
        for index, count in enumerate(tokens):
            when = self.now - timedelta(seconds=index)
            lines += [claude_user(f"u{index}", when), claude_assistant(f"m{index}", when, inp=count, out=1)]
        path = self.write("proj/s.jsonl", lines)
        if mtime_bump:
            st = os.stat(path)
            os.utime(path, ns=(st.st_atime_ns, st.st_mtime_ns + mtime_bump))
        return path

    def settle(self):
        """跑到账本稳定（对账不再改动），并把结果落进复用文件。"""
        for _ in range(3):
            result = self.scan_all()
            self.ledger.flush()
        return result

    def forbid_rescan(self):
        return mock.patch.object(claude, "_scan", side_effect=AssertionError("命中复用时不该重新扫描"))

    def rescans(self, call=None):
        with mock.patch.object(claude, "_scan", wraps=claude._scan) as scan:
            (call or self.scan_all)()
        scan.assert_called_once()

    def test_second_identical_run_is_served_from_memo(self):
        first = self.settle()
        with self.forbid_rescan():
            again = self.scan_all()
        self.assertEqual(again, first)
        self.assertEqual(again["ranges"]["all"]["in"], 100)

    def test_ledger_changing_run_is_not_stored(self):
        # 第一次对账会把今天的数写进账本（账本变了）：这一轮不能存结果
        self.scan_all()
        self.assertFalse(os.path.exists(os.path.join(self.cache, "memo", "claude.ledger.json")))

    def test_new_log_content_invalidates(self):
        self.settle()
        self.write_events([100, 250], mtime_bump=1_000_000_000)
        self.assertEqual(self.scan_all()["ranges"]["all"]["in"], 350)

    def test_same_size_rewrite_with_new_mtime_invalidates(self):
        self.settle()
        self.write_events([999], mtime_bump=5_000_000_000)   # 同样一行、同样长度，数字变了
        self.assertEqual(self.scan_all()["ranges"]["all"]["in"], 999)

    def test_deleted_log_invalidates(self):
        self.settle()
        os.unlink(self.session)
        result = self.scan_all()   # 账本兜底仍保留历史，但必须重新对账而不是照搬旧结果
        self.assertEqual(result["ranges"]["all"]["in"], 100)
        self.assertEqual(result["ranges"]["all"]["sessions"], 0)

    def test_different_range_boundaries_invalidate(self):
        self.settle()
        self.ranges.today = self.ranges.today + timedelta(days=1)
        self.rescans()

    def test_external_ledger_change_invalidates(self):
        self.settle()
        self.ledger.data["tools"]["claude"]["2026-01-01"] = {"in": 5, "out": 0, "cr": 0, "cw": 0, "cost": 0.0}
        self.rescans()

    def test_price_tz_or_code_change_invalidate(self):
        self.settle()
        other = PriceBook(catalog={}, overrides={"x/model": {"in": 1, "out": 2}}, official={})
        with self.subTest("price"):
            self.rescans(lambda: claude.scan(other, self.ranges, cache_dir=self.cache, root=self.claude_root()))
        self.settle()
        with self.subTest("tz"), mock.patch.dict(os.environ, {"TZ": "Pacific/Auckland"}):
            self.rescans()
        self.settle()
        with self.subTest("code"), mock.patch.dict(memo._CODE, {"value": "a different collector build"}):
            self.rescans()

    def test_switches_bypass(self):
        self.settle()
        with mock.patch.dict(os.environ, {"TOKEI_NO_SCAN_MEMO": "1"}):
            self.rescans()

    def test_memo_survives_a_new_process(self):
        first = self.settle()
        # 新进程：内存里什么都没有，只有落盘的账本和复用文件
        memo._CODE.clear()
        self.use_ledger(reload=True)
        with self.forbid_rescan():
            self.assertEqual(self.scan_all(), first)

    def test_corrupt_memo_file_is_ignored(self):
        first = self.settle()
        directory = os.path.join(self.cache, "memo")
        for name in os.listdir(directory):
            with open(os.path.join(directory, name), "w", encoding="utf-8") as handle:
                handle.write("{not json")
        self.assertEqual(self.scan_all(), first)


if __name__ == "__main__":
    unittest.main()
