"""Claude/Codex 单轮清单复用、压缩/归档/软链接/变化/定价/历史不回退，以及全部工具空扫描的安全性测试。"""
import glob as _glob
import json
import os
import shutil
import unittest
from datetime import datetime
from pathlib import Path
from unittest import mock

from codex_support import ClaudeTestCase, CodexTestCase
from collector.core import ledger as ledger_module
from collector.core import output
from collector.core.ledger import Ledger
from collector.core.pricing import PriceBook
from collector.tools import SCANNERS, claude, codex, qoder
from rewrite_support import CollectorTestCase
from test_codex_zstd_rollout import _zstd_compress, _record as _zst_record, _token_count as _zst_token_count


def _claude_line(stamp_iso, inp=100, out=20, model="claude-sonnet-4.6", uid="u1", rid="r1", mid="m1"):
    return json.dumps({
        "type": "assistant",
        "timestamp": stamp_iso,
        "uuid": uid,
        "requestId": rid,
        "cwd": "/tmp/proj",
        "message": {
            "id": mid,
            "model": model,
            "usage": {"input_tokens": inp, "output_tokens": out},
        },
    })


def _codex_lines(stamp_iso, sid="s1", total_in=100, last_in=100, model="gpt-5.5"):
    return "\n".join([
        json.dumps({"timestamp": stamp_iso, "type": "session_meta",
                    "payload": {"id": sid, "cwd": "/tmp/proj", "model_provider": "openai"}}),
        json.dumps({"timestamp": stamp_iso, "type": "turn_context", "payload": {"model": model}}),
        json.dumps({"timestamp": stamp_iso, "type": "event_msg", "payload": {
            "type": "token_count",
            "info": {
                "total_token_usage": {"input_tokens": total_in, "cached_input_tokens": 0,
                                      "output_tokens": 10, "reasoning_output_tokens": 0},
                "last_token_usage": {"input_tokens": last_in, "cached_input_tokens": 0,
                                     "output_tokens": 10, "reasoning_output_tokens": 0},
            },
        }}),
    ]) + "\n"


def sonnet_price_book(inp):
    """给 claude-sonnet-4.6 一个覆盖价，用来验证价格变了成本跟着变。"""
    return PriceBook(catalog={}, overrides={"models": {"anthropic/claude-sonnet-4.6": {
        "in": inp, "out": inp * 5, "cache_read": inp / 10, "cache_write": inp * 1.25}}}, official={})


