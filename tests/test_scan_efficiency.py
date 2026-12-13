"""Claude/Codex 单轮清单复用、压缩/归档/软链接/变化/定价/历史不回退，以及 28 入口空扫描安全性测试。"""
import contextlib
import json
import os
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest import mock

from test_codex_limits import USAGE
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


class ClaudeScanEfficiencyTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.claude_dir = self.root / "claude_projects"
        self.claude_dir.mkdir()
        self.cache_dir = self.root / "cache"
        self.cache_dir.mkdir()
        patches = [
            mock.patch.object(USAGE, "CLAUDE_DIR", str(self.claude_dir)),
            mock.patch.object(USAGE, "_LEDGER_FILE", str(self.root / "ledger.json")),
            mock.patch.object(USAGE, "_SCAN_CACHE_FILE", str(self.cache_dir / "scan_cache.json")),
            mock.patch.dict(USAGE._LEDGER_CACHE, data={"v": 1, "tools": {}}, dirty=False, urgent=False),
            mock.patch.dict(USAGE._SCAN_MEMO, active=True, entries=None, pending={}),
            mock.patch.dict(os.environ, {"TOKEI_NO_SCAN_MEMO": "0"}),
        ]
        for patcher in patches:
            patcher.start()
            self.addCleanup(patcher.stop)

    def test_single_round_reuses_manifest_and_avoids_duplicate_stat_or_glob(self):
        now = datetime.now().astimezone().isoformat()
        files = []
        for idx in range(5):
            path = self.claude_dir / f"proj-{idx}" / f"s{idx}.jsonl"
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(_claude_line(now, inp=50 + idx, uid=f"u{idx}", rid=f"r{idx}", mid=f"m{idx}") + "\n",
                            encoding="utf-8")
            files.append(str(path))

        bounds = USAGE.range_bounds()
        cache = {"v": USAGE._SCAN_CACHE_VERSION}
        stat_calls = []
        orig_stat = os.stat

        def counting_stat(p, *args, **kwargs):
            sp = os.fspath(p)
            if sp.endswith(".jsonl"):
                stat_calls.append(sp)
            return orig_stat(p, *args, **kwargs)

        with mock.patch("glob.glob", side_effect=AssertionError("Claude 不应重复 glob 遍历")), \
             mock.patch("os.stat", side_effect=counting_stat):
            res = USAGE.scan_claude(bounds, cache)

        self.assertEqual(res["ranges"]["all"]["in"], sum(50 + i for i in range(5)))
        # 每个 .jsonl 文件在一次未命中扫描中最多 stat 一次（由单次清单扫描复用）
        self.assertEqual(len(stat_calls), 0, f"os.stat 被额外重复调用: {stat_calls}")

    def test_symlinks_cycles_change_reprice_and_ledger_preservation(self):
        now = datetime.now().astimezone().isoformat()
        target_dir = self.root / "external_proj"
        target_dir.mkdir()
        real_file = target_dir / "real.jsonl"
        real_file.write_text(_claude_line(now, inp=100, model="claude-sonnet-4.6") + "\n", encoding="utf-8")

        link_dir = self.claude_dir / "linked_proj"
        os.symlink(target_dir, link_dir)
        # 构造目录环路软链接，不能死循环
        os.symlink(self.claude_dir, target_dir / "loop_back")

        direct_dir = self.claude_dir / "direct_proj"
        direct_dir.mkdir()
        link_file = direct_dir / "linked.jsonl"
        linked_target = self.root / "standalone.jsonl"
        linked_target.write_text(_claude_line(now, inp=40, uid="u2", rid="r2", mid="m2") + "\n", encoding="utf-8")
        os.symlink(linked_target, link_file)

        bounds = USAGE.range_bounds()
        cache = {"v": USAGE._SCAN_CACHE_VERSION}
        first = USAGE.scan_claude(bounds, cache)
        self.assertEqual(first["ranges"]["all"]["in"], 140)
        first_cost = first["ranges"]["all"]["cost"]
        self.assertGreater(first_cost, 0)

        # 同长改写 + 更新 mtime：变化检测必须生效
        old_st = linked_target.stat()
        linked_target.write_text(_claude_line(now, inp=99, uid="u2", rid="r2", mid="m2") + "\n", encoding="utf-8")
        os.utime(linked_target, ns=(old_st.st_atime_ns, old_st.st_mtime_ns + 5_000_000))
        second = USAGE.scan_claude(bounds, cache)
        self.assertEqual(second["ranges"]["all"]["in"], 199)

        # 定价变更原地重算不丢失
        cache["_pricing_changed"] = True
        cache["_pricing_changed_models"] = ["anthropic/claude-sonnet-4.6"]
        with mock.patch.dict(USAGE._OV_MODELS, {
            "anthropic/claude-sonnet-4.6": {"in": 6.0, "out": 30.0, "cache_read": 0.6, "cache_write": 7.5}
        }):
            repriced = USAGE.scan_claude(bounds, cache)
        self.assertGreater(repriced["ranges"]["all"]["cost"], first_cost)

        # 源目录整体消失后，账本历史不回退
        for p in (link_file, link_dir):
            p.unlink()
        for child in list(self.claude_dir.iterdir()):
            if child.is_dir():
                for f in child.iterdir():
                    f.unlink()
                child.rmdir()
        self.claude_dir.rmdir()
        after_delete = USAGE.scan_claude(bounds, cache)
        self.assertEqual(after_delete["ranges"]["all"]["in"], 199)

    def test_claude_symlink_dedupe_deterministic_path_cycles_and_single_traversal(self):
        now = datetime.now().astimezone().isoformat()
        real_dir = self.claude_dir / "proj-m"
        real_dir.mkdir()
        real_file = real_dir / "s1.jsonl"
        real_file.write_text(_claude_line(now, inp=100, uid="u1", rid="r1", mid="m1") + "\n", encoding="utf-8")

        # 两条软链接指向同一文件/目录，加上目录环路
        link_a_dir = self.claude_dir / "proj-a"
        link_a_dir.mkdir()
        os.symlink(real_file, link_a_dir / "link.jsonl")
        link_z_dir = self.claude_dir / "proj-z"
        os.symlink(real_dir, link_z_dir)
        os.symlink(self.claude_dir, real_dir / "loop")

        bounds = USAGE.range_bounds()
        orig_scandir = os.scandir

        def ordered_scandir(reverse):
            def wrapper(path="."):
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

        def counting_scandir(reverse):
            inner = ordered_scandir(reverse)

            def wrapper(path="."):
                scandir_paths.append(os.path.realpath(path))
                return inner(path)

            return wrapper

        cache1 = {"v": USAGE._SCAN_CACHE_VERSION}
        with mock.patch("os.scandir", side_effect=counting_scandir(False)):
            res1 = USAGE.scan_claude(bounds, cache1)
        # 同轮每个真实目录仅遍历一次
        self.assertEqual(len(scandir_paths), len(set(scandir_paths)))

        cache2 = {"v": USAGE._SCAN_CACHE_VERSION}
        with mock.patch("os.scandir", side_effect=ordered_scandir(True)):
            res2 = USAGE.scan_claude(bounds, cache2)

        self.assertEqual(res1["ranges"]["all"]["in"], 100)
        self.assertEqual(res2["ranges"]["all"]["in"], 100)
        self.assertEqual(len(res1["ranges"]["all"]["sessions"]), 1)
        self.assertEqual(len(res2["ranges"]["all"]["sessions"]), 1)
        self.assertEqual(sorted(cache1["claude"].keys()), sorted(cache2["claude"].keys()))
        # 稳定优先选取字母序靠前的路径
        self.assertEqual(list(cache1["claude"].keys()), [str(link_a_dir / "link.jsonl")])


class CodexScanEfficiencyTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.sessions = self.root / "sessions"
        self.archived = self.root / "archived_sessions"
        self.sessions.mkdir()
        self.archived.mkdir()
        self.cache_dir = self.root / "cache"
        self.cache_dir.mkdir()
        patches = [
            mock.patch.object(USAGE, "CODEX_DIR", str(self.sessions)),
            mock.patch.object(USAGE, "CODEX_ARCHIVED_DIR", str(self.archived)),
            mock.patch.object(USAGE, "_LEDGER_FILE", str(self.root / "ledger.json")),
            mock.patch.object(USAGE, "_SCAN_CACHE_FILE", str(self.cache_dir / "scan_cache.json")),
            mock.patch.object(USAGE, "fetch_codex_live_limits", return_value=None),
            mock.patch.object(USAGE, "_codex_is_custom_provider", return_value=False),
            mock.patch.dict(USAGE._LEDGER_CACHE, data={"v": 1, "tools": {}}, dirty=False, urgent=False),
            mock.patch.dict(USAGE._SCAN_MEMO, active=True, entries=None, pending={}),
            mock.patch.dict(os.environ, {"TOKEI_NO_SCAN_MEMO": "0", "TOKEI_CODEX_DIR": "",
                                         "TOKEI_CODEX_ARCHIVED_DIR": ""}),
        ]
        for patcher in patches:
            patcher.start()
            self.addCleanup(patcher.stop)

    def test_single_round_discovers_and_stats_once_across_memo_perf_and_core(self):
        now_iso = datetime.now(timezone.utc).isoformat()
        for idx in range(4):
            p = self.sessions / "2026" / "12" / f"1{idx}" / f"rollout-2026-12-1{idx}T00-00-00-s{idx}.jsonl"
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(_codex_lines(now_iso, sid=f"s{idx}", total_in=50 + idx, last_in=50 + idx), encoding="utf-8")

        cache = USAGE._load_scan_cache()
        bounds = USAGE.range_bounds()
        stat_calls = []
        orig_stat = os.stat

        def counting_stat(p, *args, **kwargs):
            sp = os.fspath(p)
            if "rollout-" in sp:
                stat_calls.append(sp)
            return orig_stat(p, *args, **kwargs)

        with mock.patch("glob.glob", side_effect=AssertionError("Codex 不应重复 glob 遍历")), \
             mock.patch.object(USAGE, "_codex_rollout_files", wraps=USAGE._codex_rollout_files) as discover, \
             mock.patch("os.stat", side_effect=counting_stat):
            res = USAGE.scan_codex(bounds, cache)

        self.assertEqual(res["ranges"]["all"]["in"], sum(50 + i for i in range(4)))
        # 一轮中目录清单只发现一次，且后续 perf backfill / 主循环不重复调用 os.stat
        self.assertEqual(discover.call_count, 1)
        self.assertEqual(stat_calls, [])

    def test_zst_archived_symlinks_change_reprice_and_ledger_preserved(self):
        now_iso = datetime.now(timezone.utc).isoformat()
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
        ext_file = ext_dir / "rollout-2026-12-13T02-00-00-ext.jsonl"
        ext_file.write_text(_codex_lines(now_iso, sid="ext", total_in=60, last_in=60), encoding="utf-8")
        os.symlink(ext_dir, self.sessions / "linked")
        os.symlink(self.sessions, ext_dir / "cycle")

        cache = USAGE._load_scan_cache()
        bounds = USAGE.range_bounds()
        first = USAGE.scan_codex(bounds, cache)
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
        second = USAGE.scan_codex(bounds, cache)
        self.assertEqual(second["ranges"]["all"]["in"], 270)

        # 定价变更重算不丢压缩/归档成本
        cache["_pricing_changed"] = True
        cache["_pricing_changed_models"] = ["openai/gpt-5.5"]
        cache["_pricing_cost_multipliers"] = {}
        with mock.patch.dict(USAGE._OV_MODELS, {
            "openai/gpt-5.5": {"in": 10.0, "out": 40.0, "cache_read": 1.0, "cache_write": 0.0}
        }):
            repriced = USAGE.scan_codex(bounds, cache)
        self.assertGreater(repriced["ranges"]["all"]["cost"], first_cost)

        # 源目录全部删除后账本保留历史
        import shutil
        shutil.rmtree(self.sessions)
        shutil.rmtree(self.archived)
        after_delete = USAGE.scan_codex(bounds, cache)
        self.assertEqual(after_delete["ranges"]["all"]["in"], 270)

    def test_codex_rollout_order_prefers_active_then_archived_sorted_and_dedupes_symlinks(self):
        now_iso = datetime.now(timezone.utc).isoformat()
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

        files = USAGE._codex_rollout_files()
        expected = [
            str(act_a.resolve()),
            str(act_b.resolve()),
            str(tie_act.resolve()),
            str(arch_a.resolve()),
            str(arch_b.resolve()),
            str(tie_arch.resolve()),
        ]
        self.assertEqual(files, expected)

        cache = USAGE._load_scan_cache()
        bounds = USAGE.range_bounds()
        res = USAGE.scan_codex(bounds, cache)
        self.assertEqual(res["ranges"]["all"]["in"], 65)
        canonical = USAGE._codex_canonical_file_cache(cache["codex"])
        self.assertIn(str(tie_act.resolve()), canonical)
        self.assertNotIn(str(tie_arch.resolve()), canonical)


