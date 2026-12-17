"""Codex Reserve（Luna 额度）：和主额度分开记账、分开展示，不混进主账，也不被算两遍。

照新采集器：用量在 collector/tools/codex.py，额度在 collector/quotas/codex.py，统计页和回顾页在 collector/commands。
"""

import hashlib, json, os, unittest
from datetime import date
import pathlib
import codex_support as cs
from codex_support import CodexTestCase, FakeCtx
from collector.commands import daily, wrapped
from collector.commands.inputs import Inputs
from collector.core import ledger as ledger_module
from collector.core import output
from collector.core.pricing import RESERVE_MODEL, is_reserve_model
from collector.quotas import codex as quota
from collector.tools import codex
TS = "2026-12-10T10:00:00+08:00"
DAY = "2026-12-10"
def usage(inp, cached, out, reason=0):
    return {"input_tokens": inp, "cached_input_tokens": cached, "cache_write_input_tokens": 0,
            "output_tokens": out, "reasoning_output_tokens": reason, "total_tokens": inp + out}
def main_rl():
    return {"limit_id": "codex", "limit_name": None,
            "primary": {"used_percent": 50.0, "window_minutes": 10080, "resets_at": 1790118835},
            "plan_type": "plus"}
def reserve_rl():
    return {"limit_id": "base_model_inference", "limit_name": "gpt-reserve",
            "primary": {"used_percent": 10.0, "window_minutes": 10080, "resets_at": 1790174743},
            "plan_type": "plus"}
def count(ts, last, total, limits=None):
    return cs.token_count(ts, tuple(total[k] for k in cs.FOUR), tuple(last[k] for k in cs.FOUR), rate_limits=limits)
def record(ts, rid, use, sid=None):
    return cs.usage_record(ts, rid, tuple(use[k] for k in cs.FOUR), tuple(use[k] for k in cs.FOUR), thread_id=sid)
def meta(sid, ts=TS):
    return cs.line({"timestamp": ts, "type": "session_meta", "payload": {"id": sid, "cwd": "/tmp/reserve"}})
def context(model, ts=TS):
    return cs.line({"timestamp": ts, "type": "turn_context", "payload": {"model": model}})
class ReserveTestCase(CodexTestCase):
    def setUp(self):
        super().setUp()
        self.ledger_path = os.path.join(self.work, "ledger.json")
        self.ledger = None
    def use_ledger(self, data=None):
        if data is not None:
            cs.write_json(self.ledger_path, data)
        self.ledger = ledger_module.Ledger(self.ledger_path, today=date(2026, 12, 15))
        self.ledger.open()
        ledger_module.activate(self.ledger)
        self.addCleanup(ledger_module.deactivate)
        return self.ledger
    def persisted(self):
        self.ledger.flush()
        return cs.read_json(self.ledger_path)["tools"]
    def quota(self, result, home_config=None, now=None):
        ctx = FakeCtx(now=now or 1_785_000_000.0, local_only=True)
        ctx.tools = {"codex": result}
        return quota.fetch(ctx)
    def make_files(self):
        self.put("rollout-main.jsonl", context("gpt-5.6-luna"),
                 count(TS, usage(20000, 15000, 500), usage(20000, 15000, 500), main_rl()))
        self.put("rollout-reserve.jsonl", context("gpt-reserve"),
                 count(TS, usage(10000, 9000, 200), usage(10000, 9000, 200), reserve_rl()))
        self.put("rollout-mixed.jsonl", context("gpt-5.6-luna"),
                 count(TS, usage(30000, 20000, 300), usage(30000, 20000, 300), main_rl()),
                 count(TS, usage(5000, 4500, 100), usage(35000, 24500, 400), reserve_rl()))
