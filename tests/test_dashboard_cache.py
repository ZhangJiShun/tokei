"""统计页（dashboard）的数据来源：账号侧逐日表的更新、Grok 会话的增量解析、各工具逐日表在日表与回顾页的总数、同步快照里的统计页。

Python 部分只验证新采集器的行为；文件末尾的 Swift 源码检查单独成一组。
"""
import json
import os
import re
import shutil
import tempfile
import time
import unittest
from datetime import date, datetime
from pathlib import Path
from unittest import mock

from codex_support import read_json, write_json
from collector.quotas.context import Context
from collector import dashboard
from collector.commands import daily, inputs as inputs_module, wrapped
from collector.commands.inputs import Inputs
from collector.core import provider_days
from collector.core.cache import ToolCache
from collector.tools import SCANNERS, grok, qoder
from rewrite_support import CollectorTestCase

try:
    from ._swift_harness import sync_source_text
except ImportError:
    from _swift_harness import sync_source_text

TODAY = date(2026, 12, 15)
DAY = TODAY.isoformat()


def hours_at(hour, amount):
    """24 小时分布：只有 hour 这一格有 amount。"""
    slots = [0] * 24
    slots[hour] = amount
    return slots


class ProviderDayTableTests(unittest.TestCase):
    """账号侧逐日表（provider-days.json）：只有真变了才写盘，同一天以新的为准、更早的历史保留。"""

    def setUp(self):
        self.home = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.home, True)
        patcher = mock.patch.dict(os.environ, {"TOKEI_HOME": self.home})
        patcher.start()
        self.addCleanup(patcher.stop)
        self.path = os.path.join(self.home, "provider-days.json")

    @staticmethod
    def bot(days):
        return {"errors": {}, "grok_bot": {"quota": {"available": True, "usage": {"days": days}}}}

    def test_day_table_is_stored_json_ready(self):
        result = {"errors": {}, "zai": {"usage": {"days": {"2027-03-04": {"tokens": 512, "models": {"glm-5.3": {"tokens": 512}}}}}}}
        self.assertIsNone(provider_days.update(result, None, ["zai"]))
        self.assertEqual(read_json(self.path)["zai"]["2027-03-04"]["tokens"], 512)

    def test_writing_the_same_day_table_again_keeps_the_file_untouched(self):
        result = {"errors": {}, "zai": {"usage": {"days": {"2027-03-04": {"tokens": 512}}}}}
        provider_days.update(result, None, ["zai"])
        before = os.stat(self.path).st_mtime_ns
        time.sleep(0.02)
        provider_days.update(result, None, ["zai"])
        self.assertEqual(os.stat(self.path).st_mtime_ns, before)

    def test_merge_replaces_same_day_and_keeps_older_history(self):
        write_json(self.path, {"grok_bot": {"2026-01-15": {"tokens": 80}, "2027-03-04": {"tokens": 300}}})
        provider_days.update(self.bot({"2027-03-04": {"tokens": 360}, "2027-03-05": {"tokens": 10}}), Context(env={}), ["grok_bot"])
        self.assertEqual(read_json(self.path)["grok_bot"], {
            "2026-01-15": {"tokens": 80}, "2027-03-04": {"tokens": 360}, "2027-03-05": {"tokens": 10}})

    def test_merging_nothing_changes_nothing(self):
        for empty in ({}, None):
            with self.subTest(days=empty):
                write_json(self.path, {"grok_bot": {"2026-01-15": {"tokens": 80}}})
                before = os.stat(self.path).st_mtime_ns
                time.sleep(0.02)
                provider_days.update(self.bot(empty), Context(env={}), ["grok_bot"])
                self.assertEqual(read_json(self.path)["grok_bot"], {"2026-01-15": {"tokens": 80}})
                self.assertEqual(os.stat(self.path).st_mtime_ns, before)


