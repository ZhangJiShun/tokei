"""价格更新与价格变化后的重算：价目表怎么落盘、缓存里的历史记录怎么跟着新价走。

新采集器的缓存里只存 token 数，成本在每次读取时按当前价格现算，所以“价格变了要重算缓存”
变成“暖缓存按新价读出的成本对、token 不变、源文件不用重读”。
"""

import json
import os
import unittest
from unittest import mock

from codex_support import (ClaudeTestCase, CodexTestCase, claude, codex, compact, claude_assistant, read_json,
                           session_meta, token_count, turn_context, write_json)

from collector import pricing_update
from collector.core import price_data
from collector.core.models import token_model_rows
from collector.core.pricing import PriceBook
from rewrite_support import fixed_book

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def catalog_payload(prompt="0.000001"):
    return json.dumps({"data": [{
        "id": "test/model", "name": "Test Model", "canonical_slug": "test/model-2026", "owned_by": "test-owner",
        "pricing": {"prompt": prompt, "completion": "0.000002", "input_cache_read": "0.0000005",
                    "input_cache_write": "0.0000008"},
    }]}).encode()


class CatalogUpdateTests(ClaudeTestCase):
    """更新价目表只动价目表文件，不碰 token 缓存。"""

    def setUp(self):
        super().setUp()
        self.tokei = os.path.join(self.work, "tokei-home")
        os.makedirs(self.tokei)
        patcher = mock.patch.dict(os.environ, {"TOKEI_HOME": self.tokei})
        patcher.start()
        self.addCleanup(patcher.stop)
        self.pricing = os.path.join(self.tokei, "pricing.json")

    def seed(self, models):
        write_json(self.pricing, {"models": models})

    def warm_cache(self):
        self.write("p/s.jsonl", [claude_assistant("m1", self.now, "claude-opus-5-5", inp=1000, out=1000)])
        self.scan()
        cache = os.path.join(self.cache, "claude.json")
        with open(cache, "rb") as handle:
            return cache, handle.read()

    def test_unchanged_price_update_keeps_token_scan_cache(self):
        self.seed({"test/model": {"in": 1.0, "out": 2.0, "cache_read": 0.5, "cache_write": 0.8, "name": "Test Model",
                                  "canonical_slug": "test/model-2026", "owned_by": "test-owner"}})
        cache, before = self.warm_cache()

        pricing_update.update_catalog(fetch=lambda: catalog_payload())

        with open(cache, "rb") as handle:
            self.assertEqual(handle.read(), before)
        saved = read_json(self.pricing)["models"]["test/model"]
        self.assertEqual((saved["name"], saved["canonical_slug"], saved["owned_by"]),
                         ("Test Model", "test/model-2026", "test-owner"))
        self.assertEqual(saved["in"], 1.0)

    def test_changed_price_update_preserves_token_scan_cache(self):
        self.seed({"test/model": {"in": 1.0, "out": 2.0, "cache_read": 0.5, "cache_write": 0.8}})
        cache, before = self.warm_cache()

        pricing_update.update_catalog(fetch=lambda: catalog_payload("0.000003"))

        with open(cache, "rb") as handle:
            self.assertEqual(handle.read(), before, "价格变了也不丢 token 缓存")
        self.assertEqual(read_json(self.pricing)["models"]["test/model"]["in"], 3.0)

    def test_price_update_retains_removed_models_for_historical_logs(self):
        historical = {"in": 5.0, "out": 20.0, "cache_read": 0.5, "cache_write": 0.0}
        self.seed({"historical/model": historical})

        pricing_update.update_catalog(fetch=lambda: catalog_payload())

        saved = read_json(self.pricing)
        self.assertEqual((saved["_meta"]["active_count"], saved["_meta"]["retained_count"], saved["_meta"]["count"]),
                         (1, 1, 2))
        self.assertEqual(saved["models"]["historical/model"], {**historical, "retired": True})
        self.assertNotIn("retired", saved["models"]["test/model"])
        # 退役的模型旧日志还要能算出价
        book = PriceBook(catalog=saved, overrides={}, official={})
        self.assertEqual(book.price("historical/model")["in"], 5.0)

    def test_a_different_price_book_does_not_make_cached_logs_reparse(self):
        self.warm_cache()
        other = PriceBook(catalog={"models": {"anthropic/claude-opus-5.5": {"in": 9.0, "out": 9.0}}},
                          overrides={}, official={})
        with mock.patch.object(claude, "parse_file", side_effect=AssertionError("不该重读源文件")):
            result = claude.scan(other, self.ranges, cache_dir=self.cache, root=self.claude_root())
        self.assertGreater(result["ranges"]["all"]["cost"], 0)