class ReserveSplitTests(ReserveTestCase):
    def test_reserve_split_from_main_usage(self):
        self.make_files()
        result = self.scan()
        main = result["ranges"]["all"]
        # in 是不含缓存的输入；旧口径（含缓存）50000 / 15000 减去缓存
        self.assertEqual((main["in"] + main["cached"], main["cached"], main["out"]), (50000, 35000, 800))
        self.assertNotIn("gpt-reserve", {m["model_id"] for m in main["models"]})
        reserve = result["reserve_ranges"]["all"]
        self.assertEqual((reserve["in"] + reserve["cached"], reserve["cached"], reserve["out"]),
                         (15000, 13500, 300))
        self.assertEqual({m["model_id"] for m in reserve["models"]}, {"gpt-reserve"})
        shown = self.quota(result)["reserve_quota"]
        self.assertIsNotNone(shown)
        self.assertEqual((shown["used_percent"], shown["resets_at"]), (10.0, 1790174743))
    def test_response_first_reserve_mirror_backfills_current_event(self):
        use = usage(120, 80, 30, 10)
        path = self.put("rollout-response-first.jsonl", meta("response-first"), context("gpt-5.6-luna"),
                        record(TS, "resp-1", use, "response-first"), count(TS, use, use, reserve_rl()))
        result = self.scan()
        self.assertEqual((result["ranges"]["all"]["in"], result["ranges"]["all"]["out"]), (0, 0))
        reserve = result["reserve_ranges"]["all"]
        self.assertEqual(reserve["in"] + reserve["cached"], 120)
        self.assertEqual({m["model_id"] for m in reserve["models"]}, {"gpt-reserve"})
        self.assertAlmostEqual(reserve["cost"], self.book.codex_cost(RESERVE_MODEL, 120, 80, 30))
        events = cs.read_json(os.path.join(self.cache, "codex.json"))["files"][os.path.realpath(path)]["events"]
        self.assertEqual(1, len(events))
        self.assertTrue(events[0][codex.RESERVED])
        self.assertEqual(events[0][codex.RID], hashlib.sha256(b"resp-1").hexdigest())
    def test_reserve_mirror_that_follows_the_response_backfills_the_incremental_cache(self):
        self.use_ledger()
        use = usage(120, 80, 30, 10)
        path = self.put("rollout-incremental.jsonl", meta("incremental"), context("gpt-5.6-luna"),
                        record(TS, "resp-1", use, "incremental"))
        first = self.scan()
        self.assertEqual(first["ranges"]["all"]["in"] + first["ranges"]["all"]["cached"], 120)
        with open(path, "ab") as handle:
            handle.write(count(TS, use, use, reserve_rl()))
        result = self.scan()
        self.assertEqual(0, result["ranges"]["all"]["in"])
        self.assertEqual(result["reserve_ranges"]["all"]["in"] + result["reserve_ranges"]["all"]["cached"], 120)
        events = cs.read_json(os.path.join(self.cache, "codex.json"))["files"][os.path.realpath(path)]["events"]
        self.assertEqual(1, len(events))
        self.assertTrue(events[0][codex.RESERVED])
        self.assertEqual(events[0][codex.RID], hashlib.sha256(b"resp-1").hexdigest())
        stored = self.persisted()
        self.assertEqual(stored["codex"][DAY].get("in", 0), 0)
        self.assertEqual(stored["codex_reserve"][DAY]["in"], 120)
    def test_reserve_mirror_that_comes_first_in_the_old_layout_counts_once(self):
        use = usage(120, 80, 30, 10)
        path = self.put("rollout-legacy-first.jsonl", meta("legacy-first"), context("gpt-5.6-luna"),
                        count(TS, use, use, reserve_rl()), record(TS, "resp-1", use, "legacy-first"),
                        record(TS, "resp-1", use, "legacy-first"))
        result = self.scan()
        reserve = result["reserve_ranges"]["all"]
        self.assertEqual(0, result["ranges"]["all"]["in"])
        self.assertEqual((reserve["in"] + reserve["cached"], reserve["out"]), (120, 30))
        entry = cs.read_json(os.path.join(self.cache, "codex.json"))["files"][os.path.realpath(path)]
        self.assertEqual(len(entry["events"]), 1)
        self.assertTrue(entry["events"][0][codex.RESERVED])
        self.assertEqual(entry["events"][0][codex.RID], hashlib.sha256(b"resp-1").hexdigest())
        self.assertEqual(len(entry["state"]["rids"]), 1)
    def test_resumed_segments_still_pair_the_response_with_its_reserve_mirror(self):
        use = usage(120, 80, 30, 10)
        self.put("rollout-a.jsonl", meta("resumed"), context("gpt-5.6-luna"), record(TS, "resp-1", use, "resumed"))
        self.put("rollout-b.jsonl", meta("resumed"), count(TS, use, use, reserve_rl()))
        result = self.scan()
        reserve = result["reserve_ranges"]["all"]
        self.assertEqual(0, result["ranges"]["all"]["in"])
        self.assertEqual((reserve["in"] + reserve["cached"], reserve["out"], reserve["sessions"]), (120, 30, 1))
    def test_splitting_keeps_each_sources_sessions_and_hour_buckets(self):
        main_use, reserve_use = usage(100, 60, 20, 10), usage(50, 40, 5, 3)
        self.put("rollout-main.jsonl", meta("main", "2026-12-10T09:00:00+08:00"),
                 context("gpt-5.6-luna", "2026-12-10T09:00:00+08:00"),
                 count("2026-12-10T09:00:00+08:00", main_use, main_use, main_rl()))
        self.put("rollout-reserve.jsonl", meta("reserve", "2026-12-10T10:00:00+08:00"),
                 context("gpt-reserve", "2026-12-10T10:00:00+08:00"),
                 count("2026-12-10T10:00:00+08:00", reserve_use, reserve_use, reserve_rl()))
        result = self.scan()
        self.assertEqual(result["ranges"]["all"]["sessions"], 1)
        self.assertEqual(result["reserve_ranges"]["all"]["sessions"], 1)
        days = result["_quota_inputs"]["days"]
        self.assertEqual((days["main"][DAY]["hours"][9], days["main"][DAY]["hours"][10]), (120, 0))
        self.assertEqual((days["reserve"][DAY]["hours"][9], days["reserve"][DAY]["hours"][10]), (0, 55))
    def test_a_session_with_only_reserve_traffic_does_not_light_up_the_main_usage_or_quota(self):
        self.use_ledger()
        use = usage(50, 40, 5, 3)
        self.put("rollout-reserve-only.jsonl", meta("reserve-only"), context("gpt-reserve"),
                 count(TS, use, use, reserve_rl()))
        result = self.scan()
        stored = self.persisted()
        self.assertEqual(result["ranges"]["all"]["sessions"], 0)
        self.assertEqual(result["reserve_ranges"]["all"]["sessions"], 1)
        self.assertNotIn(DAY, stored.get("codex", {}))
        self.assertIn(DAY, stored["codex_reserve"])
        shown = self.quota(result)
        self.assertEqual((shown["p5"], shown["pw"], shown["plan"]), (None, None, None))
        self.assertIsNotNone(shown["reserve_quota"])
    def test_old_ledger_days_that_mixed_both_accounts_are_replaced_instead_of_added_to_reserve(self):
        for with_sources in (False, True):
            with self.subTest(source_aware=with_sources):
                self.setUp()
                self.addCleanup(self.cleanup_subtest)
                main_use, reserve_use, combined = usage(100, 0, 10), usage(50, 0, 5), usage(150, 0, 15)
                late = "2026-12-10T10:00:00+08:00"
                path = self.put("rollout-mixed-ledger.jsonl", meta("mixed-ledger", "2026-12-10T09:00:00+08:00"),
                                context("gpt-5.6-luna", "2026-12-10T09:00:00+08:00"),
                                count("2026-12-10T09:00:00+08:00", main_use, main_use, main_rl()),
                                count(late, reserve_use, combined, reserve_rl()))
                # 旧账本：主账和 Reserve 混记在 codex 一栏里
                old = codex.file_days([
                    ["2026-12-10T09:00:00+08:00", DAY, 100, 0, 10, 0, 100, 0, 10, 0, "gpt-5.6-luna", None, None, None, False],
                    [late, DAY, 150, 0, 15, 0, 50, 0, 5, 0, "gpt-reserve", None, None, None, True]], self.book)[DAY]
                stored = {key: old[key] for key in ("in", "cached", "out", "reason", "cost", "models")}
                stored["hours"] = [a + b for a, b in zip(*old["_hours"].values())]
                if with_sources:
                    stored["_sources"] = {hashlib.sha256(b"mixed-ledger").hexdigest():
                                          dict(stored, _accounting_version=6)}
                self.use_ledger({"v": ledger_module.VERSION, "tools": {"codex": {DAY: stored}}})
                result = self.scan()
                main, reserve = result["ranges"]["all"], result["reserve_ranges"]["all"]
                self.assertEqual((main["in"], reserve["in"]), (100, 50))
                self.assertEqual(15, main["out"] + reserve["out"])
                self.assertEqual(ledger_module.CODEX_ACCOUNTING_VERSION, 7)
                persisted = self.persisted()
                self.assertEqual(persisted["codex"][DAY]["in"], 100)
                self.assertEqual(persisted["codex_reserve"][DAY]["in"], 50)
                self.assertNotIn("gpt-reserve", persisted["codex"][DAY]["models"])
                self.assertEqual(set(persisted["codex_reserve"][DAY]["models"]), {"gpt-reserve"})
                source = hashlib.sha256(b"mixed-ledger").hexdigest()
                for tool in ["codex", "codex_reserve"]:
                    versions = {k: persisted[tool][DAY]["_sources"][source][k]
                                for k in ("_accounting_version", "_ledger_version")}
                    self.assertEqual({"_accounting_version": 7, "_ledger_version": 7}, versions)
                self.assertTrue(os.path.exists(path))
    def cleanup_subtest(self):
        ledger_module.deactivate()
