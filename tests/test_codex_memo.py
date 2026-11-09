"""Codex 文件派生部分的整工具结果复用：命中时不重扫、不读扫描缓存分片；输入变了必须重算；
联网读额度、读 config.toml 的尾部每轮照做，不受复用影响。"""
import json
import os
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path
from unittest import mock

from test_codex_limits import USAGE


def rollout(path, totals):
    stamp = datetime.now(timezone.utc).isoformat()
    lines = [json.dumps({"timestamp": stamp, "type": "session_meta",
                         "payload": {"id": path.stem, "cwd": "/tmp/p", "model_provider": "openai"}}),
             json.dumps({"timestamp": stamp, "type": "turn_context", "payload": {"model": "gpt-5.4"}})]
    running = 0
    for count in totals:
        running += count
        lines.append(json.dumps({"timestamp": stamp, "type": "event_msg", "payload": {
            "type": "token_count",
            "info": {"total_token_usage": {"input_tokens": running, "cached_input_tokens": 0,
                                           "output_tokens": 1, "reasoning_output_tokens": 0},
                     "last_token_usage": {"input_tokens": count, "cached_input_tokens": 0,
                                          "output_tokens": 1, "reasoning_output_tokens": 0}},
            "rate_limits": {"limit_id": "codex", "plan_type": "plus",
                            "primary": {"used_percent": 12.0, "window_minutes": 300,
                                        "resets_at": 4102444800}}}}))
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


class CodexMemoTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.sessions = root / "sessions" / "2026" / "11" / "09"
        self.sessions.mkdir(parents=True)
        self.rollout = self.sessions / "rollout-2026-11-09T10-00-00-aaaa.jsonl"
        rollout(self.rollout, [100, 50])
        (root / "cache").mkdir()
        self.live = mock.Mock(return_value=None)
        self.patches = [
            mock.patch.object(USAGE, "CODEX_DIR", str(root / "sessions")),
            mock.patch.object(USAGE, "CODEX_ARCHIVED_DIR", str(root / "archived")),
            mock.patch.object(USAGE, "_LEDGER_FILE", str(root / "ledger.json")),
            mock.patch.object(USAGE, "_SCAN_CACHE_FILE", str(root / "cache" / "scan_cache.json")),
            mock.patch.object(USAGE, "fetch_codex_live_limits", self.live),
            mock.patch.dict(USAGE._LEDGER_CACHE, data={"v": 1, "tools": {}}, dirty=False, urgent=False),
            mock.patch.dict(USAGE._SCAN_MEMO, active=True, entries=None, pending={}),
            mock.patch.dict(os.environ, {"TOKEI_NO_SCAN_MEMO": "0", "TOKEI_CODEX_DIR": "",
                                         "TOKEI_CODEX_ARCHIVED_DIR": ""}),
        ]
        for patch in self.patches:
            patch.start()
        self.bounds = USAGE.range_bounds()

    def tearDown(self):
        for patch in reversed(self.patches):
            patch.stop()
        self.tmp.cleanup()

    def run_once(self):
        """和 compute 一样：读缓存 → 扫描 → 保存 → 落 memo。"""
        USAGE._SCAN_MEMO["entries"] = None
        cache = USAGE._load_scan_cache()
        result = USAGE.scan_codex(self.bounds, cache)
        USAGE._save_scan_cache(cache)
        USAGE.ledger_flush()
        USAGE._scan_memo_flush()
        return result, cache

    def settle(self):
        for _ in range(5):
            result, cache = self.run_once()
        return result

    def forbid_core(self):
        return mock.patch.object(USAGE, "_scan_codex_core",
                                 side_effect=AssertionError("命中复用时不该重新扫描"))

    def test_settled_run_is_served_from_memo_without_reading_the_cache(self):
        first = self.settle()
        self.assertEqual(first["ranges"]["all"]["in"], 150)
        with self.forbid_core():
            again, cache = self.run_once()
        self.assertEqual(again, first)
        self.assertIs(dict.get(cache, "codex"), USAGE._LAZY_SHARD, "命中时不该把 Codex 缓存读进来")

    def test_hit_equals_a_fresh_uncached_scan(self):
        self.settle()
        with self.forbid_core():
            hit, _ = self.run_once()
        with mock.patch.dict(os.environ, {"TOKEI_NO_SCAN_MEMO": "1"}):
            fresh, _ = self.run_once()
        self.assertEqual(hit, fresh)

    def test_new_rollout_content_invalidates(self):
        self.settle()
        rollout(self.rollout, [100, 50, 25])
        result, _ = self.run_once()
        self.assertEqual(result["ranges"]["all"]["in"], 175)

    def test_new_and_deleted_rollouts_invalidate(self):
        self.settle()
        other = self.sessions / "rollout-2026-11-09T11-00-00-bbbb.jsonl"
        rollout(other, [10])
        self.assertEqual(self.settle()["ranges"]["all"]["in"], 160)
        other.unlink()
        # 账本保留已消失文件的历史，但会话数应只剩一个
        self.assertEqual(len(self.run_once()[0]["ranges"]["all"]["sessions"]), 1)

    def test_changed_scan_cache_on_disk_invalidates(self):
        self.settle()
        for shard in Path(USAGE._scan_shard_dir()).glob("codex*.json"):
            shard.unlink()
        cache = USAGE._load_scan_cache()
        self.assertIsNone(USAGE._codex_memo_parts(self.bounds, cache),
                          "缓存里没有 Codex 这一片：不能凭旧结果复用")

    def test_tail_runs_every_round_even_on_a_hit(self):
        self.settle()
        calls = self.live.call_count
        with self.forbid_core():
            self.run_once()
            self.assertEqual(self.live.call_count, calls + 1, "联网读额度每轮照做")
            with mock.patch.object(USAGE, "_codex_is_custom_provider", return_value=True):
                result, _ = self.run_once()
        self.assertIsNone(result["limits"], "config.toml 改成第三方 provider 后额度要立刻藏起来")

    def test_pending_price_change_bypasses_the_memo(self):
        self.settle()
        USAGE._SCAN_MEMO["entries"] = None
        cache = USAGE._load_scan_cache()
        cache["_pricing_changed"] = True
        self.assertIsNone(USAGE._codex_memo_parts(self.bounds, cache))


if __name__ == "__main__":
    unittest.main()
