"""整工具结果复用（scan memo）与账本单边规整的正确性。

复用逻辑的底线：输入有任何变化（文件、价格、日期边界、账本、时区、脚本本身）都必须重算，
不能返回旧值；账本被这一轮对账改动过时不能存结果。
"""
import json
import os
import random
import tempfile
import unittest
from datetime import datetime, timedelta
from pathlib import Path
from unittest import mock

from test_codex_limits import USAGE


def _reference_ledger_values(left, right, subtract=False):
    """快路径之前的 _ledger_values 原文，作为对照。"""
    result = {}
    for key in left.keys() | right.keys():
        if key == "_sources":
            continue
        a, b = left.get(key), right.get(key)
        if key == "perf":
            result[key] = USAGE._ledger_perf_values(a, b, subtract)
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
            self.assertEqual(USAGE._ledger_values({}, day), _reference_ledger_values({}, day), day)
            self.assertEqual(USAGE._ledger_values(day, {}), _reference_ledger_values(day, {}), day)

    def test_two_sided_merge_and_subtract_unchanged(self):
        rng = random.Random(7)
        for _ in range(1500):
            left, right = _random_day(rng), _random_day(rng)
            for subtract in (False, True):
                self.assertEqual(USAGE._ledger_values(left, right, subtract),
                                 _reference_ledger_values(left, right, subtract), (left, right))

    def test_result_never_aliases_input_containers(self):
        day = {"models": {"m": {"in": 1}}, "hours": [1] * 24, "projects": ["a"]}
        merged = USAGE._ledger_values({}, day)
        merged["models"]["m"]["in"] = 99
        merged["hours"][0] = 99
        self.assertEqual(day["models"]["m"]["in"], 1)
        self.assertEqual(day["hours"][0], 1)


class NormalizeSlashedTests(unittest.TestCase):
    def test_slashed_names_cached_and_bare_names_not(self):
        for name in ("anthropic/Claude-Opus-4.8", "vercel/meta/muse-spark", "x ai/foo:free",
                     "custom-local:a/b", "openai/gpt-5.5"):
            self.assertEqual(USAGE._normalize_slashed(name), USAGE._normalize(name), name)
        # 不带 "/" 的会查目录索引，不能被缓存住
        with mock.patch.object(USAGE, "_normalize", side_effect=["a", "b"]) as normalize:
            self.assertEqual(USAGE._normalize_slashed("bare-model"), "a")
            self.assertEqual(USAGE._normalize_slashed("bare-model"), "b")
            self.assertEqual(normalize.call_count, 2)


class ScanMemoCodecTests(unittest.TestCase):
    def test_sets_survive_a_json_round_trip(self):
        value = {"ranges": {"all": {"sessions": {"b", "a"}, "models": {"m": {"in": 3, "cost": 0.5}}}},
                 "cur": {"name": "x", "list": [1, 2]}}
        again = USAGE._scan_memo_decode(json.loads(json.dumps(USAGE._scan_memo_encode(value))))
        self.assertEqual(again, value)
        self.assertIsInstance(again["ranges"]["all"]["sessions"], set)


class ScanMemoReuseTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.claude = root / "claude"
        self.claude.mkdir()
        self.session = self.claude / "proj" / "s.jsonl"
        self.session.parent.mkdir()
        self.cache_dir = root / "cache"
        self.cache_dir.mkdir()
        self.patches = [
            mock.patch.object(USAGE, "CLAUDE_DIR", str(self.claude)),
            mock.patch.object(USAGE, "_LEDGER_FILE", str(root / "ledger.json")),
            mock.patch.object(USAGE, "_SCAN_CACHE_FILE", str(self.cache_dir / "scan_cache.json")),
            mock.patch.dict(USAGE._LEDGER_CACHE, data={"v": 1, "tools": {}}, dirty=False, urgent=False),
            mock.patch.dict(USAGE._SCAN_MEMO, active=True, entries=None, pending={}),
            mock.patch.dict(os.environ, {"TOKEI_NO_SCAN_MEMO": "0"}),
        ]
        for patch in self.patches:
            patch.start()
        self.write_events([100])
        self.cache = {"v": USAGE._SCAN_CACHE_VERSION}
        self.bounds = USAGE.range_bounds()

    def tearDown(self):
        for patch in reversed(self.patches):
            patch.stop()
        self.tmp.cleanup()

    def write_events(self, tokens, mtime_bump=0):
        stamp = datetime.now().astimezone()
        lines = []
        for index, count in enumerate(tokens):
            lines.append(json.dumps({
                "type": "assistant", "timestamp": (stamp - timedelta(seconds=index)).isoformat(),
                "uuid": f"u{index}", "requestId": f"r{index}", "cwd": "/tmp/p",
                "message": {"id": f"m{index}", "model": "claude-sonnet-4.6",
                            "usage": {"input_tokens": count, "output_tokens": 1}}}))
        self.session.write_text("\n".join(lines) + "\n", encoding="utf-8")
        if mtime_bump:
            st = self.session.stat()
            os.utime(self.session, ns=(st.st_atime_ns, st.st_mtime_ns + mtime_bump))

    def scan(self):
        return USAGE.scan_claude(self.bounds, self.cache)

    def settle(self):
        """跑到账本稳定（对账不再改动），并把结果落进 memo。"""
        for _ in range(3):
            result = self.scan()
            USAGE._scan_memo_flush()
        return result

    def forbid_rescan(self):
        return mock.patch.object(USAGE, "_scan_claude_uncached",
                                 side_effect=AssertionError("命中复用时不该重新扫描"))

    def test_second_identical_run_is_served_from_memo(self):
        first = self.settle()
        with self.forbid_rescan():
            again = self.scan()
        self.assertEqual(again, first)
        self.assertEqual(again["ranges"]["all"]["in"], 100)
        self.assertIsInstance(again["ranges"]["all"]["sessions"], set)

    def test_ledger_changing_run_is_not_stored(self):
        # 第一次对账会把今天的数写进账本（账本变了）：这一轮不能存结果
        self.scan()
        self.assertEqual(USAGE._SCAN_MEMO["pending"], {})

    def test_new_log_content_invalidates(self):
        self.settle()
        self.write_events([100, 250], mtime_bump=1_000_000_000)
        result = self.scan()
        self.assertEqual(result["ranges"]["all"]["in"], 350)

    def test_same_size_rewrite_with_new_mtime_invalidates(self):
        self.settle()
        self.write_events([999], mtime_bump=5_000_000_000)   # 同样一行、同样长度，数字变了
        self.assertEqual(self.scan()["ranges"]["all"]["in"], 999)

    def test_deleted_log_invalidates(self):
        self.settle()
        self.session.unlink()
        result = self.scan()   # 账本兜底仍保留历史，但必须重新对账而不是照搬旧结果
        self.assertEqual(result["ranges"]["all"]["in"], 100)
        self.assertEqual(len(result["ranges"]["all"]["sessions"]), 0)

    def test_different_range_boundaries_invalidate(self):
        self.settle()
        shifted = dict(self.bounds)
        shifted["week"] = self.bounds["week"] - timedelta(days=1)
        with mock.patch.object(USAGE, "_scan_claude_uncached",
                               wraps=USAGE._scan_claude_uncached) as scan:
            USAGE.scan_claude(shifted, self.cache)
        scan.assert_called_once()

    def test_external_ledger_change_invalidates(self):
        self.settle()
        USAGE._LEDGER_CACHE["data"]["tools"]["claude"]["2026-01-01"] = {"in": 5, "out": 0, "cr": 0,
                                                                      "cw": 0, "cost": 0.0}
        with mock.patch.object(USAGE, "_scan_claude_uncached",
                               wraps=USAGE._scan_claude_uncached) as scan:
            self.scan()
        scan.assert_called_once()

    def test_price_tz_or_script_change_invalidate(self):
        self.settle()
        for name, value in (("_PRICING_FINGERPRINT", "other-prices"),):
            with self.subTest(name), mock.patch.object(USAGE, name, value), \
                    mock.patch.object(USAGE, "_scan_claude_uncached",
                                      wraps=USAGE._scan_claude_uncached) as scan:
                self.scan()
                scan.assert_called_once()
        with self.subTest("tz"), mock.patch.dict(os.environ, {"TZ": "Pacific/Auckland"}), \
                mock.patch.object(USAGE, "_scan_claude_uncached",
                                  wraps=USAGE._scan_claude_uncached) as scan:
            self.scan()
            scan.assert_called_once()
        other = Path(self.tmp.name, "usage.30s.py")
        other.write_text("# a different collector build\n")
        with self.subTest("script"), mock.patch.object(USAGE, "__file__", str(other)), \
                mock.patch.object(USAGE, "_scan_claude_uncached",
                                  wraps=USAGE._scan_claude_uncached) as scan:
            self.scan()
            scan.assert_called_once()

    def test_pending_price_change_and_switches_bypass(self):
        self.settle()
        self.cache["_pricing_changed"] = True
        with mock.patch.object(USAGE, "_scan_claude_uncached",
                               wraps=USAGE._scan_claude_uncached) as scan:
            self.scan()
        scan.assert_called_once()
        self.cache.pop("_pricing_changed")
        with mock.patch.dict(os.environ, {"TOKEI_NO_SCAN_MEMO": "1"}), \
                mock.patch.object(USAGE, "_scan_claude_uncached",
                                  wraps=USAGE._scan_claude_uncached) as scan:
            self.scan()
        scan.assert_called_once()
        with mock.patch.dict(USAGE._SCAN_MEMO, active=False), \
                mock.patch.object(USAGE, "_scan_claude_uncached",
                                  wraps=USAGE._scan_claude_uncached) as scan:
            self.scan()
        scan.assert_called_once()

    def test_memo_survives_a_new_process(self):
        first = self.settle()
        USAGE._SCAN_MEMO["entries"] = None   # 新进程：内存里什么都没有，只有落盘的文件
        self.assertTrue(Path(self.cache_dir, "scan_memo.json").exists())
        with self.forbid_rescan():
            self.assertEqual(self.scan(), first)

    def test_corrupt_memo_file_is_ignored(self):
        first = self.settle()
        Path(self.cache_dir, "scan_memo.json").write_text("{not json")
        USAGE._SCAN_MEMO["entries"] = None
        self.assertEqual(self.scan(), first)


if __name__ == "__main__":
    unittest.main()
