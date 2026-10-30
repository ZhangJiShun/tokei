"""派生缓存的按天清理：只清无人引用的陈旧孤儿，活条目、manifest 里的副本、明文目录一律不动。"""
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

try:
    from .test_codex_limits import USAGE
except ImportError:
    from test_codex_limits import USAGE

DAY = 24 * 3600
NOW = 2_000_000_000.0


def _make(path, size=10, age_days=0):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(b"x" * size)
    stamp = NOW - age_days * DAY
    os.utime(path, (stamp, stamp))
    return path


class CacheGcTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="tokei-cache-gc-")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.cache = self.root / "cache"
        self.cache.mkdir()
        patcher = mock.patch.object(USAGE, "_SCAN_CACHE_FILE", str(self.cache / "scan_cache.json"))
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_codex_orphans_removed_live_and_recent_kept(self):
        live = self.root / "live.jsonl"
        live.write_text("{}")
        live_cache = Path(USAGE._codex_event_cache_path(str(live)))
        _make(live_cache, 100, age_days=90)               # 被引用：再老也留
        old_orphan = _make(live_cache.parent / ("a" * 64 + ".jsonl"), 50, age_days=30)
        young_orphan = _make(live_cache.parent / ("b" * 64 + ".jsonl"), 50, age_days=2)
        old_tmp = _make(live_cache.parent / ".codex-events-x.jsonl", 5, age_days=3)
        young_tmp = _make(live_cache.parent / ".codex-events-y.jsonl", 5, age_days=0)
        removed, freed = USAGE._codex_sweep_orphan_event_cache({str(live): {}}, now=NOW)
        self.assertEqual((removed, freed), (2, 55))
        self.assertTrue(live_cache.exists())
        self.assertTrue(young_orphan.exists() and young_tmp.exists())
        self.assertFalse(old_orphan.exists() or old_tmp.exists())

    def test_codex_sweep_is_throttled_to_once_a_day(self):
        directory = Path(USAGE._codex_event_cache_dir())
        orphan = _make(directory / ("c" * 64 + ".jsonl"), 7, age_days=30)
        self.assertEqual(USAGE._codex_sweep_orphan_event_cache({}, now=NOW), (1, 7))
        again = _make(directory / ("d" * 64 + ".jsonl"), 7, age_days=30)
        self.assertEqual(USAGE._codex_sweep_orphan_event_cache({}, now=NOW + 3600), (0, 0))
        self.assertTrue(again.exists())
        self.assertEqual(USAGE._codex_sweep_orphan_event_cache({}, now=NOW + DAY + 1), (1, 7))
        self.assertFalse(orphan.exists() or again.exists())

    def test_codex_missing_dir_is_harmless(self):
        self.assertEqual(USAGE._codex_sweep_orphan_event_cache({}, now=NOW), (0, 0))

    def _dsh(self, manifest=True):
        root = self.root / "dsh"
        listed = _make(root / "p1" / "s1" / "session.jsonl", 100, age_days=100)
        if manifest:
            (root / "manifest.json").write_text(json.dumps(
                {"p1/s1/session.jsonl.zstd": {"size": 1, "modified": 1.0}}))
        return root, listed

    def test_dsh_removes_stale_strays_and_empty_dirs_only(self):
        root, listed = self._dsh()
        stray = _make(root / "p2" / "s2" / "session.jsonl", 40, age_days=30)
        fresh = _make(root / "p3" / "s3" / "session.jsonl", 40, age_days=1)
        other = _make(root / "p1" / "s1" / "notes.txt", 3, age_days=99)
        empty_old = root / "p4" / "s4"
        empty_old.mkdir(parents=True)
        os.utime(empty_old, (NOW - 3 * DAY, NOW - 3 * DAY))
        os.utime(empty_old.parent, (NOW - 3 * DAY, NOW - 3 * DAY))
        removed, freed = USAGE._deepseek_sweep_decompressed_cache(str(root), now=NOW)
        self.assertEqual((removed, freed), (1, 40))
        self.assertTrue(listed.exists() and fresh.exists() and other.exists())
        self.assertTrue((root / "manifest.json").exists())
        self.assertFalse(stray.exists())
        self.assertFalse((root / "p2").exists())
        self.assertFalse((root / "p4").exists())

    def test_dsh_without_manifest_is_left_alone(self):
        root, listed = self._dsh(manifest=False)
        stray = _make(root / "p2" / "s2" / "session.jsonl", 40, age_days=300)
        self.assertEqual(USAGE._deepseek_sweep_decompressed_cache(str(root), now=NOW), (0, 0))
        self.assertTrue(listed.exists() and stray.exists())

    def test_dsh_corrupt_manifest_is_left_alone(self):
        root, listed = self._dsh()
        (root / "manifest.json").write_text("{not json")
        self.assertEqual(USAGE._deepseek_sweep_decompressed_cache(str(root), now=NOW), (0, 0))
        self.assertTrue(listed.exists())


if __name__ == "__main__":
    unittest.main()
