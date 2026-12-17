"""模型名：各种写法认成同一个型号、显示名、同型号不同写法的合并、认不出的保持原样。"""

import json
import os
import unittest
from copy import deepcopy

import codex_support  # noqa: F401  先把 tests/collector 放进导入路径
from collector.core.models import display_name, token_model_rows
from collector.core.pricing import PriceBook
from rewrite_support import fixed_book


def shipped_book():
    """随安装包带的价目表（OpenRouter 目录快照），用来验证“目录里有、写法不同”的认名。"""
    path = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "pricing.json")
    with open(path, encoding="utf-8") as handle:
        return PriceBook(catalog=json.load(handle), overrides={}, official={})


def book_with(catalog=None):
    return PriceBook(catalog={"models": catalog or {}}, overrides={}, official={})


class ModelNameTests(unittest.TestCase):
    def test_gpt6_names_and_offline_prices(self):
        prices = {"astra": (10, 50, 1, 12.5), "sol": (2, 10, 0.2, 2.5), "luna": (0.1, 0.5, 0.01, 0.125)}
        book = book_with()
        for variant, expected in prices.items():
            for prefix in ("", "openai/"):
                with self.subTest(variant=variant, prefix=prefix):
                    model = f"{prefix}gpt-6-{variant}"
                    self.assertEqual(display_name(model), f"GPT-6 {variant.title()}")
                    self.assertEqual(book.identity(model), f"openai/gpt-6-{variant}")
                    price = book.price(model)
                    self.assertEqual(tuple(price[k] for k in ("in", "out", "cache_read", "cache_write")), expected)
                    self.assertAlmostEqual(book.codex_cost(model, 200_000, 100_000, 10_000),
                                           expected[0] * 0.1 + expected[2] * 0.1 + expected[1] * 0.01)
                    self.assertAlmostEqual(book.codex_cost(model, 400_000, 300_000, 10_000),
                                           expected[0] * 0.2 + expected[2] * 0.6 + expected[1] * 0.015)
        self.assertEqual(display_name("openai/gpt-6-astra-pro"), "GPT-6 Astra Pro")

    def test_alias_buckets_merge_without_changing_usage_or_cost(self):
        models = {
            "gpt-6-astra": {"in": 100, "out": 10, "cr": 900, "cw": 2, "reason": 4, "cost": 6.2},
            "openai/gpt-6-astra": {"in": 200, "out": 20, "cr": 1800, "cw": 3, "reason": 8, "cost": 206.1},
            "openai/gpt-6-astra-20260903": {"in": 30, "out": 3, "cost": 1.5},
            "codex-auto-review": {"in": 4000, "out": 40, "cost": 16.9},
        }
        original = deepcopy(models)
        catalog = {"openai/gpt-6-astra": {"canonical_slug": "openai/gpt-6-astra-20260903",
                                          "in": 10, "out": 50, "cache_read": 1, "cache_write": 12.5}}
        rows = token_model_rows(models, book_with(catalog))
        self.assertEqual(len(rows), 2)
        self.assertEqual(len({row["model_id"] for row in rows}), len(rows))
        merged = next(row for row in rows if row["model_id"] == "openai/gpt-6-astra")
        for field in ("in", "out", "cr", "cw", "reason", "cost"):
            self.assertAlmostEqual(merged[field], sum(v.get(field, 0) for k, v in models.items()
                                                      if k != "codex-auto-review"))
            self.assertAlmostEqual(sum(row[field] for row in rows), sum(v.get(field, 0) for v in models.values()))
        self.assertEqual(rows[0]["model_id"], "openai/gpt-6-astra", "按成本从高到低")
        self.assertEqual(models, original)

    def test_gpt_variants_keep_distinct_display_names(self):
        self.assertEqual(display_name("openai/gpt-5.6-sol"), "GPT-5.6 Sol")
        self.assertEqual(display_name("openai/gpt-5.6-luna"), "GPT-5.6 Luna")
        self.assertEqual(display_name("openai/gpt-5.6-terra-pro"), "GPT-5.6 Terra Pro")

    def test_existing_gpt_names_remain_compact(self):
        self.assertEqual(display_name("openai/gpt-5.5"), "GPT-5.5")
        self.assertEqual(display_name("openai/gpt-5-mini"), "GPT-5 Mini")

    def test_formatted_variants_have_unique_row_ids(self):
        models = {"openai/gpt-5.6-sol": {"in": 100, "out": 10}, "openai/gpt-5.6-luna": {"in": 20, "out": 2}}
        formatted = token_model_rows(models, fixed_book())
        names = [model["name"] for model in formatted]
        self.assertEqual(names, ["GPT-5.6 Sol", "GPT-5.6 Luna"])
        self.assertEqual([model["model_id"] for model in formatted], ["openai/gpt-5.6-sol", "openai/gpt-5.6-luna"])
        self.assertEqual(len(names), len(set(names)))

    def test_catalog_canonical_slug_resolves_without_family_guessing(self):
        book = book_with({"provider/model": {"canonical_slug": "provider/model-2026", "in": 1.0, "out": 2.0}})
        model_id = book.identity("provider/model-2026")
        self.assertEqual(model_id, "provider/model")
        self.assertEqual(book.pricing_id(model_id), "provider/model")

    def test_gateway_prefixed_muse_models_resolve_to_meta_pricing(self):
        book = shipped_book()
        self.assertEqual(book.normalize("muse-spark-1.3-contributor"), "meta/muse-spark-1.3-contributor")
        self.assertEqual(book.normalize("vercel/meta/muse-spark-1.3-contributor"), "meta/muse-spark-1.3-contributor")
        self.assertEqual(book.pricing_id("vercel/meta/muse-spark-1.3-contributor"), "meta/muse-spark-1.3-contributor")

    def test_unknown_model_identity_is_preserved(self):
        book = book_with()
        model = "private-provider/model-variant"
        self.assertEqual(book.identity(model), model)
        self.assertIsNone(book.pricing_id(model))