class ClaudeScanEfficiencyTests(ClaudeTestCase):
    def setUp(self):
        super().setUp()
        self.root = Path(self.work)
        self.claude_dir = Path(self.claude_root())
        self.claude_dir.mkdir(parents=True, exist_ok=True)

    def test_single_round_reuses_manifest_and_avoids_duplicate_stat_or_glob(self):
        now = "2026-12-15T02:00:00+00:00"
        for idx in range(5):
            path = self.claude_dir / f"proj-{idx}" / f"s{idx}.jsonl"
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(_claude_line(now, inp=50 + idx, uid=f"u{idx}", rid=f"r{idx}", mid=f"m{idx}") + "\n",
                            encoding="utf-8")
        stat_calls = []
        orig_stat = os.stat

        def counting_stat(p, *args, **kwargs):
            sp = os.fspath(p)
            if sp.endswith(".jsonl"):
                stat_calls.append(sp)
            return orig_stat(p, *args, **kwargs)

        with mock.patch("glob.glob", side_effect=AssertionError("Claude 不应重复 glob 遍历")), \
                mock.patch("os.stat", side_effect=counting_stat):
            res = self.scan_all()

        self.assertEqual(res["ranges"]["all"]["in"], sum(50 + i for i in range(5)))
        # 清单一次遍历就带回每个文件的 stat，后面解析、对账都不再 stat
        self.assertEqual(len(stat_calls), 0, f"os.stat 被额外重复调用: {stat_calls}")

    def test_symlinks_cycles_change_reprice_and_ledger_preservation(self):
        self.use_ledger()
        now = "2026-12-15T02:00:00+00:00"
        target_dir = self.root / "external_proj"
        target_dir.mkdir()
        (target_dir / "real.jsonl").write_text(_claude_line(now, inp=100) + "\n", encoding="utf-8")

        link_dir = self.claude_dir / "linked_proj"
        os.symlink(target_dir, link_dir)
        os.symlink(self.claude_dir, target_dir / "loop_back")   # 目录环路软链接，不能死循环

        direct_dir = self.claude_dir / "direct_proj"
        direct_dir.mkdir()
        link_file = direct_dir / "linked.jsonl"
        linked_target = self.root / "standalone.jsonl"
        linked_target.write_text(_claude_line(now, inp=40, uid="u2", rid="r2", mid="m2") + "\n", encoding="utf-8")
        os.symlink(linked_target, link_file)

        first = self.scan_all()
        self.assertEqual(first["ranges"]["all"]["in"], 140)
        first_cost = first["ranges"]["all"]["cost"]
        self.assertGreater(first_cost, 0)

        # 同长改写 + 更新 mtime：变化检测必须生效
        old_st = linked_target.stat()
        linked_target.write_text(_claude_line(now, inp=99, uid="u2", rid="r2", mid="m2") + "\n", encoding="utf-8")
        os.utime(linked_target, ns=(old_st.st_atime_ns, old_st.st_mtime_ns + 5_000_000))
        self.assertEqual(self.scan_all()["ranges"]["all"]["in"], 199)

        # 价格变了，成本跟着变（成本在读取时按当前价格算，缓存里的 token 不动）
        repriced = claude.scan(sonnet_price_book(6.0), self.ranges, cache_dir=self.cache, root=self.claude_root())
        self.assertGreater(repriced["ranges"]["all"]["cost"], first_cost)

        # 源目录整体消失后，账本历史不回退
        for p in (link_file, link_dir):
            p.unlink()
        shutil.rmtree(self.claude_dir)
        self.assertEqual(self.scan_all()["ranges"]["all"]["in"], 199)

    def test_claude_symlink_dedupe_deterministic_path_cycles_and_single_traversal(self):
        now = "2026-12-15T02:00:00+00:00"
        real_dir = self.claude_dir / "proj-m"
        real_dir.mkdir()
        real_file = real_dir / "s1.jsonl"
        real_file.write_text(_claude_line(now, inp=100, uid="u1", rid="r1", mid="m1") + "\n", encoding="utf-8")

        # 两条软链接指向同一文件/目录，加上目录环路
        link_a_dir = self.claude_dir / "proj-a"
        link_a_dir.mkdir()
        os.symlink(real_file, link_a_dir / "link.jsonl")
        os.symlink(real_dir, self.claude_dir / "proj-z")
        os.symlink(self.claude_dir, real_dir / "loop")

        orig_scandir = os.scandir

        def ordered_scandir(reverse, seen=None):
            def wrapper(path="."):
                if seen is not None:
                    seen.append(os.path.realpath(path))

                class _Ctx:
                    def __init__(self, entries):
                        self._entries = entries

                    def __enter__(self):
                        return iter(self._entries)

                    def __exit__(self, *args):
                        return False

                with orig_scandir(path) as it:
                    items = list(it)
                items.sort(key=lambda e: e.name, reverse=reverse)
                return _Ctx(items)
            return wrapper

        scandir_paths = []
        with mock.patch("os.scandir", side_effect=ordered_scandir(False, scandir_paths)):
            res1 = self.scan_all()
        # 同轮每个真实目录仅遍历一次
        self.assertEqual(len(scandir_paths), len(set(scandir_paths)))
        keys1 = list(self.cache_files("claude"))

        shutil.rmtree(self.cache)
        with mock.patch("os.scandir", side_effect=ordered_scandir(True)):
            res2 = self.scan_all()
        keys2 = list(self.cache_files("claude"))

        self.assertEqual(res1["ranges"]["all"]["in"], 100)
        self.assertEqual(res2["ranges"]["all"]["in"], 100)
        self.assertEqual(res1["ranges"]["all"]["sessions"], 1)
        self.assertEqual(res2["ranges"]["all"]["sessions"], 1)
        self.assertEqual(sorted(keys1), sorted(keys2))
        # 稳定优先选取字母序靠前的路径
        self.assertEqual(keys1, [str(link_a_dir / "link.jsonl")])

    def cache_files(self, tool):
        with open(os.path.join(self.cache, f"{tool}.json"), encoding="utf-8") as handle:
            return json.load(handle)["files"]


