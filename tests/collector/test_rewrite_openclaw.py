"""OpenClaw 采集：样本含任务库、登记表（相对 / ~ / 重复 / 不存在 / 坏库）、文本与 zstd 正文、旧版 JSONL 和跨来源选副本。"""

import json
import os
import unittest

from collector.tools import openclaw
from rewrite_support import CollectorTestCase


class OpenClawTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.install_home("openclaw")

    def scan(self):
        return openclaw.scan(self.book, self.ranges, cache_dir=self.cache)

    def test_fixture_totals_and_tasks(self):
        result = self.scan()
        total, today = result["ranges"]["all"], result["ranges"]["today"]
        # 没有 zstd 解码器（3.14 以前的标准库）时 12-14 那几条压缩事件读不了
        packed = (2220, 560, 8000) if openclaw.zstd_available() else (0, 0, 0)
        self.assertEqual((total["in"], total["out"], total["cr"], total["cw"], total["reason"]),
                         (13500 + packed[0], 2190 + packed[1], 41600 + packed[2], 1400, 50))
        # s-main-1、s-shared、s-coder、s-tie、legacy-a
        self.assertEqual(total["sessions"], 5)
        # 12-15：两个完成（大小写不论）、一个失败、进行中和状态为空只算总数；created_at=0 不算
        self.assertEqual((today["tasks"], today["completed"], today["failed"]), (5, 2, 1))
        self.assertEqual((total["tasks"], total["completed"], total["failed"]), (8, 4, 2))
        self.assertNotIn("cost_cny", total)
        expected = ["2026-10-01", "2026-11-20", "2026-12-02", "2026-12-10", "2026-12-12", "2026-12-13",
                    "2026-12-14", "2026-12-15"]
        self.assertEqual(sorted(result["days"]), expected if openclaw.zstd_available() else
                         [day for day in expected if day != "2026-12-14"])

    @unittest.skipUnless(openclaw.zstd_available(), "没有 zstd 解码器")
    def test_compressed_events_are_read_and_deduped(self):
        day = self.scan()["days"]["2026-12-14"]
        # e2（没有事件时间，按 created_at 落在 12-14）+ 两份内容相同的无 id 压缩事件只算一份
        self.assertEqual((day["in"], day["out"], day["cr"]), (2000 + 220, 500 + 60, 8000))
        # e2 日志没成本：按 GPT-5.5 的价估（in 1.25 / out 10 / cache_read 0.125 每百万）+ 0.002
        price = self.book.price("openai/gpt-5.5")
        estimate = (2000 * price["in"] + 500 * price["out"] + 8000 * price["cache_read"]) / 1e6
        self.assertAlmostEqual(day["cost"], estimate + 0.002, places=9)

    def test_today_dedupes_and_prices_missing_costs(self):
        day = self.scan()["days"]["2026-12-15"]
        # e1 一次（压缩重复按 id 去掉）、无 id 文本事件一次、e3、e4、e5；坏正文和轨迹日志不读
        self.assertEqual(day["in"], 1200 + 300 + 100 + 5000 + 700)
        models = day["models"]
        self.assertEqual(models["deepseek/deepseek-v4-pro"]["in"], 5000)    # 会话窗口的模型
        self.assertGreater(models["deepseek/deepseek-v4-pro"]["cost"], 0)    # 按价估
        self.assertEqual(models["mystery-model-x"]["cost"], 0.0)            # 没有价
        self.assertAlmostEqual(models["openai/gpt-5.5"]["cost"], 0.0025)    # total 为 0 用分项和
        self.assertAlmostEqual(models["anthropic/claude-sonnet-5.5"]["cost"], 0.054)

    def test_session_copy_with_more_tokens_wins(self):
        day = self.scan()["days"]["2026-12-10"]
        # s-shared：JSONL 那份（sh1 + sh2，重复行只算一次）比库里那份（只有 sh1）多
        self.assertEqual((day["in"], day["out"], day["cr"]), (900, 170, 3000))
        # s-tie 两份一样，只算一份
        self.assertEqual(self.scan()["days"]["2026-12-12"]["in"], 400)

    def test_perf_from_event_and_request_timestamps(self):
        perf = self.scan()["ranges"]["all"]["perf"]
        self.assertEqual(perf["n"], 3)
        self.assertEqual(perf["en"], 0)

    def test_cache_is_reused_and_refreshed_on_change(self):
        cold = self.scan()
        self.assertEqual(self.scan(), cold)
        path = self.path(".openclaw", "agents", "main", "sessions", "legacy-a.jsonl")
        with open(path, "a", encoding="utf-8") as handle:
            handle.write(json.dumps({"type": "message", "timestamp": "2026-12-15T04:00:00Z", "message": {
                "role": "assistant", "model": "x-ai/grok-4.6",
                "usage": {"input": 11, "output": 7, "cost": {"total": 0.5}}}}) + "\n")
        os.utime(path, None)
        warm = self.scan()
        self.assertEqual(warm["ranges"]["today"]["in"], cold["ranges"]["today"]["in"] + 11)
        self.assertAlmostEqual(warm["ranges"]["all"]["cost"], cold["ranges"]["all"]["cost"] + 0.5)

    def test_state_dir_can_be_moved(self):
        os.environ["OPENCLAW_STATE_DIR"] = self.path("elsewhere")
        result = self.scan()
        self.assertEqual(result["ranges"]["all"]["in"], 0)
        self.assertEqual(result["ranges"]["all"]["tasks"], 0)
