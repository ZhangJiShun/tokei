"""Qwen Code 采集：样本含自定义运行时目录、逐次记录（重复 ID、坏行）和会话累计（补差额、截断）。"""

import os

from collector.core.pricing import PriceBook
from collector.tools import qwencode
from rewrite_support import CollectorTestCase


class QwenCodeTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.install_home("qwencode")

    def scan(self):
        return qwencode.scan(self.book, self.ranges, cache_dir=self.cache)

    def test_requests_plus_summary_remainder(self):
        day = self.scan()["days"]["2026-12-15"]
        # 逐次：r1 4000+8000 缓存、r2 以最后一行为准 5000+1000、r3 只有缓存数 3000；
        # s-a 累计减逐次后：qwen3.8 剩 12000 新输入（缓存差额为负截成 0），coder-model 无剩余，qwen3.7 整份 3000+1000
        self.assertEqual((day["in"], day["cr"], day["out"], day["reason"]),
                         (4000 + 5000 + 0 + 12000 + 3000, 8000 + 1000 + 3000 + 1000, 2500, 500))

    def test_summary_smaller_than_requests_adds_nothing(self):
        day = self.scan()["days"]["2026-12-14"]
        # r4（localDate 优先）+ r5（缓存 4000 截到输入 1500）；s-b 累计比逐次少，差额为 0
        self.assertEqual((day["in"], day["cr"], day["out"]), (1500 + 0, 500 + 1500, 150))

    def test_runtime_dir_from_settings_and_env(self):
        self.assertNotIn(777777, [d["in"] for d in self.scan()["days"].values()])
        os.environ["QWEN_RUNTIME_DIR"] = self.path(".qwen")
        day = qwencode.scan(self.book, self.ranges, cache_dir=self.cache + "-env")["days"]["2026-12-15"]
        self.assertGreaterEqual(day["in"], 777777)

    def test_costs_are_repriced_and_unpriced_models_cost_nothing(self):
        total = self.scan()["ranges"]["all"]
        rows = {row["name"]: row for row in total["models"]}
        qwen = rows["Qwen3.8 Max"]
        self.assertAlmostEqual(qwen["cost"], (59500 * 2.0 + (6150 + 700) * 6.0 + 33000 * 0.25) / 1e6, places=9)
        self.assertEqual(rows["Coder Model"]["cost"], 0.0)
        self.assertEqual(total["sessions"], 7)

    def test_no_speed_samples_like_old_collector(self):
        # 旧脚本合并同小时条目时丢了计时，从未产生速度样本；照此不输出
        self.assertIsNone(self.scan()["ranges"]["all"]["perf"])

    def test_cache_round_trip(self):
        cold = self.scan()
        self.assertEqual(self.scan(), cold)

    def test_nothing_installed(self):
        os.environ["QWEN_HOME"] = self.path("missing")
        result = qwencode.scan(self.book, self.ranges, cache_dir=self.cache + "-none")
        self.assertEqual(result["days"], {})
        self.assertEqual(result["ranges"]["all"]["in"], 0)

    def test_price_change_with_warm_cache_matches_cold_start(self):
        self.scan()
        dearer = PriceBook(catalog={}, official={}, overrides={"models": {
            "qwen/qwen3.8-max": {"in": 20.0, "out": 60.0, "cache_read": 2.5, "cache_write": 25.0}}})
        warm = qwencode.scan(dearer, self.ranges, cache_dir=self.cache)
        cold = qwencode.scan(dearer, self.ranges, cache_dir=self.cache + "-cold")
        self.assertEqual(warm, cold)