# ---- 统计页与回顾页 ----
class ReserveReportTests(ReserveTestCase):
    def inputs(self):
        def scanner(book, ranges, cache_dir=None):
            return codex.scan(book, ranges, cache_dir=cache_dir)
        collected = output.collect({"codex": scanner}, ["codex"], cache_dir=self.cache, with_days=True)
        return collected, Inputs({"codex": collected["codex"]}, today=date(2026, 12, 15))

    def test_reserve_is_in_daily_wrapped_and_separate_models(self):
        self.make_files()
        collected, inputs = self.inputs()
        daily_view = daily.build_daily_costs(inputs, "all")
        wrapped_view = wrapped.build_wrapped(inputs, "all")
        main, reserve = collected["codex"]["ranges"]["all"], collected["codex"]["reserve_ranges"]["all"]
        row = daily_view["daily"][-1]
        self.assertEqual({"codex": row["codex"], "codex_reserve": row["codex_reserve"], "total": row["total"]},
                         {"codex": round(main["cost"], 2), "codex_reserve": round(reserve["cost"], 2),
                          "total": round(main["cost"] + reserve["cost"], 2)})
        tokens = main["in"] + main["cached"] + main["out"] + reserve["in"] + reserve["cached"] + reserve["out"]
        self.assertEqual(row["tokens"], tokens)
        self.assertEqual({m["tool"] for m in daily_view["models"]}, {"codex", "codex_reserve"})
        self.assertEqual(wrapped_view["total_tokens"], row["tokens"])
        self.assertAlmostEqual(wrapped_view["total_cost"], row["total"], places=2)
        self.assertTrue(any("Luna Reserve" in m["name"] for m in daily_view["models"]))
    def test_wrapped_review_counts_reserve_reasoning_tokens_only_once(self):
        use = usage(120, 80, 30, 20)
        self.put("rollout-reserve-only.jsonl", meta("reserve-only"), context("gpt-reserve"),
                 count(TS, use, use, reserve_rl()))
        _, inputs = self.inputs()
        daily_view = daily.build_daily_costs(inputs, "all")
        wrapped_view = wrapped.build_wrapped(inputs, "all")
        self.assertEqual(daily_view["daily"][-1]["tokens"], 150)
        model = next(m for m in daily_view["models"] if m["tool"] == "codex_reserve")
        self.assertEqual((model["tokens"], model["reason"]), (150, 20))
        self.assertEqual(wrapped_view["total_tokens"], 150)
        self.assertEqual(sum(wrapped_view["hours"]), 150)
        self.assertEqual(wrapped_view["top_model"]["tokens"], 150)
        self.assertIn("Luna Reserve", wrapped_view["top_model"]["name"])


