"""扫描缓存的懒加载与按桶增量写盘：结果必须与整份重写逐字节一致。"""
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from test_codex_limits import USAGE


class PartialWriteTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        patch = mock.patch.object(USAGE, "_SCAN_CACHE_FILE", str(self.root / "a" / "scan_cache.json"))
        patch.start()
        self.addCleanup(patch.stop)
        patch = mock.patch.object(USAGE, "_SCAN_SHARD_BUCKET_BYTES", 1024)
        patch.start()
        self.addCleanup(patch.stop)

    def tool(self, count=120):
        return {f"/s/{(i * 37) % count:04d}.jsonl": {"sig": i, "events": ["x" * 40], "days": {"d": i}}
                for i in range(count)}

    def seed(self):
        cache = {"v": USAGE._SCAN_CACHE_VERSION, "_dirty": True, "claude": self.tool(),
                 "_pricing_fingerprint": USAGE._PRICING_FINGERPRINT,
                 "_pricing_effective": USAGE._PRICING_EFFECTIVE, "_pricing_aliases": USAGE._OV_ALIASES,
                 "_restore_generation": USAGE._load_ledger().get("_restore_generation"),
                 "codex": self.tool(150), "grok": {"a": 1}}
        USAGE._save_scan_cache(cache)

    def snapshot(self, directory):
        manifest = json.loads((Path(directory) / "manifest.json").read_text())
        manifest["meta"].pop("_partial_saves", None)
        used = set()
        for names in manifest["shards"].values():
            used.update(names if isinstance(names, list) else [names])
        files = {name: (Path(directory) / name).read_bytes() for name in used}
        return manifest, files

    def full_reference(self, cache):
        """同样的内存内容，用一份全新的普通字典整份写到另一个目录。"""
        other = self.root / "ref" / "scan_cache.json"
        with mock.patch.object(USAGE, "_SCAN_CACHE_FILE", str(other)):
            plain = {k: v for k, v in cache.items() if k not in ("_keys",)}
            plain["_dirty"] = True
            USAGE._save_scan_cache(plain)
            return self.snapshot(USAGE._scan_shard_dir())

    def mutate_and_save(self, mutate, paths):
        cache = USAGE._load_scan_cache()
        mutate(cache["claude"])
        USAGE._scan_cache_note(cache, "claude", paths)
        USAGE._save_scan_cache(cache)
        return cache

    def current(self):
        return self.snapshot(USAGE._scan_shard_dir())

    def test_lazy_keys_are_not_read_until_used_and_keep_their_files(self):
        self.seed()
        cache = USAGE._load_scan_cache()
        self.assertIs(dict.get(cache, "codex"), USAGE._LAZY_SHARD)
        self.assertIsNotNone(USAGE._scan_cache_fingerprint(cache, "codex"))
        before = self.current()
        cache["grok"]["a"] = 2
        USAGE._scan_cache_note(cache, "grok")
        USAGE._save_scan_cache(cache)
        self.assertIs(dict.get(cache, "codex"), USAGE._LAZY_SHARD, "保存不应把没用过的键读进来")
        after = self.current()
        self.assertEqual(before[0]["shards"]["codex"], after[0]["shards"]["codex"])
        self.assertEqual(USAGE._load_scan_cache()["grok"], {"a": 2})
        self.assertEqual(len(USAGE._load_scan_cache()["codex"]), 150)
        self.assertIsNone(USAGE._scan_cache_fingerprint(cache, "grok"))

    def test_partial_write_matches_full_write_in_many_scenarios(self):
        self.seed()
        scenarios = [
            ("改一个条目", lambda fc: fc.__setitem__("/s/0003.jsonl", {"sig": "n", "events": [], "days": {}}), ["/s/0003.jsonl"]),
            ("原地改字段", lambda fc: fc["/s/0010.jsonl"].__setitem__("days", {"z": 9}), ["/s/0010.jsonl"]),
            ("新增条目", lambda fc: fc.__setitem__("/s/new1.jsonl", {"sig": 1}), ["/s/new1.jsonl"]),
            ("同时新增和改", lambda fc: (fc.__setitem__("/s/new2.jsonl", {"sig": 2}),
                                        fc["/s/0001.jsonl"].__setitem__("sig", "q")), ["/s/0001.jsonl"]),
            ("什么也没变", lambda fc: None, []),
        ]
        for label, mutate, paths in scenarios:
            with self.subTest(label):
                cache = self.mutate_and_save(mutate, paths)
                self.assertEqual(self.current(), self.full_reference(cache))
                # 读回来与内存一致，顺序也一致
                loaded = USAGE._load_scan_cache()
                self.assertEqual(loaded["claude"], cache["claude"])
                self.assertEqual(list(loaded["claude"]), list(cache["claude"]))

    def test_unreported_changes_and_deletions_fall_back_to_full_write(self):
        self.seed()
        # 删条目：位置整体前移，不能只写部分桶
        cache = USAGE._load_scan_cache()
        del cache["claude"]["/s/0005.jsonl"]
        USAGE._scan_cache_note(cache, "claude", ["/s/0006.jsonl"])
        USAGE._save_scan_cache(cache)
        self.assertEqual(self.current(), self.full_reference(cache))
        # 裸标脏：已加载的键全部重编
        cache = USAGE._load_scan_cache()
        cache["claude"]["/s/0007.jsonl"] = {"sig": "bare"}
        cache["_dirty"] = True
        USAGE._save_scan_cache(cache)
        self.assertEqual(self.current(), self.full_reference(cache))
        self.assertEqual(USAGE._load_scan_cache()["claude"]["/s/0007.jsonl"], {"sig": "bare"})

    def test_it_forces_a_full_write_after_too_many_reduced_saves(self):
        self.seed()
        with mock.patch.object(USAGE, "_SCAN_PARTIAL_LIMIT", 2):
            for i in range(4):
                cache = USAGE._load_scan_cache()
                # 故意漏报：改了 0002 却只报 0001
                cache["claude"]["/s/0002.jsonl"] = {"sig": f"silent{i}"}
                USAGE._scan_cache_note(cache, "claude", ["/s/0001.jsonl"])
                USAGE._save_scan_cache(cache)
                if i < 2:
                    self.assertNotEqual(USAGE._load_scan_cache()["claude"]["/s/0002.jsonl"], {"sig": f"silent{i}"})
            self.assertEqual(USAGE._load_scan_cache()["claude"]["/s/0002.jsonl"]["sig"], "silent2",
                             "到上限后的那次保存兜住漏报")

    def test_corrupt_lazy_shard_is_dropped_when_first_used(self):
        self.seed()
        victim = next((Path(USAGE._scan_shard_dir())).glob("codex.b*.json"))
        victim.write_text("{not json")
        cache = USAGE._load_scan_cache()
        self.assertIsNone(cache.get("codex"))
        self.assertNotIn("codex", cache)
        self.assertTrue(cache.get("_dirty"))


if __name__ == "__main__":
    unittest.main()