class GrokScanCacheTests(CollectorTestCase):
    def test_wrapped_reads_grok_days_straight_from_the_scan_result(self):
        usage = {"in": 40, "out": 35, "cr": 300, "cw": 0, "reason": 25}
        tool = {"days": {DAY: dict(usage, tokens=400, hours=hours_at(5, 400), sessions=["sess-a"],
                                   models={"grok-4": dict(usage, cost=0)})}}
        view = wrapped.build_wrapped(Inputs({"grok": tool}, today=TODAY), "all")
        self.assertEqual(view["total_tokens"], 400)
        self.assertEqual(view["hours"][5], 400)
        self.assertEqual(sum(view["hours"]), 400)
        self.assertEqual(view["top_model"]["tokens"], 400)

    def test_unchanged_session_files_are_not_parsed_twice(self):
        session = Path(self.home, ".grok", "sessions", "workspace", "sess-a")
        session.mkdir(parents=True)
        stamp = datetime(2026, 12, 15, 9, 0).astimezone().isoformat()
        Path(session, "summary.json").write_text(json.dumps({
            "updated_at": stamp, "current_model_id": "grok-4.20", "info": {"id": "sess-a"}}), encoding="utf-8")
        signals = Path(session, "signals.json")

        def write_signals(tokens):
            signals.write_text(json.dumps({"contextTokensUsed": tokens, "turnCount": 3, "toolCallCount": 4}),
                               encoding="utf-8")

        write_signals(512)
        for name in ("events.jsonl", "updates.jsonl"):
            Path(session, name).write_text("", encoding="utf-8")

        def scan():
            return grok.scan(self.book, self.ranges, cache_dir=self.cache)

        initial = scan()
        with mock.patch.object(grok, "load_session", side_effect=AssertionError("没改过的 Grok 会话被重新解析了")):
            repeated = scan()
        write_signals(900)
        updated = scan()

        self.assertEqual(initial["ranges"]["all"]["tokens"], 512)
        self.assertEqual(repeated["ranges"]["all"]["tokens"], 512)
        self.assertEqual(updated["ranges"]["all"]["tokens"], 900)
        self.assertEqual(updated["model"], "grok-4.20")


class DailyAndWrappedTotalsTests(CollectorTestCase):
    """日表（build_daily_costs）和年度回顾（build_wrapped）要对同一天给出同样的总数。"""

    def test_gemini_grok_hermes_openclaw_and_qoderwork_add_up_in_both_views(self):
        # 各工具的计数口径：Gemini 的 in 已含 cached，thoughts 另算；Hermes 五项都算；
        # OpenClaw 的 reason 已在 out 里不再加；QoderWork 只有 in + out。
        gemini_use = {"in": 200, "out": 35, "cached": 60, "thoughts": 15, "cost": 2.0}
        hermes_use = {"in": 3, "out": 4, "cr": 5, "cw": 6, "reason": 7, "cost": 1.5}
        claw_use = {"in": 10, "out": 12, "cr": 14, "cw": 4, "reason": 9, "cost": 0.75}
        grok_use = {"in": 20, "out": 15, "cr": 40, "cw": 0, "reason": 5}
        tools = {
            "gemini": {"days": {DAY: dict(gemini_use, hours=hours_at(6, 250), models={"gemini-3.5-pro": gemini_use})}},
            "grok": {"days": {DAY: dict(grok_use, tokens=80, hours=hours_at(13, 80), sessions=["sess-g"],
                                        models={"grok-4": dict(grok_use, cost=0)})}},
            "hermes": {"days": {DAY: dict(hermes_use, hours=hours_at(9, 25), models={"gpt-5.5": hermes_use})}},
            "openclaw": {"days": {DAY: dict(claw_use, hours=hours_at(11, 40), models={"claude-opus-4.7": claw_use})}},
            "qoderwork": {"model": "performance", "days": {DAY: {"in": 33, "out": 17, "hours": hours_at(15, 50)}}},
        }
        expected_tokens = 250 + 80 + 25 + 40 + 50
        expected_cost = 2.0 + 1.5 + 0.75
        data = Inputs(tools, today=TODAY)

        daily_view = daily.build_daily_costs(data, "1d")
        self.assertEqual(len(daily_view["daily"]), 1)
        self.assertEqual(daily_view["daily"][0]["tokens"], expected_tokens)
        self.assertEqual(daily_view["daily"][0]["total"], expected_cost)
        self.assertEqual(sum(m["tokens"] for m in daily_view["models"]), expected_tokens)
        self.assertEqual([m["tokens"] for m in daily_view["models"] if m["tool"] == "qoderwork"], [50])

        wrapped_view = wrapped.build_wrapped(data, "1d")
        self.assertEqual(wrapped_view["total_tokens"], expected_tokens)
        self.assertEqual(wrapped_view["total_cost"], expected_cost)
        self.assertEqual(sum(wrapped_view["hours"]), expected_tokens)

    def test_qodercli_request_seen_in_a_subagent_file_is_counted_once(self):
        """会话文件和它的子代理文件里出现同一个请求：只算一次；积分和估算值（est）不算钱、也不算 token。"""
        self.install_home("qoder")
        scanned = qoder.scan_cli(self.book, self.ranges, cache_dir=self.cache)
        total = scanned["ranges"]["all"]
        expected = total["in"] + total["out"] + total["cr"] + total["cw"]
        self.assertGreater(expected, 0)
        data = Inputs({"qodercli": scanned}, today=TODAY)

        daily_view = daily.build_daily_costs(data, "all")
        self.assertEqual(sum(row["tokens"] for row in daily_view["daily"]), expected)
        self.assertEqual(sum(row["total"] for row in daily_view["daily"]), 0)
        self.assertEqual(sum(m["tokens"] for m in daily_view["models"] if m["tool"] == "qodercli"), expected)
        view = wrapped.build_wrapped(data, "all")
        self.assertEqual((view["total_tokens"], view["total_cost"]), (expected, 0))

    def test_account_side_usage_is_listed_but_not_added_to_local_totals(self):
        cursor_model = {"tokens": 210, "in": 120, "out": 40, "cr": 35, "cw": 15, "reason": 0, "cost": 0.4}
        bot_model = {"tokens": 270, "in": 30, "out": 25, "cr": 215, "cost": 0.6}
        provider = {
            "cursor": {DAY: dict(cursor_model, requests=3, hours=hours_at(8, 210),
                                 models={"gpt-5.6-sol-medium": cursor_model})},
            "zai": {DAY: {"tokens": 380, "hours": [0] * 24, "models": {"glm-5.3": {"tokens": 380}}}},
            "grok_bot": {DAY: dict(bot_model, hours=[0] * 24, models={"grok-code-fast-1": bot_model})},
        }
        result = daily.build_daily_costs(Inputs({}, provider_days=provider, today=TODAY), "1d")

        # 账号侧（Cursor、z.ai、Grok Bot）的数不进本机日表，免得和本地日志重复计。
        self.assertEqual(result["daily"], [])
        providers = result["provider_models"]
        self.assertEqual(sum(m["tokens"] for m in providers), 210 + 380)
        self.assertEqual({m["tool"] for m in providers}, {"cursor", "zai"})
        bot_rows = [m for m in result["models"] if m["tool"] == "grok_bot"]
        self.assertEqual([(m["name"], m["cost"]) for m in bot_rows], [("Grok Code Fast 1", 0.6)])


