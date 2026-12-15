"""Muse Code 采集：两种会话目录层级、记录 ID 去重、运行配置的模型、没有模型、各种时间戳。"""

import json
import os
import shutil

from collector.tools import musecode
from rewrite_support import CollectorTestCase

SESSIONS = (".local", "share", "muse", "sessions")


class MuseCodeTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.install_home("musecode")

    def scan(self):
        return musecode.scan(self.book, self.ranges, cache_dir=self.cache)

    def test_fixture_totals(self):
        result = self.scan()
        total = result["ranges"]["all"]
        self.assertEqual((total["in"], total["out"], total["cr"], total["cw"], total["reason"]),
                         (17200, 4350, 42400, 700, 1100))
        self.assertEqual(total["sessions"], 3)
        self.assertEqual(sorted(result["days"]),
                         ["2026-11-22", "2026-12-02", "2026-12-08", "2026-12-14", "2026-12-15"])

    def test_duplicate_records_cached_split_and_misplaced_files(self):
        today = self.scan()["days"]["2026-12-15"]
        # rec-a1 只算一次（新输入 12000-8000）；rec-a2（5000-3000）；无 ID 那条缓存读截到输入（400）；
        # ISO 时间、全 0 的跳过；层级不对的文件（99999）不读
        self.assertEqual((today["in"], today["cr"], today["out"]), (4000 + 2000 + 0, 8000 + 3000 + 400, 1360))
        self.assertEqual(today["sessions"], ["muse-sess-a"])

    def test_models_from_run_configuration_and_missing(self):
        result = self.scan()
        rows = {row["model_id"]: row for row in result["ranges"]["all"]["models"]}
        self.assertEqual(sorted(rows), ["anthropic/claude-sonnet-5.5", "muse-spark"])
        self.assertEqual(result["days"]["2026-12-08"]["models"], {})   # 运行没配模型：只进合计
        price = self.book.price("anthropic/claude-sonnet-5.5")
        expected = (2000 * price["in"] + 400 * price["out"] + 3000 * price["cache_read"]
                    + 700 * price["cache_write"]) / 1e6
        self.assertAlmostEqual(rows["anthropic/claude-sonnet-5.5"]["cost"], expected, places=9)

    def test_session_without_stream_id_uses_file_path(self):
        day = self.scan()["days"]["2026-12-02"]
        self.assertEqual(day["sessions"], [self.path(*SESSIONS, "2026", "12", "02", "muse-sess-c", "session.jsonl")])

    def test_configured_root_replaces_default(self):
        os.environ["TOKEI_MUSE_DIR"] = self.path("elsewhere")
        self.assertEqual(self.scan()["ranges"]["all"]["in"], 0)

    def test_cache_is_reused_and_refreshed_on_change(self):
        cold = self.scan()
        self.assertEqual(self.scan(), cold)
        path = self.path(*SESSIONS, "muse-sess-b", "session.jsonl")
        with open(path, "a", encoding="utf-8") as handle:
            handle.write(json.dumps({"payload_type": "runtime.session", "source_run_record_id": "rec-new",
                                     "recorded_at": 1797310000, "payload": {"kind": "run", "run_id": "run-b1",
                                     "event": {"kind": "model_completed", "usage": {"input_tokens": 9,
                                                                                    "output_tokens": 4}}}}) + "\n")
        warm = self.scan()
        self.assertEqual(warm["ranges"]["all"]["in"], cold["ranges"]["all"]["in"] + 9)
        self.assertEqual(warm["ranges"]["today"]["sessions"], 2)

    def test_unreadable_file_is_not_cached(self):
        reference = self.scan()
        shutil.rmtree(self.cache)
        path = self.path(*SESSIONS, "muse-sess-b", "session.jsonl")
        os.chmod(path, 0)
        self.addCleanup(os.chmod, path, 0o644)
        self.assertNotEqual(self.scan(), reference)   # 这一轮读不了
        os.chmod(path, 0o644)
        # 文件没变、权限恢复：不能沿用“读不了”时的空结果，要重读
        self.assertEqual(self.scan(), reference)
