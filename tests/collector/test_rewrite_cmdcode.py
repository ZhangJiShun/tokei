"""Command Code 采集：消息跨转录去重、没有 ID 的按内容认、只有成本、不带时区按 UTC、副本与审计日志不读。"""

import json
import os
import shutil

from collector.tools import cmdcode
from rewrite_support import CollectorTestCase

DEMO = (".commandcode", "projects", "-work-demo-cc")


class CommandCodeTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.install_home("cmdcode")

    def scan(self):
        return cmdcode.scan(self.book, self.ranges, cache_dir=self.cache)

    def test_fixture_totals(self):
        result = self.scan()
        total = result["ranges"]["all"]
        self.assertEqual((total["in"], total["out"], total["cr"], total["cw"], total["reason"]),
                         (15570, 1910, 59000, 1200, 0))
        self.assertAlmostEqual(total["cost"], 0.0739, places=9)
        self.assertEqual(total["sessions"], 3)
        self.assertEqual(sorted(result["days"]),
                         ["2026-11-25", "2026-12-01", "2026-12-09", "2026-12-14", "2026-12-15"])

    def test_duplicates_within_and_across_transcripts_count_once(self):
        today = self.scan()["days"]["2026-12-15"]
        # m-1 两遍 + 续接会话里重放一遍 → 一次；无 ID 的两条相同 → 一次；成本坏值记 0、布尔 token 记 0
        self.assertEqual((today["in"], today["out"], today["cr"]), (3000 + 1800 + 500 + 70, 450 + 300 + 40, 27000))
        self.assertAlmostEqual(today["cost"], 0.0213 + 0.0011 + 0.0005, places=9)
        self.assertEqual(today["sessions"], ["cc-sess-1"])

    def test_models_follow_session_record_and_model_change(self):
        rows = {row["model_id"]: row for row in self.scan()["ranges"]["all"]["models"]}
        self.assertEqual(rows["openai/gpt-5.5"]["in"], 1800 + 500 + 70)
        self.assertEqual(rows["anthropic/claude-opus-5.5"]["cost"], 0.004)   # 日志成本，不重算

    def test_naive_timestamp_is_utc_and_session_falls_back_to_path(self):
        result = self.scan()
        self.assertEqual(result["days"]["2026-12-14"]["in"], 2200)
        other = self.path(".commandcode", "projects", "-work-other-cc", "cc-sess-3.jsonl")
        self.assertEqual(result["days"]["2026-11-25"]["sessions"], [other])

    def test_configured_root_replaces_default(self):
        os.environ["TOKEI_CMDCODE_DIR"] = self.path("elsewhere")
        self.assertEqual(self.scan()["ranges"]["all"]["in"], 0)

    def test_cache_is_reused_and_refreshed_on_change(self):
        cold = self.scan()
        self.assertEqual(self.scan(), cold)
        path = self.path(*DEMO, "cc-sess-2.jsonl")
        with open(path, "a", encoding="utf-8") as handle:
            handle.write(json.dumps({"type": "message", "id": "m-new", "timestamp": "2026-12-15T03:00:00Z",
                                     "message": {"role": "assistant"},
                                     "usage": {"inputTokens": 11, "outputTokens": 2, "costUsd": 0.001}}) + "\n")
        warm = self.scan()
        self.assertEqual(warm["ranges"]["all"]["in"], cold["ranges"]["all"]["in"] + 11)
        self.assertEqual(warm["ranges"]["today"]["sessions"], 2)

    def test_unreadable_file_is_not_cached(self):
        reference = self.scan()
        shutil.rmtree(self.cache)
        path = self.path(*DEMO, "cc-sess-2.jsonl")
        os.chmod(path, 0)
        self.addCleanup(os.chmod, path, 0o644)
        self.assertNotEqual(self.scan(), reference)   # 这一轮读不了
        os.chmod(path, 0o644)
        # 文件没变、权限恢复：不能沿用“读不了”时的空结果，要重读
        self.assertEqual(self.scan(), reference)