class DashboardCacheLoadingTests(CollectorTestCase):
    """同步快照里的统计页：一次采集喂所有区间；缓存是一份改名写入的完整文件。"""

    def test_one_scan_feeds_every_period(self):
        ready = Inputs({}, today=TODAY)
        with mock.patch.object(inputs_module, "gather", return_value=ready) as gather:
            payload = dashboard.sync_dashboard()
        self.assertEqual(gather.call_count, 1)
        self.assertEqual(payload["daily"], [])
        self.assertEqual(list(payload["wrapped"]), list(dashboard.PERIODS))
        self.assertEqual(payload["wrapped"]["7d"]["period"], "7d")

    def test_a_cold_cache_does_not_cause_a_second_scan(self):
        """缓存没有时扫一遍就好，不用“先发现脏、再补扫、再重读”。"""
        scans = []

        def scanner(book, ranges, cache_dir=None):
            scans.append(cache_dir)
            return {"ranges": {}, "days": {}}
        with mock.patch.dict(SCANNERS, {"claude": scanner}, clear=True):
            dashboard.sync_dashboard(cache_dir=self.cache)
        self.assertEqual(scans, [self.cache])

    def test_scan_cache_is_saved_in_one_atomic_write_and_reads_back(self):
        payload = "y" * 80_000
        saved = ToolCache("claude", 1, self.cache)
        saved.put("/p/a.jsonl", {"events": [], "blob": payload, "nested": {"a": [1, 2, 3]}})
        # 逐段 json.dump 到目标文件会在中途崩溃时留下半个文件；必须写临时文件再改名
        with mock.patch("collector.core.cache.os.replace", side_effect=OSError("killed")):
            with self.assertRaises(OSError):
                saved.save()
        self.assertEqual(os.listdir(self.cache), [], "改名失败不能留下半份文件或临时文件")
        saved.save()
        stored = ToolCache("claude", 1, self.cache).load().files["/p/a.jsonl"]
        self.assertEqual(stored["blob"], payload)
        self.assertEqual(stored["nested"], {"a": [1, 2, 3]})
        self.assertEqual([n for n in os.listdir(self.cache) if n.startswith(".")], [])


SOURCES = Path(__file__).resolve().parents[1] / "Tokei" / "Sources"


def _source(*names):
    """把几份 Swift 源码接在一起读（有的规则落在两个文件之一即可）。"""
    return "\n".join((SOURCES / name).read_text() for name in names)


def _braced(text, anchor):
    """从 anchor 起，取它后面紧跟的那对花括号（含 anchor 本身）；找不到或括号离得太远返回 None。"""
    at = text.find(anchor)
    if at < 0:
        return None
    opening = text.find("{", at)
    if opening < 0 or opening - at > 80:
        return None
    depth = 0
    for end in range(opening, len(text)):
        depth += {"{": 1, "}": -1}.get(text[end], 0)
        if depth == 0:
            return text[at:end + 1]
    return None


