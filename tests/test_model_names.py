"""模型名：各种写法认成同一个型号、显示名、同型号不同写法的合并、认不出的保持原样。"""

import copy
import json
import os
import unittest

import codex_support  # noqa: F401  先把 tests/collector 放进导入路径
from collector.core.models import display_name, token_model_rows
from collector.core.pricing import PriceBook
from rewrite_support import fixed_book

PRICE_KEYS = ("in", "out", "cache_read", "cache_write")


def shipped_book():
    """随安装包带的价目表（OpenRouter 目录快照），用来验证“目录里有、写法不同”的认名。"""
    repo = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    with open(os.path.join(repo, "pricing.json"), encoding="utf-8") as handle:
        return PriceBook(catalog=json.load(handle), overrides={}, official={})


def book_with(catalog=None):
    return PriceBook(catalog={"models": dict(catalog or {})}, overrides={}, official={})


def column(rows, field):
    return sum(row[field] for row in rows)


class Gpt6AndAliasTests(unittest.TestCase):
    GPT6_PRICES = {"astra": (10, 50, 1, 12.5), "sol": (2, 10, 0.2, 2.5), "luna": (0.1, 0.5, 0.01, 0.125)}

    def test_gpt6_display_names_identities_and_builtin_prices(self):
        book = book_with()
        for variant, (rate_in, rate_out, rate_cache, rate_write) in self.GPT6_PRICES.items():
            for model in (f"gpt-6-{variant}", f"openai/gpt-6-{variant}"):
                with self.subTest(model=model):
                    self.assertEqual(display_name(model), "GPT-6 " + variant.title())
                    self.assertEqual(book.identity(model), f"openai/gpt-6-{variant}")
                    price = book.price(model)
                    self.assertEqual([price[k] for k in PRICE_KEYS], [rate_in, rate_out, rate_cache, rate_write])
                    small = book.codex_cost(model, 200_000, 100_000, 10_000)
                    large = book.codex_cost(model, 400_000, 300_000, 10_000)
                    self.assertAlmostEqual(small, rate_in * 0.1 + rate_cache * 0.1 + rate_out * 0.01)
                    self.assertAlmostEqual(large, rate_in * 0.2 + rate_cache * 0.6 + rate_out * 0.015)
        self.assertEqual(display_name("openai/gpt-6-astra-pro"), "GPT-6 Astra Pro")

    def test_alias_rows_merge_with_usage_and_cost_conserved(self):
        raw = {
            "codex-auto-review": {"cost": 16.9, "in": 4000, "out": 40},
            "gpt-6-astra": {"cost": 6.2, "in": 100, "out": 10, "cr": 900, "cw": 2, "reason": 4},
            "openai/gpt-6-astra": {"cost": 206.1, "in": 200, "out": 20, "cr": 1800, "cw": 3, "reason": 8},
            "openai/gpt-6-astra-20260903": {"cost": 1.5, "in": 30, "out": 3},
        }
        untouched = copy.deepcopy(raw)
        book = book_with({"openai/gpt-6-astra": {"canonical_slug": "openai/gpt-6-astra-20260903",
                                                 "in": 10, "out": 50, "cache_read": 1, "cache_write": 12.5}})
        rows = token_model_rows(raw, book)
        self.assertEqual(len(rows), 2)
        self.assertEqual(len({r["model_id"] for r in rows}), 2)
        merged = [r for r in rows if r["model_id"] == "openai/gpt-6-astra"][0]
        aliases = [v for name, v in raw.items() if name != "codex-auto-review"]
        for field in ("in", "out", "cr", "cw", "reason", "cost"):
            self.assertAlmostEqual(merged[field], sum(v.get(field, 0) for v in aliases))
            self.assertAlmostEqual(column(rows, field), sum(v.get(field, 0) for v in raw.values()))
        self.assertEqual(rows[0]["model_id"], "openai/gpt-6-astra", "按成本从高到低")
        self.assertEqual(raw, untouched)

    def test_gpt_variants_have_their_own_display_names(self):
        expected = {"openai/gpt-5.6-sol": "GPT-5.6 Sol", "openai/gpt-5.6-luna": "GPT-5.6 Luna",
                    "openai/gpt-5.6-terra-pro": "GPT-5.6 Terra Pro"}
        self.assertEqual({m: display_name(m) for m in expected}, expected)

    def test_plain_gpt_names_stay_short(self):
        self.assertEqual([display_name("openai/gpt-5.5"), display_name("openai/gpt-5-mini")],
                         ["GPT-5.5", "GPT-5 Mini"])

    def test_variant_rows_get_distinct_names_and_ids(self):
        usage = {"openai/gpt-5.6-sol": {"in": 100, "out": 10}, "openai/gpt-5.6-luna": {"in": 20, "out": 2}}
        rows = token_model_rows(usage, fixed_book())
        self.assertEqual([r["name"] for r in rows], ["GPT-5.6 Sol", "GPT-5.6 Luna"])
        self.assertEqual([r["model_id"] for r in rows], list(usage))
        self.assertEqual(len({r["name"] for r in rows}), len(rows))

    def test_catalog_slug_alias_resolves_without_guessing_the_family(self):
        catalog = {"provider/model": {"canonical_slug": "provider/model-2026", "in": 1.0, "out": 2.0}}
        book = book_with(catalog)
        resolved = book.identity("provider/model-2026")
        self.assertEqual(resolved, "provider/model")
        self.assertEqual(book.pricing_id(resolved), "provider/model")

    def test_muse_models_behind_gateways_get_meta_prices(self):
        book, target = shipped_book(), "meta/muse-spark-1.3-contributor"
        self.assertEqual(book.normalize("muse-spark-1.3-contributor"), target)
        self.assertEqual(book.normalize("vercel/" + target), target)
        self.assertEqual(book.pricing_id("vercel/" + target), target)

    def test_unrecognised_models_keep_their_identity(self):
        book, stranger = book_with(), "private-provider/model-variant"
        self.assertEqual(book.identity(stranger), stranger)
        self.assertIsNone(book.pricing_id(stranger))