class ClaudeModelNameTests(unittest.TestCase):
    """Claude 的型号写法有好几种：Claude Code 写 claude-opus-5-5，价格表与数据面板用
    anthropic/claude-opus-5.5，API 还会给 -20260921 日期快照或 -latest。"""

    def test_every_spelling_shows_the_version(self):
        cases = {
            "claude-opus-5-5": "Opus 5.5",
            "claude-opus-5.5": "Opus 5.5",
            "anthropic/claude-opus-5.5": "Opus 5.5",
            "claude-opus-5-5-20260921": "Opus 5.5",
            "claude-opus-5": "Opus 5",
            "claude-sonnet-5": "Sonnet 5",
            "claude-fable-5-1": "Fable 5.1",
            "anthropic/claude-fable-5.1": "Fable 5.1",
            "claude-sonnet-4-5-20250929": "Sonnet 4.5",
            "claude-3-5-sonnet-20240620": "Sonnet 3.5",
            "claude-3-opus-20240229": "Opus 3",
        }
        for model, expected in cases.items():
            with self.subTest(model=model):
                self.assertEqual(display_name(model), expected)

    def test_sonnet_5_5_is_its_own_model_at_the_official_price(self):
        """目录里还没有 Sonnet 5.5 时，靠内置价认出它，而不是按 sonnet 家族兜底成 Sonnet 5。"""
        book = book_with()
        for model in ("claude-sonnet-5-5", "claude-sonnet-5.5", "claude-sonnet-5-5-20260915"):
            with self.subTest(model=model):
                self.assertEqual(book.pricing_id(model), "anthropic/claude-sonnet-5.5")
                self.assertEqual(display_name(model), "Sonnet 5.5")
        price = book.price("claude-sonnet-5-5")
        self.assertEqual((price["in"], price["out"], price["cache_read"], price["cache_write"]), (2.0, 10.0, 0.1, 2.5))
        self.assertEqual(price["write1h"], 4.0)

    def test_dated_snapshots_and_latest_price_as_their_base_model(self):
        """以前日期后缀被当成版本号，最后按家族兜底：Opus 5.5 被算成 Opus 4.8（贵 25%），Sonnet 4.5 被算成 Sonnet 5。"""
        book = shipped_book()
        cases = {
            "claude-opus-5-5-20260921": "anthropic/claude-opus-5.5",
            "claude-opus-5-5-latest": "anthropic/claude-opus-5.5",
            "claude-sonnet-4-5-20250929": "anthropic/claude-sonnet-4.5",
            "claude-haiku-4-5-20251001": "anthropic/claude-haiku-4.5",
            "claude-opus-5-5": "anthropic/claude-opus-5.5",
        }
        for model, expected in cases.items():
            with self.subTest(model=model):
                self.assertEqual(book.pricing_id(model), expected)
                self.assertEqual(book.price(model), book.price(expected))


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