class SwiftSourceRuleTests(unittest.TestCase):
    """App 端几条不容易从界面上看出来的约定，直接查源码。"""

    def assertAllIn(self, needles, text):
        for needle in needles:
            self.assertIn(needle, text)

    def test_panel_open_prewarms_quota_detail_but_not_dashboard(self):
        # 打开面板只预读额度明细；看板等用量页真正显示时才跑采集。
        store = _source("Tokei/AppStore.swift")
        for gone in ("dashboardPrewarmStarted", "DashboardRepository.shared.load("):
            self.assertNotIn(gone, store)
        self.assertAllIn(["if !willRetry { self.prewarmQuotaDetailIfReady() }",
                          "self.prewarmQuotaDetailIfReady()"], store)
        prewarm = _braced(store, "private func prewarmQuotaDetailIfReady()")
        self.assertIsNotNone(prewarm)
        self.assertAllIn(["guard quotaDetailPrewarmPending, popoverVisible else { return }",
                          "quotaDetailPrewarmPending = false",
                          "QuotaDetailRepository.shared.load(force: false)"], prewarm)
        # 看板仓库：同一区间不并发重复拉；清内存时作废在途结果。
        self.assertAllIn(["private var inFlight: [String: Int] = [:]",
                          "memoryGeneration &+= 1",
                          "inFlight.removeAll()"], _source("Tokei/DashboardRepository.swift"))

    def test_grok_bot_models_come_from_synced_account_quota(self):
        # Grok Bot 按账号记：用同步过来的额度明细，不在本机工具表里再算一遍。
        dashboard = _source("Tokei/DashboardView.swift", "Tokei/DashboardRankings.swift")
        self.assertNotIn('("grok_bot", "Grok Bot", usage.grokBot.quota', dashboard)
        self.assertAllIn(["Theme.toolColor(for: model.tool, fallback: Theme.claude)",
                          "grokBotModelsForCurrentScope(usage:"], dashboard)
        self.assertIn('id: "grok-bot", aliases: ["grok_bot"', _source("TokeiCore/ToolRegistry.swift"))
        self.assertIn("total.grokBot.quota = theirs.grokBot.quota", sync_source_text())

    def test_merged_devices_keep_qoderwork_input_and_output(self):
        # 所有设备合并时 QoderWork 只有输入 / 输出两项，不能丢。
        self.assertIn("var `in`: Int = 0", _source("Tokei/Model.swift"))
        self.assertIn("add(\\.qoderwork.ranges)", sync_source_text())
        self.assertIn("self.in += o.in; out += o.out", sync_source_text())
        self.assertIn("UsageMetrics.totalTokens(in: usage, range: key)",
                      _source("Tokei/DashboardView.swift", "Tokei/DashboardAggregator.swift"))
        self.assertAllIn(['case "qoderwork":', "return r.in + r.out"], _source("Tokei/UsageMetrics.swift"))

    def test_usage_updates_reload_dashboard_only_while_visible(self):
        # 面板收起或用量页藏在后面时，用量更新只记 scopeStale，不重算、不强制跑采集；重新可见时补上。
        source = _source("Tokei/DashboardView.swift")

        on_usage = _braced(source, ".onReceive(store.$usage)")
        self.assertIsNotNone(on_usage, "用量页要在用量更新时刷新")
        order = [on_usage.find(step) for step in ("if store.popoverVisible",
                                                  "applyCachedScope(animated: false)",
                                                  "scopeStale = true")]
        self.assertTrue(all(at >= 0 for at in order), on_usage)
        self.assertEqual(order, sorted(order), "先判断可见，可见才重算；不可见才记 scopeStale")
        visible_branch = _braced(on_usage, "if store.popoverVisible")
        self.assertIsNotNone(visible_branch)
        self.assertIn("dashboardRepository.load(wrappedPeriod, force: true)", visible_branch,
                      "强制重拉只能在可见分支里")

        on_open = _braced(source, ".onChange(of: store.popoverVisible)")
        self.assertIsNotNone(on_open, "重新打开面板要补上藏着时错过的更新")
        self.assertAllIn(["if scopeStale", "applyCachedScope(animated: false)"], on_open)
        self.assertNotIn("force: true", on_open, "重新打开靠仓库的新鲜期，不强制重拉")
        open_branch = _braced(on_open, "if visible")
        self.assertIsNotNone(open_branch)
        self.assertIn("dashboardRepository.load(wrappedPeriod, force: false)", open_branch)

        # 全文件：每一处 force: true 的重拉前面都得有可见判断。
        calls = re.finditer(r"dashboardRepository\.load\([^)]*force: true[^)]*\)", source)
        unguarded = [m.group(0) for m in calls
                     if "store.popoverVisible" not in source[max(0, m.start() - 240):m.start()]]
        self.assertEqual(unguarded, [], "强制重拉没有放在面板可见的判断后面")


if __name__ == "__main__":
    unittest.main()