class CodexScanEfficiencyTests(CodexTestCase):
    def setUp(self):
        super().setUp()
        self.root = Path(self.work)
        self.sessions = Path(self.home, ".codex", "sessions")
        self.archived = Path(self.home, ".codex", "archived_sessions")
        self.sessions.mkdir(parents=True)
        self.archived.mkdir(parents=True)

    def test_single_round_discovers_and_stats_once_across_memo_perf_and_core(self):
        now_iso = "2026-12-15T02:00:00+00:00"
        for idx in range(4):
            p = self.sessions / "2026" / "12" / f"1{idx}" / f"rollout-2026-12-1{idx}T00-00-00-s{idx}.jsonl"
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(_codex_lines(now_iso, sid=f"s{idx}", total_in=50 + idx, last_in=50 + idx), encoding="utf-8")

        stat_calls = []
        orig_stat = os.stat

        def counting_stat(p, *args, **kwargs):
            sp = os.fspath(p)
            if "rollout-" in sp:
                stat_calls.append(sp)
            return orig_stat(p, *args, **kwargs)

        with mock.patch("glob.glob", side_effect=AssertionError("Codex 不应重复 glob 遍历")), \
                mock.patch.object(codex, "manifest", wraps=codex.manifest) as discover, \
                mock.patch("os.stat", side_effect=counting_stat):
            res = self.scan()

        self.assertEqual(res["ranges"]["all"]["in"], sum(50 + i for i in range(4)))
        # 一轮中目录清单只发现一次（复用判断、解析、汇总共用），其间不再 os.stat 日志文件
        self.assertEqual(discover.call_count, 1)
        self.assertEqual(stat_calls, [])

    def test_zst_archived_symlinks_change_reprice_and_ledger_preserved(self):
        os.environ.pop("TOKEI_NO_SCAN_MEMO", None)   # 复用开着也要对：文件变了、价格变了都得重算
        self.addCleanup(ledger_module.deactivate)
        ledger_module.activate(Ledger(os.path.join(self.work, "ledger.json"), today=self.ranges.today).open())
        now_iso = "2026-12-15T02:00:00+00:00"
        active_file = self.sessions / "2026" / "12" / "13" / "rollout-2026-12-13T01-00-00-a.jsonl"
        active_file.parent.mkdir(parents=True, exist_ok=True)
        active_file.write_text(_codex_lines(now_iso, sid="a", total_in=100, last_in=100), encoding="utf-8")

        # 归档目录里的 .jsonl.zst 与软链接文件 + 环路软链接
        zst_payload = "\n".join([
            _zst_record(now_iso, type="session_meta", payload={"id": "z1", "cwd": "/tmp/p"}),
            _zst_record(now_iso, type="turn_context", payload={"model": "gpt-5.5"}),
            _zst_token_count(now_iso, (80, 0, 5, 0), (80, 0, 5, 0)),
        ]) + "\n"
        compressed = _zstd_compress(zst_payload.encode("utf-8"))
        if compressed is None:
            self.skipTest("no zstd encoder available")
        arch_dir = self.archived / "2026"
        arch_dir.mkdir(parents=True)
        (arch_dir / "rollout-2026-12-12T00-00-00-z1.jsonl.zst").write_bytes(compressed)

        ext_dir = self.root / "ext_codex"
        ext_dir.mkdir()
        (ext_dir / "rollout-2026-12-13T02-00-00-ext.jsonl").write_text(
            _codex_lines(now_iso, sid="ext", total_in=60, last_in=60), encoding="utf-8")
        os.symlink(ext_dir, self.sessions / "linked")
        os.symlink(self.sessions, ext_dir / "cycle")

        first = self.scan()
        self.assertEqual(first["ranges"]["all"]["in"], 240)
        first_cost = first["ranges"]["all"]["cost"]

        # 增量追加后再次扫描
        old_st = active_file.stat()
        with open(active_file, "a", encoding="utf-8") as fh:
            fh.write(json.dumps({
                "timestamp": now_iso, "type": "event_msg", "payload": {
                    "type": "token_count",
                    "info": {
                        "total_token_usage": {"input_tokens": 130, "cached_input_tokens": 0,
                                              "output_tokens": 15, "reasoning_output_tokens": 0},
                        "last_token_usage": {"input_tokens": 30, "cached_input_tokens": 0,
                                             "output_tokens": 5, "reasoning_output_tokens": 0},
                    },
                },
            }) + "\n")
        os.utime(active_file, ns=(old_st.st_atime_ns, old_st.st_mtime_ns + 5_000_000))
        self.assertEqual(self.scan()["ranges"]["all"]["in"], 270)

        # 价格变了重算，不丢压缩/归档文件的成本
        book = PriceBook(catalog={}, overrides={"models": {"openai/gpt-5.5": {
            "in": 10.0, "out": 40.0, "cache_read": 1.0, "cache_write": 0.0}}}, official={})
        repriced = codex.scan(book, self.ranges, cache_dir=self.cache)
        self.assertGreater(repriced["ranges"]["all"]["cost"], first_cost)

        # 源目录全部删除后账本保留历史
        shutil.rmtree(self.sessions)
        shutil.rmtree(self.archived)
        self.assertEqual(self.scan()["ranges"]["all"]["in"], 270)

    def test_codex_rollout_order_prefers_active_then_archived_sorted_and_dedupes_symlinks(self):
        now_iso = "2026-12-15T02:00:00+00:00"
        # 故意先建 z 再建 a、先建归档再建当前，验证不依赖文件系统目录顺序
        arch_b = self.archived / "2026" / "12" / "02" / "rollout-b.jsonl"
        arch_a = self.archived / "2026" / "12" / "01" / "rollout-a.jsonl"
        act_b = self.sessions / "2026" / "12" / "02" / "rollout-b.jsonl"
        act_a = self.sessions / "2026" / "12" / "01" / "rollout-a.jsonl"
        for p, sid in ((arch_b, "arch-b"), (arch_a, "arch-a"), (act_b, "act-b"), (act_a, "act-a")):
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(_codex_lines(now_iso, sid=sid, total_in=10, last_in=10), encoding="utf-8")

        # 归档里放一个指向当前目录的软链接，必须去重，且不能颠倒当前目录优先顺序
        os.symlink(act_a, self.archived / "rollout-dup-to-active.jsonl")
        # 同一会话在 sessions/ 与 archived_sessions/ 均有完全相同副本时，sessions/ 优先保留
        tie_act = self.sessions / "2026" / "12" / "03" / "rollout-tie.jsonl"
        tie_arch = self.archived / "2026" / "12" / "03" / "rollout-tie.jsonl"
        tie_payload = _codex_lines(now_iso, sid="tie-session", total_in=25, last_in=25)
        tie_act.parent.mkdir(parents=True, exist_ok=True)
        tie_arch.parent.mkdir(parents=True, exist_ok=True)
        tie_act.write_text(tie_payload, encoding="utf-8")
        tie_arch.write_text(tie_payload, encoding="utf-8")

        files = [path for path, _st in codex.manifest()]
        expected = [str(p.resolve()) for p in (act_a, act_b, tie_act, arch_a, arch_b, tie_arch)]
        self.assertEqual(files, expected)

        res = self.scan()
        self.assertEqual(res["ranges"]["all"]["in"], 65)
        with open(os.path.join(self.cache, "codex.json"), encoding="utf-8") as handle:
            cached = json.load(handle)["files"]
        kept = codex.canonical_copies(cached)
        self.assertIn(str(tie_act.resolve()), kept)
        self.assertNotIn(str(tie_arch.resolve()), kept)


