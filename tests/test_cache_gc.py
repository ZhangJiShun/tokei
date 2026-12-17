"""派生缓存的清理：新采集器每个工具只有一份缓存文件，清理就是三件事——
日志没了的条目随下次保存删掉，写到一半被杀留下的陈旧临时文件删掉，除此之外绝不碰别的文件。
（旧脚本按天清理“无人引用的事件缓存孤儿”和 DeepSeek 解压目录里的游离文件，新采集器没有这两类文件，见提交说明。）"""
import os
import unittest

import codex_support  # noqa: F401  先把 tests/collector 放进导入路径
from collector.core.cache import ToolCache
from collector.tools import codex, deepseek_harness
from rewrite_support import CollectorTestCase

HOUR = 3600
RULES = 1


def touch(path, text="x", age_hours=0):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(text)
    stamp = os.stat(path).st_mtime - age_hours * HOUR
    os.utime(path, (stamp, stamp))
    return path


class CacheCleanupTests(CollectorTestCase):
    def saved(self, tool="codex", **files):
        cache = ToolCache(tool, RULES, self.cache)
        for path, entry in files.items():
            cache.put(path, entry)
        cache.save()
        return cache

    def test_stale_temp_files_removed_recent_and_live_ones_kept(self):
        live = self.saved(a={"n": 1}).path
        old_temp = touch(os.path.join(self.cache, ".codex.dead.tmp"), age_hours=3)
        young_temp = touch(os.path.join(self.cache, ".codex.busy.tmp"), age_hours=0)
        self.saved(b={"n": 2})
        self.assertTrue(os.path.exists(live))
        self.assertTrue(os.path.exists(young_temp))
        self.assertFalse(os.path.exists(old_temp))

    def test_cleanup_only_touches_this_tools_temp_files_and_leaves_other_files(self):
        others = [touch(os.path.join(self.cache, name), age_hours=99)
                  for name in (".claude.dead.tmp", "notes.txt", "claude.json", "codex.json.bak")]
        self.saved(a={"n": 1})
        self.saved(b={"n": 2})
        self.assertTrue(all(os.path.exists(path) for path in others))

    def test_entries_for_vanished_logs_are_dropped_on_the_next_save(self):
        keep = self.put_rollout("rollout-keep.jsonl", "keep")
        gone = self.put_rollout("rollout-gone.jsonl", "gone")
        self.assertEqual(len(self.cached()), 2)
        os.unlink(gone)
        codex.scan(self.book, self.ranges, cache_dir=self.cache)
        self.assertEqual([os.path.realpath(p) for p in self.cached()], [os.path.realpath(keep)])

    def test_missing_cache_directory_is_harmless_and_is_created_on_save(self):
        missing = os.path.join(self.cache, "not", "yet")
        cache = ToolCache("codex", RULES, missing)
        cache.keep_only(set())   # 没有任何改动：不建目录
        cache.save()
        self.assertFalse(os.path.exists(missing))
        cache.put("a", {"n": 1})
        cache.save()
        self.assertEqual(ToolCache("codex", RULES, missing).load().files, {"a": {"n": 1}})

    def test_nothing_is_cleaned_while_nothing_is_saved(self):
        self.saved(a={"n": 1})
        old_temp = touch(os.path.join(self.cache, ".codex.dead.tmp"), age_hours=9)
        unchanged = ToolCache("codex", RULES, self.cache).load()
        unchanged.save()   # 没有改动就不写盘，也就不顺手清理
        self.assertTrue(os.path.exists(old_temp))

    def test_deepseek_decompressed_directory_is_only_read_never_swept(self):
        # 旧脚本会清掉解压目录里清单之外的陈旧游离文件；新采集器只读 *.jsonl，不删任何东西
        root = os.path.join(self.home, ".tokei", "cache", "dsh-sessions")
        listed = touch(os.path.join(root, "p1", "s1", "session.jsonl"), "{}\n", age_hours=2400)
        stray = touch(os.path.join(root, "p2", "s2", "notes.txt"), "x", age_hours=2400)
        empty = os.path.join(root, "p4", "s4")
        os.makedirs(empty)
        deepseek_harness.scan(self.book, self.ranges, cache_dir=self.cache)
        self.assertTrue(os.path.exists(listed) and os.path.exists(stray) and os.path.isdir(empty))

    # ---- 辅助
    def put_rollout(self, name, sid):
        path = os.path.join(self.home, ".codex", "sessions", "2026", "12", "15", name)
        meta = '{"timestamp":"2026-12-15T02:00:00Z","type":"session_meta","payload":{"id":"%s","cwd":"/tmp/p"}}\n' % sid
        touch(path, meta)
        codex.scan(self.book, self.ranges, cache_dir=self.cache)
        return path

    def cached(self):
        return ToolCache("codex", codex.RULES_VERSION, self.cache).load().files


if __name__ == "__main__":
    unittest.main()