class QoderCliScanEfficiencyTests(unittest.TestCase):
    def test_scan_qodercli_globs_once_per_pattern(self):
        import glob as _glob
        now_iso = datetime.now(timezone.utc).isoformat()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            qdir = root / "qodercli"
            proj = qdir / "proj1"
            sub = proj / "sub_sess" / "subagents"
            sub.mkdir(parents=True)
            line = json.dumps({"timestamp": now_iso, "type": "assistant",
                               "message": {"model": "qoder-1", "usage": {"input_tokens": 12, "output_tokens": 3}}})
            (proj / "main.jsonl").write_text(line + "\n", encoding="utf-8")
            (sub / "child.jsonl").write_text(line + "\n", encoding="utf-8")
            with mock.patch.dict(os.environ, {"TOKEI_QODERCLI_DIR": str(qdir)}), \
                 mock.patch.object(USAGE, "_LEDGER_FILE", str(root / "ledger.json")), \
                 mock.patch.dict(USAGE._LEDGER_CACHE, data={"v": 1, "tools": {}}, dirty=False, urgent=False), \
                 mock.patch("glob.glob", wraps=_glob.glob) as glob_mock:
                USAGE.scan_qodercli(USAGE.range_bounds(), {"v": USAGE._SCAN_CACHE_VERSION})
            self.assertEqual(glob_mock.call_count, 2)


