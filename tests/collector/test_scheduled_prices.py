"""官方已公布、到日子才生效的调价（Gemini 3.6 / 3.8 Flash 2027-01-01 起涨一倍）：
到生效日自动按新价算，不靠发版；价格表刷新盖不掉；用户自定义仍优先。"""

import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", ".."))

from collector.core import price_data  # noqa: E402
from collector.core.pricing import PriceBook  # noqa: E402

FLASH = "google/gemini-3.8-flash"
CATALOG = {"_meta": {"updated_at": "2027-01-05 08:00:00+0800"},
           "models": {FLASH: {"in": 0.75, "out": 3.75, "cache_read": 0.075, "cache_write": 0.041667},
                      "google/gemini-3.6-flash": {"in": 0.75, "out": 3.75, "cache_read": 0.075}}}


def flash(today, overrides=None, model=FLASH):
    p = PriceBook(catalog=CATALOG, overrides=overrides or {}, official={}, today=today).price(model)
    return (p["in"], p["out"], p["cache_read"])


class ScheduledPrices(unittest.TestCase):
    def test_old_price_until_the_day_before(self):
        self.assertEqual(flash("2026-12-31"), (0.75, 3.75, 0.075))

    def test_new_price_from_the_effective_day_even_if_catalog_still_old(self):
        self.assertEqual(flash("2027-01-01"), (1.5, 7.5, 0.15))
        self.assertEqual(flash("2027-03-01", model="google/gemini-3.6-flash"), (1.5, 7.5, 0.15))

    def test_fields_not_rescheduled_keep_catalog_value(self):
        p = PriceBook(catalog=CATALOG, overrides={}, official={}, today="2027-01-01").price(FLASH)
        self.assertEqual(p["cache_write"], 0.041667)

    def test_user_price_still_wins(self):
        mine = {"models": {FLASH: {"in": 0.5, "out": 2.0, "cache_read": 0.05}}}
        self.assertEqual(flash("2027-01-01", overrides=mine), (0.5, 2.0, 0.05))

    def test_later_change_overrides_earlier_one(self):
        schedule = {FLASH: (("2027-01-01", {"in": 1.5}), ("2027-06-01", {"in": 2.0}))}
        original = price_data.SCHEDULED_PRICE_CHANGES
        price_data.SCHEDULED_PRICE_CHANGES = schedule
        try:
            self.assertEqual(flash("2027-05-31")[0], 1.5)
            self.assertEqual(flash("2027-06-01")[0], 2.0)
        finally:
            price_data.SCHEDULED_PRICE_CHANGES = original

    def test_schedule_is_well_formed(self):
        for model, changes in price_data.SCHEDULED_PRICE_CHANGES.items():
            starts = [start for start, _ in changes]
            self.assertEqual(starts, sorted(starts), model)
            for start, price in changes:
                self.assertRegex(start, r"^\d{4}-\d{2}-\d{2}$")
                self.assertTrue(price and set(price) <= {"in", "out", "cache_read", "cache_write", "write1h"}, model)
                self.assertTrue(all(isinstance(v, float) and v > 0 for v in price.values()), model)

    def test_price_fingerprint_changes_on_the_effective_day(self):
        """跨过生效日时价格指纹要变，缓存的历史成本才会按新价重算。"""
        from collector.core import memo
        before = PriceBook(catalog=CATALOG, overrides={}, official={}, today="2026-12-31")
        after = PriceBook(catalog=CATALOG, overrides={}, official={}, today="2027-01-01")
        self.assertNotEqual(memo.price_fingerprint(before), memo.price_fingerprint(after))

    def test_tool_cache_fingerprint_follows_long_prompt_tiers(self):
        """OpenCode、Pi、OpenClaw 等单文件缓存存的是算好的成本：长上下文加价表一变，指纹也要变，老会话才会重算。"""
        from unittest import mock
        from collector.tools import _shared
        book = PriceBook(catalog=CATALOG, overrides={}, official={}, today="2026-12-31")
        before = _shared.price_fingerprint(book)
        for table in ("GROK_LONG_PROMPT_TIERS", "CLAUDE_LONG_PROMPT_TIERS"):
            with self.subTest(table=table), mock.patch.dict(getattr(price_data, table), {"x-ai/new-model": (1, 9.0)}):
                self.assertNotEqual(_shared.price_fingerprint(book), before)


if __name__ == "__main__":
    unittest.main()