class RepriceWarmCacheTests(ClaudeTestCase):
    def test_cached_claude_events_are_repriced_without_source_scan(self):
        line = claude_assistant("m1", self.now, "qwen3.8-max-0902", inp=1_000_000, out=1_000_000, cr=1_000_000,
                                cw=1_000_000, cw5=1_000_000, cw1=0)
        self.write("p/s.jsonl", [line])
        cold = self.scan()
        self.assertAlmostEqual(cold["cost"], 2.0 + 6.0 + 0.25 + 2.5)

        pricier = PriceBook(catalog={}, overrides={"models": {"qwen/qwen3.8-max": {"in": 4.0}}}, official={})
        with mock.patch.object(claude, "parse_file", side_effect=AssertionError("不该重读源文件")):
            warm = claude.scan(pricier, self.ranges, cache_dir=self.cache, root=self.claude_root())["ranges"]["all"]
        self.assertAlmostEqual(warm["cost"], 4.0 + 6.0 + 0.25 + 2.5)
        self.assertEqual([row["in"] for row in warm["models"]], [row["in"] for row in cold["models"]])

    def test_fable_52_fast_mode_costs_more_and_other_models_are_untouched(self):
        def row(message_id, model, speed):
            record = json.loads(claude_assistant(message_id, self.now, model, inp=10_000, out=10_000, cr=10_000,
                                                 cw=20_000, searches=1, cw5=10_000, cw1=10_000))
            record["message"]["usage"]["speed"] = speed
            return compact(record)

        self.write("p/fable.jsonl", [row("f-std", "claude-fable-5-2", "standard"),
                                     row("f-fast", "claude-fable-5-2", "fast")])
        self.write("p/opus.jsonl", [row("o-std", "claude-opus-5-5", "standard")])
        cold = self.scan()
        fable = self.models(cold)["Fable 5.2"]
        # 标准：0.742 + 一次联网搜索 0.01；快速模式整体 ×2 后再加搜索费
        self.assertAlmostEqual(fable["cost"], 0.752 + (0.742 * 2 + 0.01))
        self.assertEqual(fable["in"], 20_000)
        opus_before = self.models(cold)["Opus 5.5"]

        warm = self.scan()
        self.assertEqual(self.models(warm)["Fable 5.2"]["cost"], fable["cost"])
        self.assertEqual(self.models(warm)["Opus 5.5"], opus_before)

    def test_haiku_55_long_prompts_bill_the_whole_request_at_the_higher_tier(self):
        """提示（输入 + 缓存读 + 缓存写）超过 100K 时，这次请求整体按 5 倍计。"""
        book = fixed_book()
        at_limit = book.claude_cost("claude-haiku-5-5", 0, 1_000_000, 100_000, 0)
        self.assertAlmostEqual(at_limit, 0.5 + 0.001)
        over = book.claude_cost("claude-haiku-5-5", 0, 1_000_000, 100_001, 0)
        self.assertAlmostEqual(over, (0.5 + 100_001 * 0.01 / 1e6) * 5)
        self.assertAlmostEqual(book.claude_cost("claude-opus-5-5", 0, 1_000_000, 500_000, 0), 20.0 + 0.1)

    def test_cached_haiku_events_are_billed_at_the_tier_on_every_read(self):
        """分档按现行规则读时现算：缓存里存的是 token，不是旧成本。"""
        self.write("p/s.jsonl", [claude_assistant("m1", self.now, "claude-haiku-5-5", out=1_000_000, cr=100_001)])
        expected = (0.5 + 100_001 * 0.01 / 1e6) * 5
        self.assertAlmostEqual(self.scan()["cost"], expected)
        self.assertAlmostEqual(self.scan()["cost"], expected)
        self.assertTrue(fixed_book().has_long_prompt_tier("claude-haiku-5-5"))
        self.assertFalse(fixed_book().has_long_prompt_tier("claude-opus-5-5"))


