"""扫描缓存的读写：新采集器每个工具一份 JSON，保存就是整份原子重写；
结果必须与内存里一致（含顺序），读某个工具不碰别的工具，坏文件下次保存自愈。
（旧脚本的懒加载分桶、按桶增量写盘、“漏报改动到上限强制整写”在新采集器里没有，见提交说明。）"""
import builtins
import json
import os
import unittest
from unittest import mock

import codex_support  # noqa: F401  先把 tests/collector 放进导入路径
from collector.core.cache import ToolCache
from rewrite_support import CollectorTestCase

RULES = 3


def tool(count=120):
    return {f"/s/{(i * 37) % count:04d}.jsonl": {"sig": i, "events": ["x" * 40], "days": {"d": i}}
            for i in range(count)}


class WholeFileCacheTests(CollectorTestCase):
    def open(self, name="claude"):
        return ToolCache(name, RULES, self.cache).load()

    def seed(self):
        for name, files in (("claude", tool()), ("codex", tool(150)), ("grok", {"a": {"sig": 1}})):
            cache = ToolCache(name, RULES, self.cache)
            for path, entry in files.items():
                cache.put(path, entry)
            cache.save()

    def read_raw(self, name="claude"):
        with open(os.path.join(self.cache, f"{name}.json"), "rb") as handle:
            return handle.read()

    def test_loading_one_tool_never_reads_the_others_and_saving_leaves_them_untouched(self):
        self.seed()
        before = {name: self.read_raw(name) for name in ("codex", "grok")}
        opened = []
        real_open = builtins.open

        def spy(path, *args, **kwargs):
            opened.append(os.path.basename(str(path)))
            return real_open(path, *args, **kwargs)

        with mock.patch.object(builtins, "open", spy):
            cache = self.open("grok")
            cache.put("a", {"sig": 2})
            cache.save()
        self.assertNotIn("codex.json", opened)
        self.assertNotIn("claude.json", opened)
        self.assertEqual(self.read_raw("codex"), before["codex"])
        self.assertEqual(self.open("grok").files, {"a": {"sig": 2}})
        self.assertEqual(len(self.open("codex").files), 150)

    def test_saved_file_reads_back_identical_and_in_the_same_order_in_many_scenarios(self):
        self.seed()
        scenarios = [
            ("改一个条目", lambda c: c.put("/s/0003.jsonl", {"sig": "n", "events": [], "days": {}})),
            ("原地改字段", lambda c: (c.files["/s/0010.jsonl"].__setitem__("days", {"z": 9}),
                                    c.put("/s/0010.jsonl", c.files["/s/0010.jsonl"]))),
            ("新增条目", lambda c: c.put("/s/new1.jsonl", {"sig": 1})),
            ("同时新增和改", lambda c: (c.put("/s/new2.jsonl", {"sig": 2}),
                                      c.put("/s/0001.jsonl", dict(c.files["/s/0001.jsonl"], sig="q")))),
            ("删条目", lambda c: c.keep_only(set(c.files) - {"/s/0005.jsonl"})),
            ("什么也没变", lambda c: None),
        ]
        for label, mutate in scenarios:
            with self.subTest(label):
                cache = self.open()
                mutate(cache)
                cache.save()
                loaded = self.open()
                self.assertEqual(loaded.files, cache.files)
                self.assertEqual(list(loaded.files), list(cache.files))

    def test_unchanged_cache_is_not_rewritten_but_any_change_rewrites_the_whole_file(self):
        self.seed()
        path = os.path.join(self.cache, "claude.json")
        before_inode = os.stat(path).st_ino
        cache = self.open()
        cache.save()
        self.assertEqual(os.stat(path).st_ino, before_inode, "没有改动不重写")
        # 改了一个条目没有登记、又登记了另一个：整份重写，所以没登记的改动也一并落盘
        cache.files["/s/0002.jsonl"]["sig"] = "silent"
        cache.put("/s/0001.jsonl", dict(cache.files["/s/0001.jsonl"], sig="reported"))
        cache.save()
        loaded = self.open().files
        self.assertEqual((loaded["/s/0002.jsonl"]["sig"], loaded["/s/0001.jsonl"]["sig"]), ("silent", "reported"))

    def test_every_save_is_atomic_so_a_failed_write_keeps_the_old_file(self):
        self.seed()
        before = self.read_raw()
        cache = self.open()
        cache.put("/s/new.jsonl", {"sig": 1})
        with mock.patch("collector.core.cache.json.dump", side_effect=OSError("磁盘满")):
            with self.assertRaises(OSError):
                cache.save()
        self.assertEqual(self.read_raw(), before)
        self.assertEqual([n for n in os.listdir(self.cache) if n.endswith(".tmp")], [])

    def test_corrupt_cache_file_is_ignored_and_healed_on_the_next_save(self):
        self.seed()
        with open(os.path.join(self.cache, "codex.json"), "w", encoding="utf-8") as handle:
            handle.write("{not json")
        cache = self.open("codex")
        self.assertEqual(cache.files, {})
        cache.put("/s/a.jsonl", {"sig": 1})
        cache.save()
        self.assertEqual(json.loads(self.read_raw("codex"))["files"], {"/s/a.jsonl": {"sig": 1}})
        self.assertEqual(len(self.open("claude").files), 120)


if __name__ == "__main__":
    unittest.main()