class EmptyScan28EntrancesTests(unittest.TestCase):
    def test_empty_home_does_not_bloat_scan_cache_or_memo(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cache_dir = root / "cache"
            cache_dir.mkdir()
            patches = [
                mock.patch.object(USAGE, "HOME", str(root)),
                mock.patch.object(USAGE, "CLAUDE_DIR", str(root / "no-claude")),
                mock.patch.object(USAGE, "CODEX_DIR", str(root / "no-codex")),
                mock.patch.object(USAGE, "CODEX_ARCHIVED_DIR", str(root / "no-codex-arch")),
                mock.patch.object(USAGE, "GEMINI_DIR", str(root / "no-gemini")),
                mock.patch.object(USAGE, "GEMINI_DIRS", [str(root / "no-gemini")]),
                mock.patch.object(USAGE, "GROK_DIR", str(root / "no-grok")),
                mock.patch.object(USAGE, "GROK_HOME", str(root / "no-grok-home")),
                mock.patch.object(USAGE, "GROK_LOG", str(root / "no-grok.log")),
                mock.patch.object(USAGE, "WORKBUDDY_DIR", str(root / "no-wb")),
                mock.patch.object(USAGE, "WORKBUDDY_AI_DIR", str(root / "no-wb-ai")),
                mock.patch.object(USAGE, "CODEBUDDY_DIR", str(root / "no-cb")),
                mock.patch.object(USAGE, "DEEPSEEK_HARNESS_DIR", str(root / "no-dsh")),
                mock.patch.object(USAGE, "DEEPSEEK_HARNESS_RAW_DIR", str(root / "no-dsh-raw")),
                mock.patch.object(USAGE, "OPENCLAW_STATE_DB", str(root / "no-oc-state.sqlite")),
                mock.patch.object(USAGE, "OPENCLAW_DB", str(root / "no-oc.sqlite")),
                mock.patch.object(USAGE, "OPENCLAW_AGENTS", str(root / "no-oc-agents")),
                mock.patch.object(USAGE, "OPENCODE_DATA_DIR", str(root / "no-oc-data")),
                mock.patch.object(USAGE, "OPENCODE_DATA_DIRS", [str(root / "no-oc-data")]),
                mock.patch.object(USAGE, "OPENCODE_DB", str(root / "no-opencode.db")),
                mock.patch.object(USAGE, "OPENCODE_DIR", str(root / "no-opencode-msg")),
                mock.patch.object(USAGE, "ZCODE_DB", str(root / "no-zcode.db")),
                mock.patch.object(USAGE, "MIMOCODE_DB", str(root / "no-mimocode.db")),
                mock.patch.object(USAGE, "QWEN_CODE_DIR", str(root / "no-qwen")),
                mock.patch.object(USAGE, "QWEN_CODE_USAGE", str(root / "no-qwen-usage.jsonl")),
                mock.patch.object(USAGE, "KIMI_CODE_DIR", str(root / "no-kimi")),
                mock.patch.object(USAGE, "MUSE_DIR", str(root / "no-muse")),
                mock.patch.object(USAGE, "CMDCODE_DIR", str(root / "no-cmdcode")),
                mock.patch.object(USAGE, "HERMES_DB", str(root / "no-hermes.db")),
                mock.patch.object(USAGE, "PI_SESSION_DIR", str(root / "no-pi")),
                mock.patch.object(USAGE, "PI_AGENT_DIR", str(root / "no-pi-agent")),
                mock.patch.object(USAGE, "OMP_SESSION_DIR", str(root / "no-omp")),
                mock.patch.object(USAGE, "PRIME_AGENT_DIR", str(root / "no-prime")),
                mock.patch.object(USAGE, "GROK_BOT_DIRS", [str(root / "no-gb")]),
                mock.patch.object(USAGE, "DOUBAOWORK_DIRS", [str(root / "no-dw")]),
                mock.patch.object(USAGE, "MINIMAX_DB_PATHS", [str(root / "no-mm.db")]),
                mock.patch.object(USAGE, "QODER_DB_PATHS", [str(root / "no-qoder.db")]),
                mock.patch.object(USAGE, "_QODER_DB", str(root / "no-qoder.db")),
                mock.patch.object(USAGE, "_COPILOT_DEFAULT_DIR", str(root / "no-copilot")),
                mock.patch.object(USAGE, "_KIMI_CODE_DEFAULT_DIR", str(root / "no-kimi")),
                mock.patch.object(USAGE, "_KIMI_CODE_LEGACY_DIR", str(root / "no-kimi-leg")),
                mock.patch.object(USAGE, "_MUSE_DEFAULT_DIR", str(root / "no-muse")),
                mock.patch.object(USAGE, "_CMDCODE_DEFAULT_DIR", str(root / "no-cmdcode")),
                mock.patch.object(USAGE, "_ANTIGRAVITY_QUOTA_USAGE_FILE", str(root / "no-ag-quota.json")),
                mock.patch.object(USAGE, "_devin_cli_db_path", return_value=None),
                mock.patch.object(USAGE, "_qoder_ide_db_path", return_value=None),
                mock.patch.object(USAGE, "_load_tokei_config", return_value={}),
                mock.patch.object(USAGE, "_SCAN_CACHE_FILE", str(cache_dir / "scan_cache.json")),
                mock.patch.object(USAGE, "_DEFAULT_SCAN_CACHE_FILE", str(cache_dir / "scan_cache.json")),
                mock.patch.object(USAGE, "_LEGACY_SCAN_CACHE_FILE", str(root / "absent.json")),
                mock.patch.object(USAGE, "_LEDGER_FILE", str(root / "ledger.json")),
                mock.patch.dict(USAGE._LEDGER_CACHE, data={"v": 1, "tools": {}}, dirty=False, urgent=False, readonly=False),
                mock.patch.dict(os.environ, {"TOKEI_NO_SCAN_MEMO": "0", "TOKEI_QODERCLI_DIR": str(root / "no-qcli"),
                                             "TOKEI_QODERCLI_CN_DIR": str(root / "no-qcli-cn")}),
            ]
            with contextlib.ExitStack() as stack:
                for p in patches:
                    stack.enter_context(p)
                USAGE.compute(local_only=True)

            manifest_path = Path(USAGE._scan_shard_dir()) / "manifest.json"
            if manifest_path.exists():
                shards = json.loads(manifest_path.read_text(encoding="utf-8")).get("shards", {})
                # 空工具不应该产生空分片占位
                empty_tool_shards = {k for k in shards if not k.startswith("_")}
                self.assertEqual(empty_tool_shards, set(), f"空扫描写入了多余工具分片: {empty_tool_shards}")
            memo_path = Path(USAGE._scan_memo_file())
            if memo_path.exists():
                memo_tools = json.loads(memo_path.read_text(encoding="utf-8")).get("tools", {})
                self.assertEqual(memo_tools, {}, f"空扫描写入了多余 scan_memo: {list(memo_tools)}")

    def test_missing_dirs_and_dbs_never_drop_existing_ledger_across_scanners(self):
        today = datetime.now().astimezone().date().isoformat()
        sample_day = {"in": 123, "out": 45, "cr": 0, "cw": 0, "reason": 0, "cost": 0.5, "models": {}}
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ledger_tools = {
                "claude": {today: dict(sample_day)},
                "codex": {today: dict(sample_day)},
                "gemini": {today: dict(sample_day, cached=0, thoughts=0)},
                "deepseek_harness": {today: dict(sample_day)},
                "opencode": {today: dict(sample_day)},
                "zcode": {today: dict(sample_day)},
                "devin": {today: dict(sample_day)},
                "minimax": {today: dict(sample_day)},
                "mimocode": {today: dict(sample_day)},
                "qwencode": {today: dict(sample_day)},
                "workbuddy": {today: dict(sample_day)},
            }
            bounds = USAGE.range_bounds()
            patches = [
                mock.patch.dict(USAGE._LEDGER_CACHE, data={"v": 1, "tools": ledger_tools},
                                dirty=False, urgent=False, readonly=False),
                mock.patch.object(USAGE, "CLAUDE_DIR", str(root / "no-claude")),
                mock.patch.object(USAGE, "CODEX_DIR", str(root / "no-codex")),
                mock.patch.object(USAGE, "CODEX_ARCHIVED_DIR", str(root / "no-codex-arch")),
                mock.patch.object(USAGE, "GEMINI_DIR", str(root / "no-gemini")),
                mock.patch.object(USAGE, "GEMINI_DIRS", [str(root / "no-gemini")]),
                mock.patch.object(USAGE, "DEEPSEEK_HARNESS_DIR", str(root / "no-dsh")),
                mock.patch.object(USAGE, "DEEPSEEK_HARNESS_RAW_DIR", str(root / "no-dsh-raw")),
                mock.patch.object(USAGE, "OPENCODE_DATA_DIR", str(root / "no-oc-data")),
                mock.patch.object(USAGE, "OPENCODE_DATA_DIRS", [str(root / "no-oc-data")]),
                mock.patch.object(USAGE, "OPENCODE_DB", str(root / "no-opencode.db")),
                mock.patch.object(USAGE, "OPENCODE_DIR", str(root / "no-opencode-msg")),
                mock.patch.object(USAGE, "ZCODE_DB", str(root / "no-zcode.db")),
                mock.patch.object(USAGE, "_devin_cli_db_path", return_value=None),
                mock.patch.object(USAGE, "_minimax_db_path", return_value=None),
                mock.patch.object(USAGE, "_mimocode_db_paths", return_value=[]),
                mock.patch.object(USAGE, "QWEN_CODE_DIR", str(root / "no-qwen")),
                mock.patch.object(USAGE, "QWEN_CODE_USAGE", str(root / "no-qwen-usage.jsonl")),
                mock.patch.object(USAGE, "WORKBUDDY_DIR", str(root / "no-wb")),
                mock.patch.object(USAGE, "fetch_codex_live_limits", return_value=None),
                mock.patch.object(USAGE, "_codex_is_custom_provider", return_value=False),
                mock.patch.object(USAGE, "_SCAN_CACHE_FILE", str(root / "scan_cache.json")),
            ]
            with contextlib.ExitStack() as stack:
                for p in patches:
                    stack.enter_context(p)
                for name, fn in (
                    ("claude", lambda: USAGE.scan_claude(bounds, {})),
                    ("codex", lambda: USAGE.scan_codex(bounds, {}, local_only=True)),
                    ("gemini", lambda: USAGE.scan_gemini(bounds, {})),
                    ("deepseek_harness", lambda: USAGE.scan_deepseek_harness(bounds, {})),
                    ("opencode", lambda: USAGE.scan_opencode(bounds, {})),
                    ("zcode", lambda: USAGE.scan_zcode(bounds, {})),
                    ("devin", lambda: USAGE.scan_devin(bounds, {})),
                    ("minimax", lambda: USAGE.scan_minimax(bounds, {})),
                    ("mimocode", lambda: USAGE.scan_mimocode(bounds, {})),
                    ("qwencode", lambda: USAGE.scan_qwencode(bounds, {})),
                    ("workbuddy", lambda: USAGE.scan_workbuddy(bounds, {})),
                ):
                    with self.subTest(tool=name):
                        out = fn()
                        self.assertEqual(out["ranges"]["today"]["in"], 123, f"{name} 没目录时丢了账本")


if __name__ == "__main__":
    unittest.main()