class CodexPricingTests(CodexTestCase):
    def rollout(self, name, model, steps):
        lines = [session_meta(name), turn_context("2026-12-15T01:00:00Z", model)]
        total = [0, 0, 0, 0]
        for index, last in enumerate(steps):
            total = [a + b for a, b in zip(total, last)]
            lines.append(token_count(f"2026-12-15T0{index + 1}:30:00Z", total, last))
        return self.put("rollout-" + name + ".jsonl", *lines)

    def test_cached_codex_events_are_repriced_without_source_scan(self):
        self.rollout("a", "gpt-5.6-sol", [(100_000, 50_000, 20_000, 5_000)])
        cold = self.total()
        expected = self.book.codex_cost("openai/gpt-5.6-sol", 100_000, 50_000, 20_000)
        self.assertAlmostEqual(cold["cost"], expected)

        doubled = PriceBook(catalog={}, overrides={"models": {
            "openai/gpt-5.6-sol": {"in": 10.0, "out": 60.0, "cache_read": 1.0}}}, official={})
        with mock.patch.object(codex, "parse_file", side_effect=AssertionError("不该重读源文件")):
            warm = codex.scan(doubled, self.ranges, cache_dir=self.cache)["ranges"]["all"]
        self.assertAlmostEqual(warm["cost"], expected * 2)
        self.assertEqual(self.rows(warm)["openai/gpt-5.6-sol"]["in"], self.rows(cold)["openai/gpt-5.6-sol"]["in"])

    def test_uniform_codex_price_change_scales_cost_and_keeps_tokens(self):
        self.rollout("a", "gpt-5.6-sol", [(100, 10, 20, 5)])
        cold = self.total()
        tripled = PriceBook(catalog={}, overrides={"models": {
            "openai/gpt-5.6-sol": {"in": 15.0, "out": 90.0, "cache_read": 1.5}}}, official={})
        with mock.patch.object(codex, "parse_file", side_effect=AssertionError("不该重读源文件")):
            warm = codex.scan(tripled, self.ranges, cache_dir=self.cache)["ranges"]["all"]
        self.assertAlmostEqual(warm["cost"], cold["cost"] * 3)
        for field in ("in", "cached", "out"):
            self.assertEqual(warm[field], cold[field])

    def test_new_terra_price_reprices_warm_events_without_changing_tokens(self):
        # 两次请求跨过长上下文门槛；缓存预热后原 rollout 不再被读取
        self.rollout("a", "gpt-6.1-terra", [(100_000, 80_000, 10_000, 4_000), (400_000, 300_000, 10_000, 3_000)])
        before_price = PriceBook(catalog={}, overrides={"models": {
            "openai/gpt-6.1-terra": {"in": 2.0, "out": 12.0, "cache_read": 0.2, "cache_write": 2.5}}}, official={})
        old = codex.scan(before_price, self.ranges, cache_dir=self.cache)["ranges"]["all"]
        with mock.patch.object(codex, "parse_file", side_effect=AssertionError("不该重读源文件")):
            new = codex.scan(self.book, self.ranges, cache_dir=self.cache)["ranges"]["all"]
        # 第一次：(20k×1 + 80k×0.05 + 10k×5)/1e6 = 0.074；第二次超过 27.2 万：(100k×2 + 300k×0.1 + 10k×7.5)/1e6 = 0.305
        self.assertAlmostEqual(new["cost"], 0.379)
        self.assertNotAlmostEqual(old["cost"], new["cost"])
        for field in ("in", "cached", "out", "reason"):
            self.assertEqual(new[field], old[field], field)
        self.assertEqual(new["hours"], old["hours"])

    def test_codex_model_rows_show_the_price_their_cost_used(self):
        """卡片上的单价必须就是算成本用的那个价：没有公开价的按 gpt-5.5 估算，要标出参照。"""
        book = self.book
        rows = {row["name"]: row for row in token_model_rows({
            "gpt-6.1-sol": {"in": 1_000_000, "cost": 2.0},
            "codex-auto-review": {"in": 1_000_000, "cost": 5.0},
        }, book, price_model=book.codex_price_model)}

        sol = rows["GPT-6.1 Sol"]
        self.assertEqual((sol["pin"], sol["pout"], sol["pcr"]), (2.0, 10.0, 0.1))
        self.assertIsNone(sol["pref"], "官方价就是它自己的价")
        # 10 万 token：避开超过 27.2 万输入时的长上下文加价
        self.assertAlmostEqual(book.codex_cost("gpt-6.1-sol", 100_000, 0, 0), 0.2)

        review = rows["Codex Auto Review"]
        self.assertEqual((review["pin"], review["pout"]), (5.0, 30.0))
        self.assertEqual(review["pref"], "GPT-5.5")
        self.assertAlmostEqual(book.codex_cost("codex-auto-review", 100_000, 0, 0), review["pin"] / 10)

    def test_terra_61_uses_its_official_price_with_old_or_missing_catalogs(self):
        """新装的和用户价格文件里留着旧价的，都要认出 Terra 6.1。"""
        official = {"in": 1.0, "out": 5.0, "cache_read": 0.05, "cache_write": 1.25}
        stale_user = {"models": {"openai/gpt-6.1-sol": {"in": 2.0, "out": 10.0, "cache_read": 0.1}}}
        for catalog in ({}, {"models": {"openai/gpt-6.1-terra": {"in": 2.0, "out": 12.0, "cache_read": 0.2,
                                                                  "cache_write": 2.5}}}):
            book = PriceBook(catalog=catalog, overrides=stale_user, official={})
            for model in ("gpt-6.1-terra", "openai/gpt-6.1-terra", "GPT-6.1 Terra"):
                with self.subTest(catalog=bool(catalog), model=model):
                    self.assertEqual(book.pricing_id(model), "openai/gpt-6.1-terra")
                    self.assertEqual(book.identity(model), "openai/gpt-6.1-terra")
                    self.assertEqual({k: book.price(model)[k] for k in official}, official)
                    row = token_model_rows({model: {"in": 100_000, "cost": 0.1}}, book,
                                           price_model=book.codex_price_model)[0]
                    self.assertEqual(row["name"], "GPT-6.1 Terra")
                    self.assertEqual((row["pin"], row["pout"], row["pcr"]), (1.0, 5.0, 0.05))
                    self.assertIsNone(row["pref"])

    def test_terra_61_costs_include_cached_input_and_long_context_boundary(self):
        # 官方标准价（每百万美元，2026-10-27 核对）：≤272K 为 1 / 5 / 0.05；>272K 为 2 / 7.5 / 0.10。推理 token 已含在输出里。
        for inp, cached, out, expected in ((100_000, 0, 0, 0.1), (100_000, 80_000, 10_000, 0.074),
                                           (272_000, 200_000, 10_000, 0.132),
                                           (272_001, 200_000, 10_000, 0.239002), (400_000, 300_000, 10_000, 0.305)):
            with self.subTest(inp=inp, cached=cached, out=out):
                self.assertAlmostEqual(self.book.codex_cost("gpt-6.1-terra", inp, cached, out), expected)


