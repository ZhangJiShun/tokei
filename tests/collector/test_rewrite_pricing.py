"""价格解析与计费：只用内置价格表，结果不随本机 pricing.json 变化。"""

import unittest

from rewrite_support import fixed_book


class PricingTests(unittest.TestCase):
    def setUp(self):
        self.book = fixed_book()

    def test_spellings_resolve_to_one_identity(self):
        for spelling in ("claude-sonnet-5-5", "Claude-Sonnet-5.5", "claude-sonnet-5-5[1m]"):
            self.assertEqual(self.book.identity(spelling), "anthropic/claude-sonnet-5.5", spelling)
        self.assertEqual(self.book.identity("gpt-6.1-terra"), "openai/gpt-6.1-terra")

    def test_unknown_model_keeps_raw_identity_but_has_fallback_price(self):
        self.assertEqual(self.book.identity("totally-unknown-x"), "totally-unknown-x")
        self.assertTrue(self.book.price("totally-unknown-x")["in"] > 0)

    def test_claude_cost_splits_cache_writes_by_duration(self):
        # Sonnet 5.5：写 5 分钟缓存 2.5、写 1 小时缓存 4.0（每百万）
        cost = self.book.claude_cost("claude-sonnet-5-5", 0, 0, 0, 2_000_000, cw5=1_000_000, cw1=1_000_000)
        self.assertAlmostEqual(cost, 6.5)

    def test_claude_long_prompt_tier(self):
        # Haiku 5.5：单次输入超过 10 万按 5 倍计
        self.assertAlmostEqual(self.book.claude_cost("claude-haiku-5-5", 1000, 0, 0, 0), 0.0001)
        self.assertAlmostEqual(self.book.claude_cost("claude-haiku-5-5", 200_000, 0, 0, 0), 0.1)

    def test_claude_fast_mode_and_web_search(self):
        normal = self.book.claude_cost("claude-fable-5-2", 1000, 1000, 0, 0)
        fast = self.book.claude_cost("claude-fable-5-2", 1000, 1000, 0, 0, fast=True)
        self.assertAlmostEqual(fast, normal * 2)
        with_search = self.book.claude_cost("claude-fable-5-2", 1000, 1000, 0, 0, web_searches=3)
        self.assertAlmostEqual(with_search - normal, 0.03)

    def test_codex_cost_and_long_context(self):
        # gpt-6.1-terra：输入 1、缓存 0.05、输出 5（每百万）；缓存部分包含在输入里
        self.assertAlmostEqual(self.book.codex_cost("gpt-6.1-terra", 35704, 13568, 151), 0.0235694)
        # 单次输入超过 27.2 万：输入翻倍
        self.assertAlmostEqual(self.book.codex_cost("gpt-6.1-terra", 300_000, 0, 0), 0.6)


if __name__ == "__main__":
    unittest.main()