class ReserveQuotaTests(ReserveTestCase):
    def test_reserve_quota_is_hidden_for_a_custom_provider(self):
        self.make_files()
        self.codex_config('model_provider = "custom"\n')
        self.assertIsNone(self.quota(self.scan())["reserve_quota"])

    def codex_config(self, text):
        path = os.path.join(self.home, ".codex", "config.toml")
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(text)
    def test_expired_reserve_quota_resets_or_becomes_stale_from_consumption(self):
        reset = 1_800_000_000
        limits = reserve_rl()
        limits["primary"]["resets_at"] = reset
        from datetime import datetime
        before = datetime.fromtimestamp(reset - 7200).astimezone().isoformat()
        after = datetime.fromtimestamp(reset + 1800).astimezone().isoformat()
        for consumed_after_reset, expected_used, expected_reset, expected_stale in (
                (False, 0.0, None, False), (True, 10.0, reset, True)):
            with self.subTest(consumed_after_reset=consumed_after_reset):
                self.setUp()
                stamp = after if consumed_after_reset else before
                use = usage(50, 0, 5)
                self.put("rollout-quota.jsonl", meta("quota", stamp), context("gpt-reserve", stamp),
                         count(stamp, use, use, limits))
                shown = self.quota(self.scan(), now=reset + 3600.0)["reserve_quota"]
                self.assertEqual(shown["used_percent"], expected_used)
                self.assertEqual(shown["resets_at"], expected_reset)
                self.assertEqual(shown["stale"], expected_stale)
                os.unlink(os.path.join(self.home, ".codex", "sessions", "rollout-quota.jsonl"))


