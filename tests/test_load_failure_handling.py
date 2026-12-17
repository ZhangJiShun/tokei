import json
import os
import re
import sys
import unittest
from pathlib import Path
from unittest import mock

_HERE = os.path.dirname(os.path.abspath(__file__))
for _path in (os.path.join(_HERE, "collector"), os.path.dirname(_HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)

from collector.commands import quota_cycles, quota_detail, refresh  # noqa: E402
from collector.core.cache import ToolCache  # noqa: E402
from collector.quotas import claude as claude_quota  # noqa: E402
from collector.tools import codex  # noqa: E402
from rewrite_support import CODEX_FIXTURE, CollectorTestCase, read_lines, write_lines  # noqa: E402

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


class CollectorLoadFailureTests(CollectorTestCase):
    """读不出来的状态文件不能被空内容盖掉（原文件留给用户恢复）；文件不存在则照常创建。"""

    def setUp(self):
        super().setUp()
        self.tokei_home = os.path.join(self.work, "tokei-home")
        os.makedirs(self.tokei_home)
        patcher = mock.patch.dict(os.environ, {"TOKEI_HOME": self.tokei_home})
        patcher.start()
        self.addCleanup(patcher.stop)
        self.anchors = quota_cycles.anchor_file()

    def codex_payload(self):
        payload = {tool: {} for tool, _ in quota_cycles.QUOTA_TOOLS}
        payload["codex"] = {"pw": 42, "rw": 2_000_000_000, "q_updated": 1_900_000_000}
        return payload

    def test_missing_quota_anchors_are_empty_and_writable(self):
        self.assertEqual(quota_cycles.load_anchors(), {})
        self.assertTrue(refresh.record_quota_readings({"codex": {"pw": 75, "rw": 2_000_000_000}}, 1_900_000_000))
        self.assertIn("codex", quota_cycles.load_anchors())
        self.assertTrue(os.path.isfile(self.anchors))

    def test_corrupt_quota_anchors_are_not_overwritten_by_main_refresh(self):
        Path(self.anchors).write_text("{", encoding="utf-8")
        before = Path(self.anchors).read_bytes()
        with self.assertRaises(quota_cycles.AnchorReadError):
            quota_cycles.load_anchors()
        refresh.record_quota_readings({"codex": {"pw": 75, "rw": 2_000_000_000}}, 1_900_000_000)
        self.assertEqual(Path(self.anchors).read_bytes(), before)

    def test_corrupt_quota_anchors_are_not_overwritten_by_detail(self):
        Path(self.anchors).write_text("{not-json", encoding="utf-8")
        before = Path(self.anchors).read_bytes()
        devices = [("本机", {}, {}, {})]
        quota_detail.cycle_specs(self.codex_payload(), devices, [], 1_900_000_000)
        self.assertEqual(Path(self.anchors).read_bytes(), before)

    def test_missing_quota_anchors_are_written_by_detail(self):
        """对照：同样的调用在文件不存在时会落盘，上一条的“没变”才说明是保护而不是没写。"""
        charted, _missing, _anchors = quota_detail.cycle_specs(self.codex_payload(), [("本机", {}, {}, {})], [],
                                                               1_900_000_000)
        self.assertIn("codex", charted)
        self.assertIn("codex", quota_cycles.load_anchors())

    def test_corrupt_claude_quota_state_is_not_replaced_with_empty(self):
        state_file = Path(self.tokei_home, claude_quota.STATE_FILE)
        state_file.write_text("{", encoding="utf-8")
        before = state_file.read_bytes()
        with mock.patch.object(claude_quota, "cache_files", return_value=[]):
            claude_quota.from_cache_files(1_900_000_000)
        self.assertEqual(state_file.read_bytes(), before)

    def test_missing_claude_quota_state_is_still_created(self):
        state_file = Path(self.tokei_home, claude_quota.STATE_FILE)
        with mock.patch.object(claude_quota, "cache_files", return_value=[]):
            claude_quota.from_cache_files(1_900_000_000)
        self.assertTrue(state_file.exists())
        self.assertEqual(json.loads(state_file.read_text())["version"], claude_quota.STATE_VERSION)


class ToolCacheLoadFailureTests(CollectorTestCase):
    """旧脚本：扫描缓存损坏时不删 Codex 事件文件；缓存版本不兼容才清掉。新采集器的缓存是每工具一份 JSON，
    损坏或版本不兼容都只是“当没有缓存”，重新解析日志后重写自己那一份，别的文件（其他工具的缓存、整工具复用）不动。"""

    def setUp(self):
        super().setUp()
        write_lines(os.path.join(self.codex_sessions(), "2026", "12", "10", os.path.basename(CODEX_FIXTURE)),
                    read_lines(CODEX_FIXTURE))
        os.makedirs(self.cache)
        self.cache_file = os.path.join(self.cache, "codex.json")
        self.sibling = os.path.join(self.cache, "claude.json")
        Path(self.sibling).write_text("keep", encoding="utf-8")

    def scan(self):
        return codex.scan(self.book, self.ranges, cache_dir=self.cache)

    def test_corrupt_cache_is_rebuilt_without_touching_other_files(self):
        Path(self.cache_file).write_text("{", encoding="utf-8")
        self.assertEqual(ToolCache("codex", codex.RULES_VERSION, self.cache).load().files, {})
        result = self.scan()
        self.assertEqual(result["ranges"]["all"]["in"], 71706 - 49280)
        saved = json.loads(Path(self.cache_file).read_text())
        self.assertEqual(saved["rules"], codex.RULES_VERSION)
        self.assertEqual(len(saved["files"]), 1)
        self.assertEqual(Path(self.sibling).read_text(), "keep")

    def test_incompatible_cache_version_is_dropped_and_rewritten(self):
        stale = {"format": 1, "rules": -1, "files": {"/gone.jsonl": {"sig": "x"}}}
        Path(self.cache_file).write_text(json.dumps(stale), encoding="utf-8")
        self.assertEqual(ToolCache("codex", codex.RULES_VERSION, self.cache).load().files, {})
        self.scan()
        saved = json.loads(Path(self.cache_file).read_text())
        self.assertEqual(saved["rules"], codex.RULES_VERSION)
        self.assertNotIn("/gone.jsonl", saved["files"])
        self.assertEqual(Path(self.sibling).read_text(), "keep")


if __name__ == "__main__":
    unittest.main()

