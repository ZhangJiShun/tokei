import json
import os
import tempfile
import unittest
from datetime import datetime
from pathlib import Path
from unittest import mock

from test_codex_limits import USAGE as U


class ReviewScanUpdateTests(unittest.TestCase):
    def test_two_unchanged_cache_saves_do_not_serialize_again(self):
        cache = {"v": U._SCAN_CACHE_VERSION, "claude": {"fixture": "x" * 1000},
                 "_keys": {"v", "claude"}}
        with mock.patch.object(U, "_write_sharded_scan_cache") as write:
            U._save_scan_cache(cache)
            U._save_scan_cache(cache)
            write.assert_not_called()

    def test_changed_cache_is_written_once_and_failure_remains_retryable(self):
        cache = {"v": U._SCAN_CACHE_VERSION, "claude": {}, "_dirty": True}
        with mock.patch.object(U, "_write_sharded_scan_cache", side_effect=OSError("disk full")):
            U._save_scan_cache(cache)
        self.assertTrue(cache["_dirty"])
        with mock.patch.object(U, "_write_sharded_scan_cache") as write:
            U._save_scan_cache(cache)
            U._save_scan_cache(cache)
            write.assert_called_once()

    def test_grok_same_length_head_rewrite_is_reparsed(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "unified.jsonl"
            now = datetime.now().astimezone().isoformat()
            first = json.dumps({"ts": now, "sid": "fixture", "msg": "shell.turn.inference_done",
                                "ctx": {"prompt_tokens": 100, "completion_tokens": 20}})
            content = first + "\n" + json.dumps({"padding": "x" * 6000}) + "\n"
            path.write_text(content)
            with mock.patch.object(U, "GROK_LOG", str(path)):
                cache = {}
                self.assertEqual(U._load_grok_usage_records(cache)[0]["in"], 100)
                before = path.stat()
                path.write_text(content.replace('"prompt_tokens": 100', '"prompt_tokens": 900'))
                os.utime(path, ns=(before.st_atime_ns, before.st_mtime_ns + 1_000_000))
                self.assertEqual(path.stat().st_size, before.st_size)
                self.assertEqual(U._load_grok_usage_records(cache)[0]["in"], 900)

    def test_codex_same_length_head_rewrite_matches_cold_scan(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            path = root / "rollout-fixture.jsonl"
            now = datetime.now().astimezone().isoformat()
            usage = {"input_tokens": 100, "output_tokens": 20, "cached_input_tokens": 0,
                     "reasoning_output_tokens": 0, "total_tokens": 120}
            rows = [
                {"timestamp": now, "type": "session_meta", "payload": {"id": "fixture"}},
                {"timestamp": now, "type": "token_usage_record", "payload": {
                    "thread_id": "fixture", "response_id": "r1", "usage": usage,
                    "thread_token_usage": usage}},
                {"type": "irrelevant", "padding": "x" * 6000},
            ]
            content = "\n".join(map(json.dumps, rows)) + "\n"
            path.write_text(content)
            with mock.patch.object(U, "CODEX_DIR", directory), \
                 mock.patch.object(U, "_codex_rollout_files", return_value=[str(path)]), \
                 mock.patch.object(U, "_SCAN_CACHE_FILE", str(root / "cache.json")), \
                 mock.patch.object(U, "ledger_reconcile", side_effect=lambda _, days, *s: days), \
                 mock.patch.object(U, "ledger_touch"), \
                 mock.patch.object(U, "fetch_codex_live_limits", return_value=None):
                cache = {}
                self.assertEqual(U.scan_codex(U.range_bounds(), cache)["ranges"]["all"]["in"], 100)
                before = path.stat()
                changed = content.replace('"input_tokens": 100', '"input_tokens": 900')
                changed = changed.replace('"total_tokens": 120', '"total_tokens": 920')
                path.write_text(changed)
                os.utime(path, ns=(before.st_atime_ns, before.st_mtime_ns + 1_000_000))
                hot = U.scan_codex(U.range_bounds(), cache)["ranges"]["all"]["in"]
                cold = U.scan_codex(U.range_bounds(), {})["ranges"]["all"]["in"]
                self.assertEqual(hot, cold)
                self.assertEqual(hot, 900)
