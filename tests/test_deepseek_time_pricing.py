"""DeepSeek 官方价按调用时刻分峰谷与新旧价（新采集器 collector.core.deepseek_price / collector.tools.deepseek_harness）。"""

import os
import sys
import unittest
from datetime import datetime, timezone

_HERE = os.path.dirname(os.path.abspath(__file__))
for _path in (os.path.join(_HERE, "collector"), os.path.dirname(_HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)

from collector.core.deepseek_price import official_price  # noqa: E402
from collector.core.pricing import PriceBook  # noqa: E402
from collector.tools import deepseek_harness  # noqa: E402
from rewrite_support import fixed_book  # noqa: E402
from test_deepseek_harness import harness_event, record_of  # noqa: E402


class DeepSeekTimePricingTests(unittest.TestCase):
    def setUp(self):
        self.book = fixed_book()

    def price(self, model, at):
        return official_price(model, at, self.book)

    @staticmethod
    def at_utc(day, hour, minute=0):
        return datetime(2026, 8, day, hour, minute, tzinfo=timezone.utc)

    def test_flash_peak_boundaries_are_evaluated_in_beijing_time(self):
        # 01:00 UTC = 09:00 北京时间，10:00 UTC = 18:00 北京时间
        off_peak_before_morning = self.price("deepseek-v4-flash", self.at_utc(19, 0, 59))
        peak_morning = self.price("deepseek-v4-flash", self.at_utc(19, 1))
        off_peak_midday = self.price("deepseek-v4-flash", self.at_utc(19, 4))
        peak_afternoon = self.price("deepseek-v4-flash", self.at_utc(19, 6))
        off_peak_evening = self.price("deepseek-v4-flash", self.at_utc(19, 10))
        self.assertEqual(off_peak_before_morning["in"], 1.5)
        self.assertEqual(peak_morning["in"], 3.0)
        self.assertEqual(off_peak_midday["in"], 1.5)
        self.assertEqual(peak_afternoon["in"], 3.0)
        self.assertEqual(off_peak_evening["in"], 1.5)

    def test_pro_uses_the_same_schedule_with_its_own_prices(self):
        price = self.price("DeepSeek-V4-Pro-0813", self.at_utc(19, 1))
        self.assertEqual(price["in"], 9.0)
        self.assertEqual(price["out"], 27.0)
        self.assertEqual(price["cache_read"], 0.30)

    def test_price_change_is_effective_at_midnight_and_keeps_previous_history(self):
        before_cutover = self.price("deepseek-v4-flash", self.at_utc(16, 15, 59))
        at_cutover = self.price("deepseek-v4-flash", self.at_utc(16, 16))
        peak_after_cutover = self.price("deepseek-v4-flash", self.at_utc(17, 1))
        self.assertEqual((before_cutover["in"], before_cutover["out"], before_cutover["cache_read"]), (1.0, 2.0, 0.02))
        self.assertEqual((at_cutover["in"], at_cutover["out"], at_cutover["cache_read"]), (1.5, 4.5, 0.05))
        self.assertEqual(peak_after_cutover["in"], 3.0)

    def test_nonofficial_route_uses_static_pricing(self):
        event = harness_event("assistant/message", int(self.at_utc(19, 1).timestamp() * 1000), 1, 1,
                              {"inputTokens": 1_000_000, "outputTokens": 1_000_000}, model="deepseek-v4-flash")
        event["data"]["message"]["source"]["provider"] = "openrouter"
        book = PriceBook(catalog={"models": {"deepseek/deepseek-v4-flash": {
            "in": 0.1, "out": 0.2, "cache_read": 0.01, "cache_write": 0.0}}}, overrides={}, official={})
        self.assertAlmostEqual(record_of(event, book)["cost"], 0.3)

    def test_harness_event_cost_uses_event_timestamp(self):
        event = harness_event("assistant/message", int(self.at_utc(19, 1).timestamp() * 1000), 1, 1,
                              {"inputTokens": 1_000_000, "outputTokens": 1_000_000}, model="deepseek-v4-flash")
        record = record_of(event, self.book)
        self.assertEqual(record["cost"], 0)
        self.assertAlmostEqual(record["cost_cny"], 12.0)
        # 没有时刻的事件不算；不能悄悄拿今天的价格
        event.pop("time")
        self.assertIsNone(record_of(event, self.book))

    def test_weekend_stays_off_peak(self):
        self.assertEqual(self.price("deepseek-v4-flash", self.at_utc(22, 1))["in"], 1.5)

    def test_september_cutover_preserves_history_and_updates_all_flash_names(self):
        before = datetime(2026, 9, 10, 3, 59, 59, tzinfo=timezone.utc)
        cutover = datetime(2026, 9, 10, 4, tzinfo=timezone.utc)
        self.assertEqual(self.price("deepseek-v4-flash", before)["in"], 3.0)
        for name in ("deepseek-flash", "deepseek-v4.1-flash", "deepseek-v4-flash", "deepseek-v4-flash-vision-exp",
                     "deepseek-v4-flash-0731", "deepseek/deepseek-v4.1-flash"):
            with self.subTest(model=name):
                self.assertEqual(self.price(name, cutover),
                                 {"in": 1.0, "out": 4.0, "cache_read": 0.02, "cache_write": 0.0})

    def test_new_flash_peak_weekend_and_request_cost(self):
        for day, hour, expected in ((11, 1, 10.04), (11, 4, 5.02), (11, 6, 10.04), (11, 10, 5.02), (12, 1, 5.02)):
            with self.subTest(day=day, hour=hour):
                at = datetime(2026, 9, day, hour, tzinfo=timezone.utc)
                event = harness_event("assistant/message", int(at.timestamp() * 1000), 1, 1,
                                      {"inputTokens": 1_000_000, "outputTokens": 1_000_000,
                                       "cacheReadTokens": 1_000_000}, model="deepseek-flash")
                self.assertAlmostEqual(record_of(event, self.book)["cost_cny"], expected)

    def test_pro_remains_on_its_existing_prices_after_september_fourteenth(self):
        price = self.price("deepseek-v4-pro", datetime(2026, 9, 14, 6, tzinfo=timezone.utc))
        self.assertEqual((price["in"], price["out"], price["cache_read"]), (9.0, 27.0, 0.30))

    def test_recalculation_does_not_replace_mixed_time_cost(self):
        model = {"name": "deepseek/deepseek-v4-flash", "model_id": "deepseek/deepseek-v4-flash",
                 "in": 2_000_000, "out": 2_000_000, "cr": 0, "cw": 0, "reason": 0, "cost": 3.52}
        result = {"models": [model], "cost": 3.52}
        deepseek_harness.finish_range(result, self.book)
        self.assertEqual(model["cost"], 3.52)
        self.assertEqual(result["cost"], 3.52)


if __name__ == "__main__":
    unittest.main()
