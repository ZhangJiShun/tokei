"""Copilot CLI 采集：样本含会话汇总与逐次记录、备份镜像、写库的版本和坏库。只统计输出和高级请求。"""

import os
import shutil

from collector.tools import copilot
from rewrite_support import CollectorTestCase


class CopilotTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.install_home("copilot")

    def scan(self, cache=None):
        return copilot.scan(self.book, self.ranges, cache_dir=cache or self.cache)

    def test_fixture_totals(self):
        result = self.scan()
        total = result["ranges"]["all"]
        self.assertEqual((total["out"], total["reason"], total["credits"], total["sessions"]), (3370, 1000, 4.5, 4))
        self.assertEqual((total["coverage"], total["in"], total["cr"], total["cost"]), ("output_only", 0, 0, 0))
        self.assertEqual(sorted(result["days"]), ["2026-12-12", "2026-12-13", "2026-12-14", "2026-12-15"])
        self.assertEqual(self.scan(), result)

    def test_shutdown_summary_wins_and_is_dated_at_session_start(self):
        day = self.scan()["days"]["2026-12-13"]
        # 汇总：sonnet 2400（含推理 600）+ gpt 300；逐次记录 500 不算；备份镜像不重复
        self.assertEqual((day["out"], day["reason"], day["credits"]), (1800 + 300 - 300, 600, 3.0))

    def test_database_sessions_are_counted_from_database(self):
        day = self.scan()["days"]["2026-12-14"]
        self.assertEqual((day["out"], day["reason"], day["sessions"]), (700, 300, ["cp-s5"]))

    def test_extra_mirror_copy_changes_nothing(self):
        before = self.scan()["ranges"]["all"]
        shutil.copy(self.path(".copilot", "session-state", "cp-s2", "events.jsonl"),
                    self.path(".copilot", "backup", "cp-s2-again.jsonl"))
        after = self.scan(self.cache + "-2")["ranges"]["all"]
        self.assertEqual((after["out"], after["reason"]), (before["out"], before["reason"]))

    def test_output_includes_reasoning_split(self):
        self.assertEqual(copilot.split_output(100, 30), (70, 30))
        self.assertEqual(copilot.split_output(10, 30), (0, 10))
        self.assertEqual(copilot.split_output("x", None), (0, 0))

    def test_moment_formats(self):
        self.assertEqual(copilot.moment(1797300000).date().isoformat(), "2026-12-15")
        self.assertEqual(copilot.moment(1797300000000).date().isoformat(), "2026-12-15")
        self.assertEqual(copilot.moment(1797300000000000).date().isoformat(), "2026-12-15")
        self.assertIsNone(copilot.moment("bad"))
        self.assertIsNone(copilot.moment(float("nan")))