class ReserveHelperTests(CodexTestCase):
    def test_reserve_cost_uses_luna_pricing(self):
        luna = self.book.codex_cost("gpt-5.6-luna", 1000, 900, 100)
        reserve = self.book.codex_cost("gpt-reserve", 1000, 900, 100)
        gpt55 = self.book.codex_cost("openai/gpt-5.5", 1000, 900, 100)
        self.assertAlmostEqual(reserve, luna, places=9)
        self.assertLess(reserve, gpt55 / 10)

    def test_reserve_helpers(self):
        self.assertTrue(is_reserve_model("gpt-reserve"))
        self.assertTrue(is_reserve_model("GPT-Reserve"))
        self.assertFalse(is_reserve_model("gpt-5.6-luna"))
        self.assertFalse(is_reserve_model(None))
        self.assertTrue(codex._is_reserve_limits({"limit_id": "base_model_inference", "limit_name": "gpt-reserve"}))
        self.assertTrue(codex._is_reserve_limits({"limit_id": "base_model_inference", "limit_name": None}))
        self.assertFalse(codex._is_reserve_limits({"limit_id": "codex", "limit_name": None}))
        self.assertFalse(codex._is_reserve_limits(None))
        self.assertTrue(quota.is_reserve({"limit_id": "base_model_inference", "limit_name": None}))
        self.assertFalse(quota.is_reserve({"limit_id": "codex"}))


class SwiftSemanticsTests(unittest.TestCase):
    def test_swift_dashboard_and_panel_keep_the_reserve_wording_and_rules(self):
        root = pathlib.Path(__file__).resolve().parents[1]
        sources = root.joinpath("Tokei", "Sources", "Tokei")
        model = (sources / "Model.swift").read_text(encoding="utf-8")
        dashboard = (sources / "DashboardView.swift").read_text() + "\n" + (sources / "DashboardAggregator.swift").read_text()
        usage_metrics = (sources / "UsageMetrics.swift").read_text()
        panel = "\n".join(p.read_text(encoding="utf-8") for p in sorted((sources).glob("PanelView*.swift")))
        main = (sources / "AppDelegate.swift").read_text()
        self.assertIn("var staleFlag: Bool?", model, "额度模型要有 stale 字段")
        # 读数过期了不能当成当前值。曾经的做法是整行藏起来，可是额度在「有」和「没有」之间
        # 来回跳，同样让人看不懂；现在改成照常画出、压暗并标成 stale。Reserve 只在窗口翻篇后
        # 才会过期，所以这一行写「已重置」而不是旧百分比，卡片底部落款「上次读到」，不再弹警告框。
        for rule in ("stale: q.staleFlag == true", "x.reserveLimit?.staleFlag == true",
                     "SubscriptionQuotaPresentation.hasResetSinceReading"):
            self.assertIn(rule, panel)
        self.assertIn("UsageMetrics.totalTokens(in: usage, range: key)", dashboard)
        self.assertIn("UsageMetrics.totalCost(in: usage, range: key)", dashboard)
        self.assertIn("r.tokensReported + reserve.tokensReported", usage_metrics)
        self.assertIn("+ (usage.codexStat.reservePeriods?.get(range).costUSD ?? 0)", usage_metrics)
        self.assertIn("UsageMetrics.totalVisibleTodayTokens(in: u, defaults: ud)", main)
