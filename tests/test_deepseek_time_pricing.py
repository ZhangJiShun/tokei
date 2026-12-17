"""DeepSeek 官方价按调用时刻分峰谷与新旧价（新采集器 collector.core.deepseek_price / collector.tools.deepseek_harness）。"""

import os, sys, unittest
import datetime as dt
_HERE = os.path.dirname(os.path.abspath(__file__))
for _path in (os.path.join(_HERE, "collector"), os.path.dirname(_HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)

from collector.core.deepseek_price import official_price  # noqa: E402
from collector.core.pricing import PriceBook  # noqa: E402
from collector.tools import deepseek_harness  # noqa: E402
from rewrite_support import fixed_book  # noqa: E402
from test_deepseek_harness import harness_event, record_of  # noqa: E402
MILLION = 1_000_000
def utc(month, day, hour, minute=0):
    return dt.datetime(2026, month, day, hour, minute, tzinfo=dt.timezone.utc)
def million_token_event(when, model):
    """输入、输出（可选缓存读）各一百万 token 的一次调用，发生在 when。"""
    return harness_event("assistant/message", int(when.timestamp() * 1000), 1, 1,
                         {"inputTokens": MILLION, "outputTokens": MILLION}, model=model)
class DeepSeekScheduledPriceTests(unittest.TestCase):
    def setUp(self):
        self.book = fixed_book()
    def price(self, model, at):
        return official_price(model, at, self.book)
    def test_flash_switches_between_peak_and_off_peak_on_beijing_clock(self):
        # 北京时间 = UTC + 8：高峰 09:00-18:00，即 UTC 01:00-10:00
        cases = [((0, 59), 1.5), ((1, 0), 3.0), ((4, 0), 1.5), ((6, 0), 3.0), ((10, 0), 1.5)]
        for (hour, minute), expected in cases:
            with self.subTest(utc_hour=hour, minute=minute):
                self.assertEqual(self.price("deepseek-v4-flash", utc(8, 19, hour, minute))["in"], expected)
    def test_pro_follows_the_same_clock_at_its_own_rates(self):
        price = self.price("DeepSeek-V4-Pro-0813", utc(8, 19, 1))
        self.assertEqual([price[key] for key in ("in", "out", "cache_read")], [9.0, 27.0, 0.30])
    def test_august_price_change_starts_at_beijing_midnight_and_history_keeps_the_old_rate(self):
        flash = lambda day, hour, minute=0: self.price("deepseek-v4-flash", utc(8, day, hour, minute))
        old, new = flash(16, 15, 59), flash(16, 16)
        self.assertEqual([old[key] for key in ("in", "out", "cache_read")], [1.0, 2.0, 0.02])
        self.assertEqual([new[key] for key in ("in", "out", "cache_read")], [1.5, 4.5, 0.05])
        self.assertEqual(flash(17, 1)["in"], 3.0)
    def test_weekend_is_always_off_peak(self):
        self.assertEqual(1.5, self.price("deepseek-v4-flash", utc(8, 22, 1))["in"])
    def test_other_providers_route_keeps_the_catalog_price(self):
        event = million_token_event(utc(8, 19, 1), "deepseek-v4-flash")
        event["data"]["message"]["source"].update(provider="openrouter")
        catalog = {"models": {"deepseek/deepseek-v4-flash": {"in": 0.1, "out": 0.2, "cache_read": 0.01, "cache_write": 0.0}}}
        book = PriceBook(catalog=catalog, overrides={}, official={})
        self.assertAlmostEqual(0.3, record_of(event, book)["cost"])
    def test_harness_event_is_priced_at_the_moment_it_happened(self):
        event = million_token_event(utc(8, 19, 1), "deepseek-v4-flash")
        record = record_of(event, self.book)
        self.assertEqual(0, record["cost"])
        self.assertAlmostEqual(12.0, record["cost_cny"])
        # 事件没有时刻就不算，不能悄悄拿今天的价格
        del event["time"]
        self.assertIsNone(record_of(event, self.book))
    def test_september_cut_over_reprices_every_flash_alias_but_not_earlier_calls(self):
        last_old, first_new = utc(9, 10, 3, 59), utc(9, 10, 4)
        self.assertEqual(3.0, self.price("deepseek-v4-flash", last_old.replace(second=59))["in"])
        aliases = ("deepseek-flash", "deepseek-v4.1-flash", "deepseek-v4-flash", "deepseek-v4-flash-vision-exp",
                   "deepseek-v4-flash-0731", "deepseek/deepseek-v4.1-flash")
        for alias in aliases:
            with self.subTest(model=alias):
                self.assertEqual(self.price(alias, first_new),
                                 {"in": 1.0, "out": 4.0, "cache_read": 0.02, "cache_write": 0.0})
    def test_new_flash_schedule_prices_a_whole_request_in_yuan(self):
        cases = [(11, 1, 10.04), (11, 4, 5.02), (11, 6, 10.04), (11, 10, 5.02), (12, 1, 5.02)]
        for day, hour, yuan in cases:
            with self.subTest(sept_day=day, utc_hour=hour):
                event = million_token_event(utc(9, day, hour), "deepseek-flash")
                event["data"]["usage"] = {"inputTokens": MILLION, "outputTokens": MILLION, "cacheReadTokens": MILLION}
                self.assertAlmostEqual(yuan, record_of(event, self.book)["cost_cny"])
    def test_pro_keeps_its_prices_past_the_fourteenth_of_september(self):
        price = self.price("deepseek-v4-pro", utc(9, 14, 6))
        self.assertEqual([price[key] for key in ("in", "out", "cache_read")], [9.0, 27.0, 0.30])
    def test_repricing_leaves_a_cost_that_already_mixes_peak_and_off_peak(self):
        model = {"name": "deepseek/deepseek-v4-flash", "model_id": "deepseek/deepseek-v4-flash",
                 "in": 2 * MILLION, "out": 2 * MILLION, "cr": 0, "cw": 0, "reason": 0, "cost": 3.52}
        summary = {"models": [model], "cost": 3.52}
        deepseek_harness.finish_range(summary, self.book)
        self.assertEqual((model["cost"], summary["cost"]), (3.52, 3.52))