class ResolutionTests(unittest.TestCase):
    def test_shipped_official_overrides_match_runtime_baseline(self):
        with open(os.path.join(ROOT, "pricing_overrides.json"), encoding="utf-8") as handle:
            shipped = json.load(handle)
        for model, price in price_data.BUILTIN_PRICE_FIXES.items():
            self.assertEqual(shipped["models"][model], price, model)
        for alias, model in price_data.EXTRA_ALIASES.items():
            self.assertEqual(shipped["aliases"][alias], model, alias)

    def test_unlisted_models_use_the_previous_version_of_their_line(self):
        """价目表里没有的沿用同一版本线上一个版本的价：先找同档位，再找基础款。"""
        catalog = {"models": {
            "minimax/minimax-m3": {"in": 0.3, "out": 1.2},
            "minimax/minimax-m2.7": {"in": 0.3, "out": 1.2},
            "minimax/minimax-01": {"in": 0.2, "out": 1.1},
            "openai/gpt-6-sol": {"in": 2.0, "out": 10.0},
            "openai/gpt-6.1-sol": {"in": 2.0, "out": 10.0},
            "openai/gpt-6-astra": {"in": 10.0, "out": 50.0},
            "deepseek/deepseek-v4-pro": {"in": 0.9, "out": 1.9},
            "deepseek/deepseek-v4.1-flash": {"in": 0.3, "out": 1.2},
            "tencent/hy4-preview": {"in": 0.834, "out": 2.501},
            "vendor-a/twin-2": {"in": 1.0, "out": 1.0},
            "vendor-b/twin-2": {"in": 2.0, "out": 2.0},
        }}
        book = PriceBook(catalog=catalog, overrides={}, official={})
        cases = {
            "MiniMax-M3.1-Flash-Preview": "minimax/minimax-m3",      # 没有 flash 档，退到基础款
            "gpt-6.2-sol": "openai/gpt-6.1-sol",                    # 同档位里最近的上一版
            "deepseek-v4.2-flash": "deepseek/deepseek-v4.1-flash",  # 不再被家族兜底按 pro 算
            "Hy4-dev": "tencent/hy4-preview",                       # 同版本只有 preview 也认
            "twin-3": None,                                         # 两家都有，说不清是谁
            "codex-auto-review": None,                              # 没有版本号，不猜
        }
        for model, expected in cases.items():
            with self.subTest(model=model):
                self.assertEqual(book.pricing_id(model), expected)

        rows = token_model_rows({"MiniMax-M3.1-Flash-Preview": {"in": 1000, "cost": 0.1}}, book)
        self.assertEqual((rows[0]["pin"], rows[0]["pout"]), (0.3, 1.2))
        self.assertEqual(rows[0]["pref"], "MiniMax M3", "借来的单价要标出参照")

    def test_new_claude_generation_does_not_borrow_previous_generation_price(self):
        """目录里还没有时，Haiku 5.5 用内置官方价，不会按 Haiku 4.5 计成 10 倍。"""
        book = fixed_book()
        for model in ("claude-haiku-5-5", "claude-haiku-5-5-20261007"):
            with self.subTest(model=model):
                self.assertEqual(book.resolve(model), "anthropic/claude-haiku-5.5")
        price = book.price("claude-haiku-5-5")
        self.assertEqual((price["in"], price["out"], price["cache_read"], price["cache_write"], price["write1h"]),
                         (0.1, 0.5, 0.01, 0.125, 0.2))
        self.assertEqual(book.resolve("claude-opus-5-5"), "anthropic/claude-opus-5.5")
        self.assertEqual(book.price("claude-opus-5-5")["in"], 4.0)
        for model in ("claude-fable-5-2", "claude-fable-5-2-20261109"):
            with self.subTest(model=model):
                self.assertEqual(book.resolve(model), "anthropic/claude-fable-5.2")
                price = book.price(model)
                self.assertEqual((price["in"], price["out"], price["cache_read"], price["cache_write"],
                                  price["write1h"]), (8.0, 40.0, 0.20, 10.0, 16.0))

    def test_current_official_and_snapshot_prices_resolve_exactly(self):
        with open(os.path.join(ROOT, "pricing_overrides.json"), encoding="utf-8") as handle:
            shipped = json.load(handle)
        book = PriceBook(catalog={}, overrides=shipped, official={})
        self.assertEqual(book.resolve("gpt-5.6"), "openai/gpt-5.6-sol")
        price = book.price("gpt-5.6")
        self.assertEqual({k: price[k] for k in ("in", "out", "cache_read", "cache_write")},
                         {"in": 5.0, "out": 30.0, "cache_read": 0.5, "cache_write": 6.25})
        for model, expected in (("qwen3.8-max-0902", "qwen/qwen3.8-max"), ("Qwen3.8-Max-0902", "qwen/qwen3.8-max"),
                                ("qwen3.8-max-2026-09-02", "qwen/qwen3.8-max"), ("qwen3.8:27b", "qwen/qwen3.8-27b")):
            self.assertEqual(book.resolve(model), expected, model)

    def test_confirmed_aliases_replace_stale_generated_aliases(self):
        book = PriceBook(catalog={}, official={}, overrides={
            "models": {"openai/gpt-5.6-sol": {"in": 9.0}},
            "aliases": {"qwen3.8:27b": "qwen/qwen3.8:27b"}})
        self.assertEqual(book.overrides["openai/gpt-5.6-sol"]["in"], 9.0)
        self.assertEqual(book.aliases["qwen3.8:27b"], "qwen/qwen3.8-27b")


if __name__ == "__main__":
    unittest.main()
