"""成本重算：日志不带成本的工具按当前价格表算，日志自带成本的原样保留。

旧脚本在输出前统一过一遍“重算成本”；新采集器是各工具自己出范围结果时算（gemini、hermes、grok 等的 format_range），
所以这里直接喂各工具的范围汇总，看成本和单价。
"""

import unittest

import codex_support  # noqa: F401  先把 tests/collector 放进导入路径
from collector.tools import _shared, claude, deepseek_harness, gemini, grok, hermes
from rewrite_support import fixed_book


def bucket_with(model, **tokens):
    bucket = _shared.new_bucket()
    _shared.add_usage(bucket, tokens.get("inp", 0), tokens.get("out", 0), tokens.get("cr", 0), tokens.get("cw", 0),
                      tokens.get("reason", 0), tokens.get("cost", 0.0), model)
    return bucket


class CostRecalculationTests(unittest.TestCase):
    def setUp(self):
        self.book = fixed_book()

    def test_gemini_thoughts_are_priced_as_output(self):
        usage = {"in": 130, "out": 20, "cached": 30, "thoughts": 40, "cost": 0.0}
        bucket = {**usage, "sessions": set(), "models": {"Gemini 3.5 Flash": dict(usage)}}

        result = gemini.format_range(bucket, self.book)

        price = self.book.price("Gemini 3.5 Flash")
        # 展示的输入是非缓存部分：130 - 30 = 100
        expected = (100 * price["in"] + 30 * price["cache_read"] + 60 * price["out"]) / 1_000_000
        self.assertGreater(expected, 0)
        self.assertAlmostEqual(result["models"][0]["cost"], expected, places=6)
        self.assertAlmostEqual(result["cost"], expected, places=6)

    def test_authoritative_tool_costs_are_preserved(self):
        """日志自己记了成本的工具：不按价格表重算。"""
        def tokens():
            return dict(inp=100, out=20, cr=30, cw=4, cost=42.0)

        def claude_bucket():
            return dict(bucket_with("claude-opus-5-5", **tokens()), sessions=set())
        shapes = {
            "claude": lambda: claude.format_range(claude_bucket(), self.book),
            "pi": lambda: _shared.token_range(bucket_with("gpt-5.5", **tokens()), self.book),
            "opencode": lambda: _shared.token_range(bucket_with("gpt-5.5", **tokens()), self.book),
            "openclaw": lambda: _shared.token_range(bucket_with("gpt-5.5", **tokens()), self.book),
            "hermes": lambda: hermes.format_range(dict(bucket_with("gpt-5.5", **tokens()), sessions=1, perf={}),
                                                   self.book),
        }
        for tool, build in shapes.items():
            with self.subTest(tool=tool):
                result = build()
                self.assertEqual(result["models"][0]["cost"], 42.0)
                self.assertEqual(result["cost"], 42.0)

    def test_hermes_missing_cost_uses_pricing_fallback(self):
        bucket = dict(bucket_with("Deepseek V4 Flash", inp=100, out=20, cr=30, cw=4, reason=5), sessions=1, perf={})

        result = hermes.format_range(bucket, self.book)

        price = self.book.price("Deepseek V4 Flash")
        expected = (100 * price["in"] + 25 * price["out"] + 30 * price["cache_read"] + 4 * price["cache_write"]) / 1e6
        self.assertGreater(expected, 0)
        self.assertAlmostEqual(result["models"][0]["cost"], expected, places=6)
        self.assertAlmostEqual(result["cost"], expected, places=6)

    def grok_bucket(self, model, **tokens):
        bucket = dict(bucket_with(model, **tokens), usage_sessions=set(), usage_calls=0, ctx_used=0, ctx_window=0,
                      latency_count=0, ttft_sum=0, response_sum=0, turns=0, tools=0, duration=0, errors=0,
                      cancellations=0)
        return bucket

    def test_grok_cached_and_reasoning_tokens_use_their_respective_prices(self):
        bucket = self.grok_bucket("Grok 4.5", inp=1_000_000, out=150_000, cr=1_000_000, reason=50_000)
        result = grok.format_range(bucket, self.book)
        # 输入 2 + 缓存读 0.3 + 输出 150k×6/1M + 思考 50k×6/1M
        self.assertAlmostEqual(result["models"][0]["cost"], 3.5, places=6)
        self.assertAlmostEqual(result["cost"], 3.5, places=6)

    def test_grok_preserves_request_level_tiered_cost(self):
        bucket = self.grok_bucket("Grok 4.6", inp=150_000, out=10_000, cr=50_000, cost=0.77)
        result = grok.format_range(bucket, self.book)
        self.assertEqual(result["models"][0]["cost"], 0.77)
        self.assertEqual(result["cost"], 0.77)

    def test_deepseek_harness_preserves_timestamp_aware_cost(self):
        model = {"name": "Deepseek V4 Pro", "in": 1_000_000, "out": 1_000_000, "cr": 1_000_000, "cw": 0, "reason": 0,
                 "cost": 5.324}
        result = deepseek_harness.finish_range({"models": [model], "cost": 5.324}, self.book)
        self.assertEqual(model["cost"], 5.324)
        self.assertEqual(result["cost"], 5.324)


if __name__ == "__main__":
    unittest.main()
