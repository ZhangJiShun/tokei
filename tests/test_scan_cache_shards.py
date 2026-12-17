"""扫描缓存按工具分开存。

以前整份 16 MB 的缓存在活跃使用时每 30 秒重写一次，哪怕只有 Claude 那一小块变了。
新采集器每个工具一份 `<工具>.json`：没变的不重写，改名写入（进程被杀也不留半份），一个坏了只影响那个工具。
旧版“分片清单、按会话分桶、读回旧单文件”这套机制随旧脚本一起没有了，对应的用例改成新缓存的同类保证。"""

import json
import os
import shutil
import time
import unittest
from unittest import mock

from codex_support import ClaudeTestCase, claude_assistant, read_json
from collector.core import cache as cache_module
from collector.core.cache import FORMAT_VERSION, ToolCache

RULES = 7


def filled(tool, directory, files):
    saved = ToolCache(tool, RULES, directory)
    for path, entry in files.items():
        saved.put(path, entry)
    saved.save()
    return saved


class ScanCacheFileTests(unittest.TestCase):
    def setUp(self):
        import tempfile
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dir = os.path.join(self.tmp.name, "cache")

    def file(self, tool):
        return os.path.join(self.dir, f"{tool}.json")

    def test_untouched_tool_file_keeps_its_mtime(self):
        filled("claude", self.dir, {"a": {"n": 1}})
        filled("codex", self.dir, {"big": {"x": "x" * 1000}})
        before = os.stat(self.file("codex")).st_mtime_ns
        time.sleep(0.05)

        filled("claude", self.dir, {"a": {"n": 2}})
        reloaded = ToolCache("codex", RULES, self.dir).load()
        reloaded.save()      # 什么都没改：不写

        self.assertEqual(os.stat(self.file("codex")).st_mtime_ns, before, "没变的缓存不能重写")
        self.assertEqual(ToolCache("claude", RULES, self.dir).load().files, {"a": {"n": 2}})
        self.assertFalse(reloaded.dirty)

    def test_a_killed_write_leaves_the_previous_complete_cache(self):
        """写到一半被杀：读到的仍是上一份完整的缓存，临时文件不留下。"""
        filled("codex", self.dir, {"s": {"cost": 1}})
        newer = ToolCache("codex", RULES, self.dir).load()
        newer.put("s", {"cost": 2})
        with mock.patch.object(cache_module.os, "replace", side_effect=OSError("killed")):
            with self.assertRaises(OSError):
                newer.save()
        self.assertEqual(ToolCache("codex", RULES, self.dir).load().files, {"s": {"cost": 1}})
        self.assertEqual([n for n in os.listdir(self.dir) if n.endswith(".tmp")], [])

    def test_leftover_temp_files_are_removed_only_after_the_grace_period(self):
        filled("claude", self.dir, {"a": {"n": 1}})
        recent = os.path.join(self.dir, ".claude.recent.tmp")
        stale = os.path.join(self.dir, ".claude.stale.tmp")
        for path in (recent, stale):
            with open(path, "w") as handle:
                handle.write("{")
        old = time.time() - cache_module._STALE_TEMP_SECONDS - 10
        os.utime(stale, (old, old))
        again = ToolCache("claude", RULES, self.dir).load()
        again.put("a", {"n": 2})
        again.save()
        self.assertTrue(os.path.exists(recent), "别的进程可能正在写")
        self.assertFalse(os.path.exists(stale))

    def test_an_old_format_file_is_ignored_and_rebuilt(self):
        os.makedirs(self.dir)
        with open(self.file("claude"), "w") as handle:
            json.dump({"format": FORMAT_VERSION - 1, "rules": RULES, "files": {"legacy": {"n": 1}}}, handle)
        loaded = ToolCache("claude", RULES, self.dir).load()
        self.assertEqual(loaded.files, {})
        loaded.put("fresh", {"n": 2})
        loaded.save()
        self.assertEqual(read_json(self.file("claude"))["format"], FORMAT_VERSION)

    def test_a_cache_from_another_rules_version_is_dropped_either_way(self):
        """新版和旧版的解析规则不同：不管对方比自己新还是旧，都不能拿来用。"""
        for other in (RULES - 1, RULES + 1):
            with self.subTest(other=other):
                filled("claude", self.dir, {"a": {"n": 1}})
                self.assertEqual(ToolCache("claude", other, self.dir).load().files, {})
                self.assertEqual(ToolCache("claude", RULES, self.dir).load().files, {"a": {"n": 1}})

    def test_a_missing_cache_file_costs_only_that_tool(self):
        filled("claude", self.dir, {"a": {"n": 1}})
        filled("codex", self.dir, {"b": {"n": 2}})
        os.unlink(self.file("codex"))
        self.assertEqual(ToolCache("claude", RULES, self.dir).load().files, {"a": {"n": 1}})
        self.assertEqual(ToolCache("codex", RULES, self.dir).load().files, {})

    def test_a_big_tool_keeps_entry_order_and_changes_survive_a_reload(self):
        # 故意打乱插入顺序：读回来要和写进去一样
        big = {f"/sessions/{(i * 37) % 200:04d}.jsonl": {"sig": i, "events": ["x" * 50]} for i in range(200)}
        filled("codex", self.dir, big)
        loaded = ToolCache("codex", RULES, self.dir).load()
        self.assertEqual(list(loaded.files), list(big))
        loaded.put("/sessions/0005.jsonl", {"sig": "new", "events": ["y" * 50]})
        loaded.save()
        again = ToolCache("codex", RULES, self.dir).load()
        self.assertEqual(again.files["/sessions/0005.jsonl"]["sig"], "new")
        self.assertEqual(list(again.files), list(big), "改一个条目不打乱其他条目的顺序")
        self.assertEqual(len(again.files), 200)

    def test_a_truncated_cache_file_costs_only_that_tool(self):
        filled("claude", self.dir, {"a": {"n": 1}})
        filled("codex", self.dir, {"b": {"n": 2}})
        with open(self.file("codex"), "r+") as handle:
            handle.truncate(10)
        self.assertEqual(ToolCache("claude", RULES, self.dir).load().files, {"a": {"n": 1}})
        self.assertEqual(ToolCache("codex", RULES, self.dir).load().files, {})


class ResetTests(ClaudeTestCase):
    def test_resetting_the_cache_directory_rebuilds_identical_results(self):
        self.write("p/s.jsonl", [claude_assistant("m1", self.now, "claude-opus-5-5", inp=1000, out=500)])
        first = self.scan_all()
        self.assertTrue(os.path.exists(os.path.join(self.cache, "claude.json")))
        shutil.rmtree(self.cache)
        again = self.scan_all()
        self.assertTrue(os.path.exists(os.path.join(self.cache, "claude.json")))
        self.assertEqual(first["ranges"], again["ranges"])


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