class QoderCliScanEfficiencyTests(CollectorTestCase):
    def test_scan_qodercli_globs_once_per_pattern(self):
        now_iso = "2026-12-15T02:00:00+00:00"
        qdir = Path(self.home, "qodercli")
        proj = qdir / "proj1"
        sub = proj / "sub_sess" / "subagents"
        sub.mkdir(parents=True)
        line = json.dumps({"timestamp": now_iso, "type": "assistant",
                           "message": {"model": "qoder-1", "usage": {"input_tokens": 12, "output_tokens": 3}}})
        (proj / "main.jsonl").write_text(line + "\n", encoding="utf-8")
        (sub / "child.jsonl").write_text(line + "\n", encoding="utf-8")
        with mock.patch.dict(os.environ, {"TOKEI_QODERCLI_DIR": str(qdir)}), \
                mock.patch("glob.glob", wraps=_glob.glob) as glob_mock:
            qoder.scan_cli(self.book, self.ranges, cache_dir=self.cache)
        self.assertEqual(glob_mock.call_count, 2)


class EmptyScanEntrancesTests(CollectorTestCase):
    def test_empty_home_does_not_bloat_scan_cache_or_memo(self):
        os.environ.pop("TOKEI_NO_SCAN_MEMO", None)
        ledger = Ledger(os.path.join(self.work, "ledger.json"), today=self.ranges.today)
        with mock.patch.dict(os.environ, {"TOKEI_QODERCLI_DIR": os.path.join(self.work, "no-qcli"),
                                          "TOKEI_QODERCLI_CN_DIR": os.path.join(self.work, "no-qcli-cn")}):
            result = output.collect(SCANNERS, list(SCANNERS), cache_dir=self.cache, with_days=True,
                                    now=datetime(2026, 12, 15, 12, 0).astimezone(), ledger=ledger)
        self.addCleanup(ledger_module.deactivate)
        self.assertEqual(result["errors"], {})
        # 空工具不该留下按工具的解析缓存占位；只有走结果复用的几个工具各留一份很小的复用结果
        left = sorted(os.listdir(self.cache)) if os.path.isdir(self.cache) else []
        self.assertEqual(left, ["memo"], f"空扫描写入了多余缓存: {left}")
        memo_dir = os.path.join(self.cache, "memo")
        names = sorted(os.listdir(memo_dir))
        tools = {name.split(".")[0] for name in names}
        self.assertEqual(tools, {"claude", "codex", "gemini", "workbuddy", "workbuddy_ai", "codebuddy"})
        for name in names:
            self.assertLess(os.path.getsize(os.path.join(memo_dir, name)), 4096, f"{name} 复用结果过大")

    def test_missing_dirs_and_dbs_never_drop_existing_ledger_across_scanners(self):
        today = self.ranges.today.isoformat()
        sample_day = {"in": 123, "out": 45, "cr": 0, "cw": 0, "reason": 0, "cost": 0.5, "models": {}}
        names = ("claude", "codex", "gemini", "deepseek_harness", "opencode", "zcode", "devin", "minimax",
                 "mimocode", "qwencode", "workbuddy")
        tools = {name: {today: dict(sample_day, **({"cached": 0, "thoughts": 0} if name == "gemini" else {}))}
                 for name in names}
        path = os.path.join(self.work, "ledger.json")
        Path(path).write_text(json.dumps({"v": 1, "tools": tools}))
        self.addCleanup(ledger_module.deactivate)
        ledger_module.activate(Ledger(path, today=self.ranges.today).open())
        for name in names:
            with self.subTest(tool=name):
                out = SCANNERS[name](self.book, self.ranges, cache_dir=self.cache)
                self.assertEqual(out["ranges"]["today"]["in"], 123, f"{name} 没目录时丢了账本")


if __name__ == "__main__":
    unittest.main()
