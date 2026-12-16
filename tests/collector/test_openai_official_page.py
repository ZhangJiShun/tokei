"""OpenAI 官方价格页 2026-12 的新结构：标准表后面紧跟 Fast / Ultrafast 加价表，长上下文门槛换了写法。

每天的官方核价必须只读标准表、能认出新写法；读到加价表会把价格算成两倍。
"""

import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", ".."))

from collector import pricing_update  # noqa: E402
from collector.core import price_data  # noqa: E402
from collector.core.pricing import PriceBook  # noqa: E402

HEADER = ("| Model | Short context input | Short context output | Short context cached input "
          "| Short context 30m write | Short context 12h write | Long context input | Long context output "
          "| Long context cached input | Long context 30m write | Long context 12h write |\n"
          "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |\n")

PAGE_2026_12 = (
    "# Pricing\n\n"
    "Use **Short** for up to 272,000 input tokens. Above that, use **Long** where available.\n\n"
    "    Prices per 1M tokens.\n\n"
    "### Standard pricing data\n\n" + HEADER +
    "| gpt-6.2-sol | $2.00 | $10.00 | $0.10 | $2.50 | $5.00 | $4.00 | $15.00 | $0.20 | $5.00 | $10.00 |\n"
    "| gpt-6-luna | $0.10 | $0.50 | $0.01 | $0.125 | $0.25 | $0.20 | $0.75 | $0.02 | $0.25 | $0.50 |\n"
    "| gpt-5.6-sol | $5.00 | $30.00 | $0.50 | $6.25 | $12.50 | $10.00 | $45.00 | $1.00 | $12.50 | $25.00 |\n"
    "| gpt-5.5 (<272K context length) | $5.00 | $30.00 | $0.50 | - | - | $10.00 | $45.00 | $1.00 | - | - |\n\n"
    "### Fast pricing data\n\n" + HEADER +
    "| gpt-5.6-sol | $10.00 | $60.00 | $1.00 | $12.50 | $25.00 | $20.00 | $90.00 | $2.00 | $25.00 | $50.00 |\n"
    "| gpt-5.5 (<272K context length) | $12.50 | $75.00 | $1.25 | - | - | - | - | - | - | - |\n\n"
    "Priority processing was renamed Fast mode on July 30, 2026.\n\n"
    "### Ultrafast pricing data\n\n" + HEADER +
    "| gpt-6.2-sol | $8.00 | $40.00 | $0.40 | $10.00 | $20.00 | $16.00 | $60.00 | $0.80 | $20.00 | $40.00 |\n\n"
    "### Batch pricing data\n\n#### Batch\n\n" + HEADER +
    "| gpt-5.6-sol | $2.50 | $15.00 | $0.25 | $3.125 | $6.25 | $5.00 | $22.50 | $0.50 | $6.25 | $12.50 |\n"
)


class OpenAIPage202612(unittest.TestCase):
    def test_only_the_standard_table_is_read(self):
        models = pricing_update.parse_openai_page(PAGE_2026_12)
        self.assertEqual(set(models), {"openai/gpt-6.2-sol", "openai/gpt-6-luna", "openai/gpt-5.6-sol", "openai/gpt-5.5"})
        sol = models["openai/gpt-5.6-sol"]
        self.assertEqual((sol["in"], sol["out"], sol["cache_read"], sol["cache_write"]), (5.0, 30.0, 0.5, 6.25))
        self.assertEqual(models["openai/gpt-5.5"]["in"], 5.0)
        self.assertEqual(models["openai/gpt-6.2-sol"]["out"], 10.0)

    def test_new_threshold_wording_is_understood(self):
        sol = pricing_update.parse_openai_page(PAGE_2026_12)["openai/gpt-5.6-sol"]
        self.assertEqual(sol["long_context"], {"threshold": 272000, "in": 10.0, "out": 45.0, "cache_read": 1.0})

    def test_missing_threshold_is_still_refused(self):
        with self.assertRaises(ValueError):
            pricing_update.parse_openai_page(PAGE_2026_12.replace("Use **Short** for up to 272,000 input tokens.", ""))


OLD_COPY = {"in": 4.0, "out": 20.0, "cache_read": 0.4, "cache_write": 5.0}
SOL = "openai/gpt-5.6-sol"


def official(price):
    return {"models": {SOL: dict(price, source=price_data.OPENAI_PRICING_SOURCE)}}


class Gpt56SolPrice(unittest.TestCase):
    """GPT-5.6 Sol 官方已改价 5/30；首次安装时复制进用户目录的旧默认 4/20 不能一直盖住它。"""

    def sol(self, overrides=None, official_file=None):
        book = PriceBook(catalog={}, overrides=overrides or {}, official=official_file or {})
        p = book.price(SOL)
        return (p["in"], p["out"], p["cache_read"], p["cache_write"])

    def test_builtin_price_is_the_official_one(self):
        self.assertEqual(self.sol(), (5.0, 30.0, 0.5, 6.25))

    def test_old_default_copied_at_install_does_not_win(self):
        self.assertEqual(self.sol(overrides={"models": {SOL: dict(OLD_COPY)}}), (5.0, 30.0, 0.5, 6.25))

    def test_old_default_gives_way_to_official_check(self):
        checked = {"in": 6.0, "out": 36.0, "cache_read": 0.6, "cache_write": 7.5}
        self.assertEqual(self.sol(overrides={"models": {SOL: dict(OLD_COPY)}}, official_file=official(checked)),
                         (6.0, 36.0, 0.6, 7.5))

    def test_a_price_the_user_set_still_wins(self):
        mine = {"in": 1.0, "out": 2.0, "cache_read": 0.1, "cache_write": 1.0}
        self.assertEqual(self.sol(overrides={"models": {SOL: mine}}, official_file=official(OLD_COPY)),
                         (1.0, 2.0, 0.1, 1.0))

    def test_bundled_overrides_file_matches_builtin_fix(self):
        import json
        bundled = json.load(open(os.path.join(os.path.dirname(__file__), "..", "..", "pricing_overrides.json")))
        self.assertEqual(bundled["models"][SOL], price_data.BUILTIN_PRICE_FIXES[SOL])


if __name__ == "__main__":
    unittest.main()
