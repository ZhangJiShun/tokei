"""扫描缓存的更新：没变不重复写、写失败可重试，同样长度的文件头被改写也要重新解析。"""
import json
import os
import unittest
from datetime import datetime
from unittest import mock

from codex_support import CodexTestCase, line
from collector.core import cache as cache_module
from collector.core.cache import ToolCache
from collector.tools import codex, grok


class ReviewScanUpdateTests(CodexTestCase):
    def test_two_unchanged_cache_saves_do_not_serialize_again(self):
        cache = ToolCache("claude", 1, self.cache)
        cache.put("fixture", {"x": "x" * 1000})
        cache.save()
        again = ToolCache("claude", 1, self.cache).load()
        with mock.patch.object(cache_module.json, "dump") as dump:
            again.save()
            again.save()
            dump.assert_not_called()

    def test_changed_cache_is_written_once_and_failure_remains_retryable(self):
        cache = ToolCache("claude", 1, self.cache)
        cache.put("fixture", {})
        with mock.patch.object(cache_module.json, "dump", side_effect=OSError("disk full")):
            with self.assertRaises(OSError):
                cache.save()
        self.assertTrue(cache.dirty)
        with mock.patch.object(cache_module.json, "dump", wraps=json.dump) as dump:
            cache.save()
            cache.save()
            dump.assert_called_once()

    def test_grok_same_length_head_rewrite_is_reparsed(self):
        logs = os.path.join(self.home, ".grok", "logs")
        os.makedirs(logs)
        path = os.path.join(logs, "unified.jsonl")
        now = datetime.now().astimezone().isoformat()
        first = json.dumps({"ts": now, "sid": "fixture", "msg": "shell.turn.inference_done",
                            "ctx": {"prompt_tokens": 100, "completion_tokens": 20}})
        content = first + "\n" + json.dumps({"padding": "x" * 6000}) + "\n"
        self.write(path, content)
        self.assertEqual(self.grok_input(), 100)
        before = os.stat(path)
        self.write(path, content.replace('"prompt_tokens": 100', '"prompt_tokens": 900'))
        os.utime(path, ns=(before.st_atime_ns, before.st_mtime_ns + 1_000_000))
        self.assertEqual(os.stat(path).st_size, before.st_size)
        self.assertEqual(self.grok_input(), 900)

    @staticmethod
    def write(path, content):
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(content)

    def grok_input(self):
        return grok.scan(self.book, self.ranges, cache_dir=self.cache,
                         home=os.path.join(self.home, ".grok"))["ranges"]["all"]["in"]

    def test_codex_same_length_head_rewrite_matches_cold_scan(self):
        now = datetime.now().astimezone().isoformat()
        usage = {"input_tokens": 100, "output_tokens": 20, "cached_input_tokens": 0,
                 "reasoning_output_tokens": 0, "total_tokens": 120}
        rows = [
            {"timestamp": now, "type": "session_meta", "payload": {"id": "fixture"}},
            {"timestamp": now, "type": "token_usage_record", "payload": {
                "thread_id": "fixture", "response_id": "r1", "usage": usage, "thread_token_usage": usage}},
            {"type": "irrelevant", "padding": "x" * 6000},
        ]
        content = "\n".join(map(json.dumps, rows)) + "\n"
        path = self.put("rollout-fixture.jsonl", *[content.encode()])
        self.assertEqual(self.total()["in"], 100)
        before = os.stat(path)
        changed = content.replace('"input_tokens": 100', '"input_tokens": 900').replace('"total_tokens": 120', '"total_tokens": 920')
        self.write(path, changed)
        os.utime(path, ns=(before.st_atime_ns, before.st_mtime_ns + 1_000_000))
        hot = self.total()["in"]
        cold = codex.scan(self.book, self.ranges, cache_dir=os.path.join(self.work, "cold-cache"))["ranges"]["all"]["in"]
        self.assertEqual(hot, cold)
        self.assertEqual(hot, 900)


if __name__ == "__main__":
    unittest.main()
