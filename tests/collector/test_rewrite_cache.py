"""增量缓存文件本身：损坏、版本变化、残留临时文件。"""

import json
import os
import shutil
import tempfile
import time
import unittest

from collector.core.cache import ToolCache


class ToolCacheTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.mkdtemp(prefix="tokei-cache-test-")
        self.addCleanup(shutil.rmtree, self.directory, True)

    def cache(self, rules=1, valid_entry=None):
        return ToolCache("demo", rules, self.directory, valid_entry=valid_entry).load()

    def test_round_trip_and_rules_version(self):
        first = self.cache()
        first.put("/a", {"n": 1})
        first.save()
        self.assertEqual(self.cache().files, {"/a": {"n": 1}})
        self.assertEqual(self.cache(rules=2).files, {})

    def test_unreadable_file_starts_empty(self):
        with open(os.path.join(self.directory, "demo.json"), "w") as handle:
            handle.write('{"format": 1, "rules": 1, "files": {')
        self.assertEqual(self.cache().files, {})

    def test_bad_entries_are_dropped_and_rewritten(self):
        with open(os.path.join(self.directory, "demo.json"), "w") as handle:
            json.dump({"format": 1, "rules": 1, "files": {"/a": {"n": 1}, "/b": [], "/c": {"n": "x"}}}, handle)
        loaded = self.cache(valid_entry=lambda e: isinstance(e.get("n"), int))
        self.assertEqual(loaded.files, {"/a": {"n": 1}})
        loaded.save()
        with open(os.path.join(self.directory, "demo.json")) as handle:
            self.assertEqual(json.load(handle)["files"], {"/a": {"n": 1}})

    def test_stale_temp_files_are_cleaned_on_save(self):
        stale = os.path.join(self.directory, ".demo.old.tmp")
        fresh = os.path.join(self.directory, ".demo.new.tmp")
        other = os.path.join(self.directory, ".other.old.tmp")
        for path in (stale, fresh, other):
            open(path, "w").close()
        old = time.time() - 7200
        os.utime(stale, (old, old))
        os.utime(other, (old, old))
        cache = self.cache()
        cache.put("/a", {"n": 1})
        cache.save()
        self.assertFalse(os.path.exists(stale))
        self.assertTrue(os.path.exists(fresh))   # 可能是另一个进程正在写
        self.assertTrue(os.path.exists(other))   # 别的工具的


if __name__ == "__main__":
    unittest.main()