class ClaudeNameTests(unittest.TestCase):
    """同一个 Claude 型号有多种写法：Claude Code 用 claude-opus-5-5，价目表和数据面板用
    anthropic/claude-opus-5.5，接口还可能返回带日期的 -20260921 快照，或 -latest。"""

    SPELLINGS = (
        ("claude-opus-5-5", "Opus 5.5"), ("claude-opus-5.5", "Opus 5.5"),
        ("anthropic/claude-opus-5.5", "Opus 5.5"), ("claude-opus-5-5-20260921", "Opus 5.5"),
        ("claude-opus-5", "Opus 5"), ("claude-sonnet-5", "Sonnet 5"),
        ("claude-fable-5-1", "Fable 5.1"), ("anthropic/claude-fable-5.1", "Fable 5.1"),
        ("claude-sonnet-4-5-20250929", "Sonnet 4.5"), ("claude-3-5-sonnet-20240620", "Sonnet 3.5"),
        ("claude-3-opus-20240229", "Opus 3"),
    )

    BASE_MODELS = (
        ("claude-opus-5-5-20260921", "anthropic/claude-opus-5.5"),
        ("claude-opus-5-5-latest", "anthropic/claude-opus-5.5"),
        ("claude-sonnet-4-5-20250929", "anthropic/claude-sonnet-4.5"),
        ("claude-haiku-4-5-20251001", "anthropic/claude-haiku-4.5"),
        ("claude-opus-5-5", "anthropic/claude-opus-5.5"),
    )

    def test_each_spelling_displays_its_version(self):
        for raw_name, shown in self.SPELLINGS:
            with self.subTest(model=raw_name):
                self.assertEqual(display_name(raw_name), shown)

    def test_sonnet_5_5_is_a_model_of_its_own_with_the_official_price(self):
        """目录里还没有 Sonnet 5.5 时，靠内置价认出它，而不是按 sonnet 家族兜底成 Sonnet 5。"""
        book = book_with()
        for raw_name in ("claude-sonnet-5-5", "claude-sonnet-5.5", "claude-sonnet-5-5-20260915"):
            with self.subTest(model=raw_name):
                self.assertEqual(book.pricing_id(raw_name), "anthropic/claude-sonnet-5.5")
                self.assertEqual(display_name(raw_name), "Sonnet 5.5")
        rate = book.price("claude-sonnet-5-5")
        self.assertEqual([rate[k] for k in PRICE_KEYS], [2.0, 10.0, 0.1, 2.5])
        self.assertEqual(rate["write1h"], 4.0)

    def test_date_snapshots_and_latest_are_priced_as_the_base_model(self):
        """以前日期后缀被当成版本号，最后按家族兜底：Opus 5.5 被算成 Opus 4.8（贵 25%），Sonnet 4.5 被算成 Sonnet 5。"""
        book = shipped_book()
        for raw_name, base in self.BASE_MODELS:
            with self.subTest(model=raw_name):
                self.assertEqual(book.pricing_id(raw_name), base)
                self.assertEqual(book.price(raw_name), book.price(base))


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
