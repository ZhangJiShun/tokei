"""原币种记账：DeepSeek 官方直连按人民币、转售渠道按美元，两种币种在账本、统计页里分开记、不互相串。"""
import json
import os
import unittest
from datetime import date, datetime, timezone
from pathlib import Path
from unittest import mock

import codex_support  # noqa: F401  先把 tests/collector 放进导入路径
from collector.commands import daily, wrapped
from collector.commands.inputs import Inputs
from collector.core import ledger as ledger_module
from collector.core import output
from collector.core.pricing import PriceBook
from collector.tools import deepseek_harness, opencode
from rewrite_support import CollectorTestCase

DAY = "2026-09-11"
TODAY = date(2026, 12, 15)
MILLION = 1_000_000


def harness_event(timestamp, step, usage, provider, model="deepseek-v4-flash"):
    return {"type": "assistant/message", "time": timestamp,
            "data": {"turn": 1, "step": step, "usage": usage,
                     "message": {"source": {"kind": "model", "provider": provider, "model": model}}}}


class NativeCurrencyTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        patcher = mock.patch.object(ledger_module, "TODAY_FLUSH_INTERVAL", 0)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.ledger_path = os.path.join(self.work, "ledger.json")

    def ledger(self, tools=None):
        if tools is not None:
            Path(self.ledger_path).write_text(json.dumps({"v": ledger_module.VERSION, "tools": tools}), encoding="utf-8")
        return ledger_module.Ledger(self.ledger_path, today=TODAY).open()

    def test_official_and_channel_costs_stay_separate_through_ledger_and_dashboard(self):
        ts = round(datetime(2026, 9, 11, 4, tzinfo=timezone.utc).timestamp() * 1000)
        usage = {"inputTokens": MILLION, "outputTokens": MILLION, "cacheReadTokens": MILLION}
        book = PriceBook()
        official = deepseek_harness._call(harness_event(ts, 1, usage, "deepseek-official"), "x", "x", book)
        self.assertEqual(official["cost"], 0)
        self.assertAlmostEqual(official["cost_cny"], 5.02)
        channel = deepseek_harness._call(harness_event(ts, 2, usage, "openrouter"), "x", "x", book)
        self.assertEqual(channel["cost_cny"], 0)
        price = book.price(book.pricing_id("deepseek-v4-flash"))
        self.assertAlmostEqual(channel["cost"], price["in"] + price["out"] + price["cache_read"])

        # 同一个会话里两种来源的调用，走完整条采集 → 账本 → 区间 → 统计页
        root = os.path.join(self.home, ".tokei", "cache", "dsh-sessions", "proj", "session-a")
        os.makedirs(root)
        with open(os.path.join(root, "session.jsonl"), "w", encoding="utf-8") as handle:
            for event in (harness_event(ts, 1, usage, "deepseek-official"), harness_event(ts, 2, usage, "openrouter")):
                handle.write(json.dumps(event) + "\n")
        collected = output.collect({"deepseek_harness": deepseek_harness.scan}, ["deepseek_harness"],
                                   cache_dir=self.cache, with_days=True,
                                   now=datetime(2026, 12, 15, 12, 0).astimezone(), ledger=self.ledger())
        tool = collected["deepseek_harness"]
        total = tool["ranges"]["all"]
        self.assertAlmostEqual(total["cost"], channel["cost"])
        self.assertAlmostEqual(total["cost_cny"], 5.02)
        [row] = total["models"]
        self.assertAlmostEqual(row["cost_cny"], 5.02)
        self.assertAlmostEqual(row["cost"], channel["cost"])
        inputs = Inputs({"deepseek_harness": tool}, today=TODAY)
        dashboard, report = daily.build_daily_costs(inputs, "all"), wrapped.build_wrapped(inputs, "all")
        self.assertAlmostEqual(sum(d["cost_cny"] for d in dashboard["daily"]), 5.02)
        self.assertAlmostEqual(sum(m.get("cost_cny", 0) for m in dashboard["models"]), 5.02)
        self.assertAlmostEqual(report["cost_cny"], 5.02)
        self.assertEqual(report["total_cost"], round(channel["cost"], 2))   # 总览按两位小数

    def test_opencode_only_treats_named_official_providers_as_cny(self):
        created = int(datetime(2026, 9, 11, 6, tzinfo=timezone.utc).timestamp() * 1000)
        message = {"role": "assistant", "modelID": "deepseek-flash", "time": {"created": created},
                   "tokens": {"input": MILLION, "output": MILLION}, "cost": .75}
        for provider, usd, cny in [("deepseek", 0, 10), ("openrouter", .75, 0), ("", .75, 0)]:
            with self.subTest(provider=provider or "(empty)"):
                message["providerID"] = provider
                record = opencode.message_usage(message, self.book)
                self.assertEqual(record["cost"], usd)
                self.assertEqual(record["cost_cny"], cny)
                self.assertEqual(record["models"]["deepseek-flash"]["cost_cny"], cny)

    def test_currency_revision_bump_discards_the_usd_only_source(self):
        old = {"in": MILLION, "cost": .15, "_cost_version": 4}
        new = {"in": MILLION, "cost": 0, "cost_cny": 1, "_cost_version": 5}
        book = self.ledger({"deepseek_harness": {DAY: dict(old, _sources={ledger_module.source_id("s"): old})}})
        result = book.reconcile("deepseek_harness", {DAY: new}, {"s": {DAY: new}})
        self.assertEqual(result[DAY]["cost"], 0)
        self.assertEqual(result[DAY]["cost_cny"], 1)

    def test_legacy_aggregate_migration_discards_rebuilt_usd(self):
        old = {"in": MILLION, "cost": .14, "_cost_version": 3,
               "models": {"deepseek-v4-flash": {"in": MILLION, "cost": .14}}}
        new = {"in": MILLION, "cost": 0, "cost_cny": 1, "_cost_version": 5,
               "models": {"deepseek-v4-flash": {"in": MILLION, "cost_cny": 1}}}
        value = ledger_module.merge_sources(old, {"session": new}, "deepseek_harness")
        self.assertEqual(value["in"], MILLION)
        self.assertEqual(value["cost"], 0)
        self.assertEqual(value["cost_cny"], 1)
        self.assertEqual(value["models"]["deepseek-v4-flash"].get("cost", 0), 0)

    def test_short_opencode_logs_never_overwrite_a_bigger_ledger(self):
        live = {"in": 400, "cost": 0, "cost_cny": .0004, "_cost_version": 2}
        book = self.ledger({"opencode": {DAY: {"in": 1000, "cost": 1}}})
        result = book.reconcile("opencode", {DAY: live})
        self.assertEqual(result[DAY]["in"], 1000)
        self.assertEqual(book.data["tools"]["opencode"][DAY]["cost"], 1)
        complete = dict(live, **{"in": 1000, "cost_cny": .001})
        result = book.reconcile("opencode", {DAY: complete})
        self.assertEqual(result[DAY]["cost"], 0)
        self.assertEqual(result[DAY]["cost_cny"], .001)

    def test_half_migrated_harness_keeps_unattributed_history(self):
        old = {"in": 1000, "cost": 1}
        new = {"in": 400, "cost": 0, "cost_cny": .4, "_cost_version": 5}
        result = ledger_module.merge_sources(old, {"s": new}, "deepseek_harness")
        self.assertEqual(result["in"], 1000)
        self.assertEqual(result["cost"], 1)
        self.assertEqual(result["_sources"]["legacy"]["in"], 600)
        # 已经完整迁移的孤儿币种，即使之前存过一次也要清掉
        orphan = {"in": 1000, "cost": 1, "cost_cny": 1,
                  "_sources": {"legacy": {"in": 0, "cost": 1}, "s": {"in": 1000, "cost_cny": 1}}}
        full = {"in": 1000, "cost_cny": 1}
        repaired = ledger_module.merge_sources(orphan, {"s": full}, "deepseek_harness")
        self.assertEqual(repaired["cost"], 0)
        self.assertEqual(repaired["cost_cny"], 1)
        self.assertEqual(repaired, ledger_module.merge_sources(repaired, {"s": full}, "deepseek_harness"))

    def test_cny_amount_is_not_counted_as_token_volume(self):
        self.assertEqual(ledger_module.day_total({"in": 400, "cost": 1, "cost_cny": 1000}), 400)

    def test_opencode_flush_preserves_history_saved_in_parallel(self):
        book = self.ledger({"opencode": {DAY: {"in": 1000, "cost": 1}}})
        # 另一个进程在这之间写了更大的历史；本进程手里的是只看到一部分日志的旧内存
        book.data = {"v": ledger_module.VERSION, "tools": {
            "opencode": {DAY: {"in": 400, "cost_cny": .4, "_cost_version": 2}}}}
        book.dirty = book.urgent = True
        self.assertIsNone(book.flush())
        day = json.loads(Path(self.ledger_path).read_text(encoding="utf-8"))["tools"]["opencode"][DAY]
        self.assertEqual(day["in"], 1000)
        self.assertEqual(day["cost"], 1)


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
