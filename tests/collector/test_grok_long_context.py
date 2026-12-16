"""xAI 官方：提示 token 达到 20 万时，整次请求的输入、缓存读、输出都按 2 倍计价。

依据 https://docs.grok.com/developers/pricing（docs.x.ai 会跳转到这里）的 Text API Pricing 表：
grok-4.7 / 4.6 / 4.5 / 4.3 与 grok-4.20 的三个 0309 变体都有「≥ 200k」一行，价格恰为 < 200k 的 2 倍。
"""

import unittest

from collector.core.pricing import PriceBook
from collector.tools import grok, openclaw, opencode, pi

# 官方表里 < 200k 的价格（美元 / 百万 token）：输入、缓存读、输出
OFFICIAL = {
    "grok-4.7": (2.0, 0.5, 6.0),
    "grok-4.6": (2.0, 0.5, 6.0),
    "grok-4.5": (2.0, 0.3, 6.0),
    "grok-4.3": (1.25, 0.2, 2.5),
    "grok-4.20-0309-reasoning": (1.25, 0.2, 2.5),
    "grok-4.20-0309-non-reasoning": (1.25, 0.2, 2.5),
    "grok-4.20-multi-agent-0309": (1.25, 0.2, 2.5),
}


def official_book():
    catalog = {"x-ai/" + name: {"in": i, "out": o, "cache_read": c, "cache_write": 0.0}
               for name, (i, c, o) in OFFICIAL.items()}
    return PriceBook(catalog={"models": catalog}, overrides={}, official={})


def cost(book, model, prompt, out=10_000):
    return grok.record_cost({"in": prompt - 50_000, "cr": 50_000, "out": out, "reason": 0}, model, book)


class GrokLongContextTests(unittest.TestCase):
    def test_every_model_with_an_official_surcharge_doubles_at_200k(self):
        book = official_book()
        for model, (inp, cache, out) in OFFICIAL.items():
            with self.subTest(model=model):
                below = (149_999 * inp + 50_000 * cache + 10_000 * out) / 1e6
                at = (150_000 * inp + 50_000 * cache + 10_000 * out) / 1e6
                self.assertAlmostEqual(cost(book, model, 199_999), below, places=8)
                self.assertAlmostEqual(cost(book, model, 200_000), at * 2, places=8)

    def test_models_without_an_official_surcharge_are_not_doubled(self):
        catalog = {"x-ai/grok-build-0.1": {"in": 1.0, "out": 2.0, "cache_read": 0.2, "cache_write": 0.0}}
        book = PriceBook(catalog={"models": catalog}, overrides={}, official={})
        expected = (150_000 * 1.0 + 50_000 * 0.2 + 10_000 * 2.0) / 1e6
        self.assertAlmostEqual(grok.record_cost({"in": 150_000, "cr": 50_000, "out": 10_000}, "grok-build-0.1", book),
                               expected, places=8)

    def test_logged_cost_and_multi_call_records_stay_as_recorded(self):
        book = official_book()
        ticks = {"in": 400_000, "out": 1, "cost_usd_ticks": 10_000_000_000}
        self.assertEqual(grok.record_cost(ticks, "grok-4.7", book), 1.0)
        two_calls = {"in": 300_000, "out": 0, "calls": 2}
        self.assertAlmostEqual(grok.record_cost(two_calls, "grok-4.7", book), 0.6, places=8)

    def test_other_per_request_tools_apply_the_same_rule(self):
        book = official_book()
        for prompt, factor in ((199_999, 1), (200_000, 2)):
            base = ((prompt - 50_000) * 2.0 + 50_000 * 0.5 + 10_000 * 6.0) / 1e6 * factor
            with self.subTest(prompt=prompt):
                usage = {"input": prompt - 50_000, "output": 10_000, "cacheRead": 50_000}
                self.assertAlmostEqual(pi.usage_cost(usage, "grok-4.7", book), base, places=8)
                message = {"role": "assistant", "modelID": "grok-4.7", "time": {"created": 1_765_000_000_000},
                           "tokens": {"input": prompt - 50_000, "output": 10_000, "cache": {"read": 50_000}}}
                self.assertAlmostEqual(opencode.message_usage(message, book)["cost"], base, places=8)
                event = {"timestamp": "2026-12-15T10:00:00Z", "message": {
                    "role": "assistant", "model": "grok-4.7",
                    "usage": {"input": prompt - 50_000, "output": 10_000, "cacheRead": 50_000}}}
                self.assertAlmostEqual(openclaw.usage_record(event, book)["cost"], base, places=8)


if __name__ == "__main__":
    unittest.main()
