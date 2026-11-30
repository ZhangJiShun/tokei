import json
import os
import re
import tempfile
import unittest
from pathlib import Path
from unittest import mock

try:
    from .test_codex_limits import USAGE
except ImportError:
    from test_codex_limits import USAGE

SRC = Path(__file__).resolve().parents[1] / "Tokei" / "Sources" / "Tokei"


class LoadFailureHandlingTests(unittest.TestCase):
    def test_projects_failure_keeps_old_list(self):
        s = (SRC / "ProjectTrailView.swift").read_text()
        self.assertNotIn("?? []\n            DispatchQueue.main.async", s)
        self.assertRegex(s, r"let list: \[TrailProject\]\? =")
        self.assertRegex(s, r"if let list \{\s*cached = list")
        self.assertIn("guard !inFlight else { return }", s)
        self.assertIn("scheduleRetry()", s)
        self.assertIn("asyncAfter(deadline: .now() + 30)", s)

    def test_projects_failure_state_not_skeleton_forever(self):
        s = (SRC / "ProjectTrailView.swift").read_text()
        self.assertRegex(s, r"cached == nil && loadFailed && !loading")
        self.assertIn('L("加载失败")', s)

    def test_dashboard_failure_ends_skeleton_and_retries(self):
        s = (SRC / "DashboardView.swift").read_text() + "\n" + (SRC / "DashboardRepository.swift").read_text()
        self.assertIn("failedPeriods", s)
        self.assertRegex(s, r"failedPeriods\.insert\(key\)")
        self.assertRegex(s, r"failedPeriods\.remove\(key\)")
        self.assertIn("scheduleRetry(period)", s)
        self.assertRegex(s, r"if loading && !loadFailed")
        self.assertRegex(s, r"\$failedPeriods")

    def test_open_in_editor_uses_open_a(self):
        s = (SRC / "ProjectTrailView.swift").read_text()
        self.assertIn('openWithApp("Visual Studio Code", path)', s)
        self.assertIn('openWithApp("Ghostty", path)', s)
        self.assertIn('URL(fileURLWithPath: "/usr/bin/open")', s)
        self.assertNotRegex(s, r'arguments = \["(code|ghostty)"')
        self.assertIn("fputs(\"Tokei open -a", s)


class CollectorLoadFailureTests(unittest.TestCase):
    def test_missing_quota_anchors_are_empty_and_writable(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "quota_cycles.json")
            with mock.patch.object(USAGE, "_QUOTA_ANCHOR_FILE", path):
                self.assertEqual(USAGE._load_quota_anchors(), {})

    def test_corrupt_quota_anchors_are_not_overwritten_by_main_refresh(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "quota_cycles.json")
            Path(path).write_text("{", encoding="utf-8")
            before = Path(path).read_bytes()
            with mock.patch.object(USAGE, "_QUOTA_ANCHOR_FILE", path):
                with self.assertRaises(USAGE.QuotaAnchorReadError):
                    USAGE._load_quota_anchors()
                USAGE._record_local_quota_readings(
                    {"codex": {"pw": 75, "rw": 2_000_000_000}}, 1_900_000_000)
            self.assertEqual(Path(path).read_bytes(), before)

    def test_corrupt_quota_anchors_are_not_overwritten_by_detail(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "quota_cycles.json")
            Path(path).write_text("{not-json", encoding="utf-8")
            before = Path(path).read_bytes()
            payload = {tool: {} for tool, _ in USAGE._QUOTA_TOOLS}
            payload["codex"] = {"pw": 42, "rw": 2_000_000_000, "q_updated": 1_900_000_000}
            with mock.patch.object(USAGE, "_QUOTA_ANCHOR_FILE", path), \
                 mock.patch.object(USAGE, "_QUOTA_HISTORY_FILE", os.path.join(tmp, "missing.json")):
                USAGE._quota_cycle_specs(payload, [], [], 1_900_000_000)
            self.assertEqual(Path(path).read_bytes(), before)

    def test_corrupt_claude_quota_state_is_not_replaced_with_empty(self):
        with tempfile.TemporaryDirectory() as tmp:
            state_file = Path(tmp) / "claude_quota.json"
            state_file.write_text("{", encoding="utf-8")
            before = state_file.read_bytes()
            with mock.patch.object(USAGE, "CLAUDE_QUOTA_CACHE", str(state_file)), \
                 mock.patch.object(USAGE, "_claude_cache_records", return_value=[]):
                USAGE._scan_claude_plan_raw(now=1_900_000_000)
            self.assertEqual(state_file.read_bytes(), before)

    def test_missing_claude_quota_state_is_still_created(self):
        with tempfile.TemporaryDirectory() as tmp:
            state_file = Path(tmp) / "claude_quota.json"
            with mock.patch.object(USAGE, "CLAUDE_QUOTA_CACHE", str(state_file)), \
                 mock.patch.object(USAGE, "_claude_cache_records", return_value=[]), \
                 mock.patch.object(USAGE, "_atomic_write_json", wraps=USAGE._atomic_write_json) as write:
                USAGE._scan_claude_plan_raw(now=1_900_000_000)
            write.assert_called()
            self.assertTrue(state_file.exists())


class ScanCacheLoadFailureTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="tokei-scan-load-")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.cache = self.root / "scan_cache.json"
        for name, value in (("_SCAN_CACHE_FILE", str(self.cache)),
                            ("_LEDGER_FILE", str(self.root / "ledger.json"))):
            patcher = mock.patch.object(USAGE, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        USAGE._LEDGER_CACHE.update({"data": None, "dirty": False, "urgent": False})
        self.addCleanup(lambda: USAGE._LEDGER_CACHE.update(
            {"data": None, "dirty": False, "urgent": False}))

    def test_corrupt_scan_cache_does_not_delete_codex_event_files(self):
        self.cache.write_text("{", encoding="utf-8")
        event_dir = Path(USAGE._codex_event_cache_dir())
        event_dir.mkdir()
        marker = event_dir / ("e" * 64 + ".jsonl")
        marker.write_text("keep", encoding="utf-8")
        loaded = USAGE._load_scan_cache()
        self.assertTrue(loaded.get("_dirty"))
        self.assertTrue(marker.exists())
        self.assertTrue(event_dir.exists())

    def test_incompatible_scan_cache_version_still_clears_event_files(self):
        self.cache.write_text(json.dumps({"v": -1}), encoding="utf-8")
        event_dir = Path(USAGE._codex_event_cache_dir())
        event_dir.mkdir()
        marker = event_dir / ("e" * 64 + ".jsonl")
        marker.write_text("gone", encoding="utf-8")
        loaded = USAGE._load_scan_cache()
        self.assertTrue(loaded.get("_dirty"))
        self.assertFalse(marker.exists())


if __name__ == "__main__":
    unittest.main()

