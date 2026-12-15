"""OpenCode 采集：样本含新旧两张消息表、老版 JSON 文件和 DeepSeek 官方直连消息。"""

import json
import os
from datetime import datetime, timezone

from collector.core import deepseek_price
from collector.core.pricing import PriceBook
from collector.tools import opencode
from rewrite_support import CollectorTestCase


class OpenCodeTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.install_home("opencode")

    def scan(self):
        return opencode.scan(self.book, self.ranges, cache_dir=self.cache)

    def test_fixture_totals(self):
        result = self.scan()
        total = result["ranges"]["all"]
        self.assertEqual((total["in"], total["out"], total["cr"], total["cw"], total["reason"], total["sessions"]),
                         (38500, 3450, 78000, 2000, 450, 4))
        self.assertAlmostEqual(total["cost"], 0.0258, places=6)
        self.assertAlmostEqual(total["cost_cny"], 0.1467, places=6)
        self.assertEqual(self.scan(), result)

    def test_deepseek_official_messages_cost_yuan_not_dollars(self):
        rows = {row["name"]: row for row in self.scan()["ranges"]["all"]["models"]}
        self.assertEqual(rows["Deepseek V4 Pro"]["cost"], 0.0)
        self.assertGreater(rows["Deepseek V4 Pro"]["cost_cny"], 0)

    def test_new_table_stream_timing(self):
        perf = self.scan()["ranges"]["all"]["perf"]
        self.assertEqual(perf["n"], 1)
        self.assertEqual(perf["ttft"], 1.22)

    def test_json_files_already_in_database_are_skipped(self):
        before = self.scan()["ranges"]["all"]["in"]
        folder = self.path(".local", "share", "opencode", "storage", "message", "ses_dup")
        os.makedirs(folder)
        with open(os.path.join(folder, "msg_new.json"), "w") as handle:
            json.dump({"id": "msg_new", "role": "assistant", "sessionID": "ses_dup", "modelID": "gpt-5.5",
                       "time": {"created": 1797300000000}, "tokens": {"input": 11, "output": 1}}, handle)
        self.assertEqual(opencode.scan(self.book, self.ranges, cache_dir=self.cache)["ranges"]["all"]["in"], before + 11)

    def test_zero_cost_estimated_from_price_table(self):
        record = opencode.message_usage({"role": "assistant", "modelID": "gpt-5.5", "time": {"created": 1797300000000},
                                         "tokens": {"input": 1000, "output": 100}}, self.book)
        self.assertAlmostEqual(record["cost"], (1000 * 5.0 + 100 * 30.0) / 1e6)
        self.assertIsNone(opencode.message_usage({"role": "user"}, self.book))


class DeepSeekPriceTests(CollectorTestCase):
    def test_legacy_peak_off_peak_and_flash_cut(self):
        legacy = deepseek_price.official_price("deepseek-v4-pro", datetime(2026, 8, 1, 2, tzinfo=timezone.utc), self.book)
        self.assertEqual(legacy["in"], 3.0)
        # 2026-12-14 是周一：UTC 2 点高峰、UTC 12 点低谷
        peak = deepseek_price.official_price("deepseek-v4-pro", datetime(2026, 12, 14, 2, tzinfo=timezone.utc), self.book)
        off = deepseek_price.official_price("deepseek-v4-pro", datetime(2026, 12, 14, 12, tzinfo=timezone.utc), self.book)
        self.assertEqual((peak["in"], off["in"]), (9.0, 4.5))
        weekend = deepseek_price.official_price("deepseek-v4-pro", datetime(2026, 12, 13, 2, tzinfo=timezone.utc), self.book)
        self.assertEqual(weekend["in"], 4.5)
        flash = deepseek_price.official_price("deepseek-v4-flash", 1797300000000, self.book)
        self.assertIn(flash["in"], (1.0, 2.0))
        self.assertIsNone(deepseek_price.official_price("gpt-5.5", 1797300000, self.book))
        self.assertIsNone(deepseek_price.official_price("deepseek-v4-pro", "bad", self.book))


class OpenCodePriceChangeTests(CollectorTestCase):
    def test_price_change_with_warm_cache_matches_cold_start(self):
        self.install_home("opencode")
        opencode.scan(self.book, self.ranges, cache_dir=self.cache)
        dearer = PriceBook(catalog={}, official={}, overrides={"models": {
            "openai/gpt-5.5": {"in": 50.0, "out": 300.0, "cache_read": 5.0, "cache_write": 50.0}}})
        warm = opencode.scan(dearer, self.ranges, cache_dir=self.cache)
        cold = opencode.scan(dearer, self.ranges, cache_dir=self.cache + "-cold")
        self.assertEqual(warm, cold)
