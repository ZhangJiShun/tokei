"""统计页（dashboard）的数据来源：扫描缓存里的日表、各工具的日汇总和缓存文件读写。

Python 部分只验证 usage.30s.py 的行为；文件末尾的 Swift 源码检查单独成一组。
"""
import json
import re
import tempfile
import unittest
from datetime import date, datetime
from pathlib import Path
from unittest import mock

try:
    from .test_codex_limits import USAGE
    from ._swift_harness import sync_source_text
except ImportError:
    from test_codex_limits import USAGE
    from _swift_harness import sync_source_text


def hours_at(hour, amount):
    """24 小时分布：只有 hour 这一格有 amount。"""
    slots = [0] * 24
    slots[hour] = amount
    return slots


def fresh_cache(**keys):
    """一份已经扫描好的缓存（版本对、不脏），附加给定的键。"""
    cache = {"v": USAGE._SCAN_CACHE_VERSION, "_dirty": False}
    cache.update(keys)
    return cache


class DayTableCacheTests(unittest.TestCase):
    """_cache_dashboard_days / _merge_dashboard_days：日表写进缓存，只有真变了才标脏。"""

    KEY = USAGE._GROK_DAYS_CACHE_KEY

    def test_day_table_is_stored_json_ready_and_marks_the_cache_dirty(self):
        cache = {"_dirty": False}
        USAGE._cache_dashboard_days(cache, self.KEY, {
            "2027-03-04": {"tokens": 512, "sessions": {"sess-b", "sess-a"}},
        })
        stored = cache[self.KEY]["2027-03-04"]
        self.assertEqual(stored["tokens"], 512)
        # 集合要变成排好序的列表，缓存才能直接写成 JSON。
        self.assertEqual(stored["sessions"], ["sess-a", "sess-b"])
        self.assertTrue(cache["_dirty"])

    def test_writing_the_same_day_table_again_keeps_the_cache_clean(self):
        days = {"2027-03-04": {"tokens": 512, "sessions": {"sess-a"}}}
        cache = {"_dirty": False}
        USAGE._cache_dashboard_days(cache, self.KEY, days)
        cache["_dirty"] = False
        USAGE._cache_dashboard_days(cache, self.KEY, days)
        self.assertFalse(cache["_dirty"])

    def test_merge_replaces_same_day_and_keeps_older_history(self):
        key = USAGE._GROK_BOT_PROVIDER_DAYS_CACHE_KEY
        cache = {"_dirty": False, key: {
            "2026-01-15": {"tokens": 80},
            "2027-03-04": {"tokens": 300},
        }}
        USAGE._merge_dashboard_days(cache, key, {"2027-03-04": {"tokens": 360},
                                                 "2027-03-05": {"tokens": 10}})
        self.assertEqual(cache[key], {
            "2026-01-15": {"tokens": 80},
            "2027-03-04": {"tokens": 360},
            "2027-03-05": {"tokens": 10},
        })
        self.assertTrue(cache["_dirty"])

    def test_merging_nothing_changes_nothing(self):
        key = USAGE._GROK_BOT_PROVIDER_DAYS_CACHE_KEY
        for empty in ({}, None):
            with self.subTest(days=empty):
                cache = {"_dirty": False, key: {"2026-01-15": {"tokens": 80}}}
                USAGE._merge_dashboard_days(cache, key, empty)
                self.assertEqual(cache[key], {"2026-01-15": {"tokens": 80}})
                self.assertFalse(cache["_dirty"])


class GrokScanCacheTests(unittest.TestCase):
    def test_wrapped_reads_grok_days_straight_from_the_cache(self):
        today = date.today().isoformat()
        usage = {"in": 40, "out": 35, "cr": 300, "cw": 0, "reason": 25}
        cache = fresh_cache(**{USAGE._GROK_DAYS_CACHE_KEY: {
            today: dict(usage, tokens=400, hours=hours_at(5, 400), sessions=["sess-a"],
                        models={"grok-4": dict(usage, cost=0)}),
        }})
        wrapped = USAGE.build_wrapped("all", refresh=False, _cache=cache)
        self.assertEqual(wrapped["total_tokens"], 400)
        self.assertEqual(wrapped["hours"][5], 400)
        self.assertEqual(sum(wrapped["hours"]), 400)
        self.assertEqual(wrapped["top_model"]["tokens"], 400)

    def test_unchanged_session_files_are_not_parsed_twice(self):
        with tempfile.TemporaryDirectory() as root:
            session = Path(root, "workspace", "sess-a")
            session.mkdir(parents=True)
            stamp = datetime.now().astimezone().replace(microsecond=0).isoformat()
            Path(session, "summary.json").write_text(json.dumps({
                "updated_at": stamp, "current_model_id": "grok-4.20",
                "info": {"id": "sess-a"},
            }), encoding="utf-8")
            signals = Path(session, "signals.json")

            def write_signals(tokens):
                signals.write_text(json.dumps({"contextTokensUsed": tokens, "turnCount": 3,
                                               "toolCallCount": 4}), encoding="utf-8")

            write_signals(512)
            for name in ("events.jsonl", "updates.jsonl"):
                Path(session, name).write_text("", encoding="utf-8")
            cache = {"v": USAGE._SCAN_CACHE_VERSION}
            with mock.patch.object(USAGE, "GROK_DIR", root), \
                    mock.patch.object(USAGE, "GROK_LOG", str(Path(root, "absent.jsonl"))):
                initial = USAGE.scan_grok(USAGE.range_bounds(), cache)
                cache["_dirty"] = False
                refuse = AssertionError("没改过的 Grok 会话被重新解析了")
                with mock.patch.object(USAGE, "_load_grok_session", side_effect=refuse):
                    repeated = USAGE.scan_grok(USAGE.range_bounds(), cache)
                write_signals(900)
                updated = USAGE.scan_grok(USAGE.range_bounds(), cache)

        self.assertEqual(initial["ranges"]["all"]["tokens"], 512)
        self.assertEqual(repeated["ranges"]["all"]["tokens"], 512)
        self.assertEqual(updated["ranges"]["all"]["tokens"], 900)
        self.assertEqual(updated["model"], "grok-4.20")


class DailyAndWrappedTotalsTests(unittest.TestCase):
    """日表（build_daily_costs）和年度回顾（build_wrapped）要对同一天给出同样的总数。"""

    def test_gemini_grok_hermes_openclaw_and_qoderwork_add_up_in_both_views(self):
        today = date.today().isoformat()
        # 各工具的计数口径：Gemini 的 in 已含 cached，thoughts 另算；Hermes 五项都算；
        # OpenClaw 的 reason 已在 out 里不再加；QoderWork 只有 in + out。
        gemini_use = {"in": 200, "out": 35, "cached": 60, "thoughts": 15, "cost": 2.0}
        hermes_use = {"in": 3, "out": 4, "cr": 5, "cw": 6, "reason": 7, "cost": 1.5}
        claw_use = {"in": 10, "out": 12, "cr": 14, "cw": 4, "reason": 9, "cost": 0.75}
        grok_use = {"in": 20, "out": 15, "cr": 40, "cw": 0, "reason": 5}
        cache = fresh_cache(**{
            USAGE._GEMINI_DAYS_CACHE_KEY: {today: dict(
                gemini_use, hours=hours_at(6, 250), models={"gemini-3.5-pro": gemini_use})},
            USAGE._GROK_DAYS_CACHE_KEY: {today: dict(
                grok_use, tokens=80, hours=hours_at(13, 80), sessions=["sess-g"],
                models={"grok-4": dict(grok_use, cost=0)})},
            "hermes": {"state.db": {"days": {today: dict(
                hermes_use, hours=hours_at(9, 25), models={"gpt-5.5": hermes_use})}}},
            "openclaw": {"_selected_days": {today: dict(
                claw_use, hours=hours_at(11, 40), models={"claude-opus-4.7": claw_use})}},
            "qoder": {"work.db": {"model": "performance", "days": {today: {
                "in": 33, "out": 17, "hours": hours_at(15, 50)}}}},
        })
        expected_tokens = 250 + 80 + 25 + 40 + 50
        expected_cost = 2.0 + 1.5 + 0.75

        daily = USAGE.build_daily_costs("1d", refresh=False, _cache=cache)
        self.assertEqual(len(daily["daily"]), 1)
        self.assertEqual(daily["daily"][0]["tokens"], expected_tokens)
        self.assertEqual(daily["daily"][0]["total"], expected_cost)
        self.assertEqual(sum(m["tokens"] for m in daily["models"]), expected_tokens)
        qoderwork = [m["tokens"] for m in daily["models"] if m["tool"] == "qoderwork"]
        self.assertEqual(qoderwork, [50])

        wrapped = USAGE.build_wrapped("1d", refresh=False, _cache=cache)
        self.assertEqual(wrapped["total_tokens"], expected_tokens)
        self.assertEqual(wrapped["total_cost"], expected_cost)
        self.assertEqual(sum(wrapped["hours"]), expected_tokens)

    def test_qodercli_request_seen_in_a_subagent_file_is_counted_once(self):
        today = date.today().isoformat()
        req_a = {"id": "req-a", "day": today, "model": "ultimate",
                 "in": 45, "out": 15, "cr": 25, "cw": 5,
                 "credits": 2.0, "usage_available": True, "est": 5000}
        req_b = {"id": "req-b", "day": today, "model": "cmodel",
                 "in": 22, "out": 9, "cr": 14, "cw": 3,
                 "credits": 0.7, "usage_available": True, "est": 5000}
        cache = fresh_cache(qodercli={
            "/sessions/main.jsonl": {"responses": [req_a, req_b], "days": {}},
            "/sessions/sub-agent.jsonl": {"responses": [req_a], "days": {}, "sub": True},
        })
        # 真实 token：90 + 48；积分和估算值（est）都不算钱、也不算 token。
        expected = 90 + 48

        daily = USAGE.build_daily_costs("1d", refresh=False, _cache=cache)
        self.assertEqual(daily["daily"][0]["tokens"], expected)
        self.assertEqual(daily["daily"][0]["total"], 0)
        cli_tokens = sum(m["tokens"] for m in daily["models"] if m["tool"] == "qodercli")
        self.assertEqual(cli_tokens, expected)

        wrapped = USAGE.build_wrapped("1d", refresh=False, _cache=cache)
        self.assertEqual((wrapped["total_tokens"], wrapped["total_cost"]), (expected, 0))

    def test_account_side_usage_is_listed_but_not_added_to_local_totals(self):
        today = date.today().isoformat()
        cursor_model = {"tokens": 210, "in": 120, "out": 40, "cr": 35, "cw": 15,
                        "reason": 0, "cost": 0.4}
        bot_model = {"tokens": 270, "in": 30, "out": 25, "cr": 215, "cost": 0.6}
        cache = fresh_cache(**{
            USAGE._CURSOR_PROVIDER_DAYS_CACHE_KEY: {today: dict(
                cursor_model, requests=3, hours=hours_at(8, 210),
                models={"gpt-5.6-sol-medium": cursor_model})},
            USAGE._ZAI_PROVIDER_DAYS_CACHE_KEY: {today: {
                "tokens": 380, "hours": [0] * 24, "models": {"glm-5.3": {"tokens": 380}}}},
            USAGE._GROK_BOT_PROVIDER_DAYS_CACHE_KEY: {today: dict(
                bot_model, hours=[0] * 24, models={"grok-code-fast-1": bot_model})},
        })
        with mock.patch.object(USAGE, "_grok_bot_provider_days_cache_key",
                               return_value=USAGE._GROK_BOT_PROVIDER_DAYS_CACHE_KEY):
            result = USAGE.build_daily_costs("1d", refresh=False, _cache=cache)

        # 账号侧（Cursor、z.ai、Grok Bot）的数不进本机日表，免得和本地日志重复计。
        self.assertEqual(result["daily"], [])
        providers = result["provider_models"]
        self.assertEqual(sum(m["tokens"] for m in providers), 210 + 380)
        self.assertEqual({m["tool"] for m in providers}, {"cursor", "zai"})
        bot_rows = [m for m in result["models"] if m["tool"] == "grok_bot"]
        self.assertEqual([(m["name"], m["cost"]) for m in bot_rows], [("Grok Code Fast 1", 0.6)])


class DashboardCacheLoadingTests(unittest.TestCase):
    """build_dashboard 复用主刷新留下的扫描缓存，缓存不可用时只补扫一次。"""

    def test_usable_cache_is_read_once_and_nothing_is_rescanned(self):
        ready = fresh_cache()
        with mock.patch.object(USAGE, "_load_scan_cache", return_value=ready) as load, \
                mock.patch.object(USAGE, "compute") as rescan:
            payload = USAGE.build_dashboard("7d")
        self.assertEqual(load.call_count, 1)
        rescan.assert_not_called()
        self.assertEqual((payload["daily"], payload["models"]), ([], []))
        self.assertEqual(payload["wrapped"]["period"], "7d")

    def test_dirty_cache_triggers_exactly_one_scan_then_rereads(self):
        stale = {"v": USAGE._SCAN_CACHE_VERSION, "_dirty": True}
        with mock.patch.object(USAGE, "_load_scan_cache",
                               side_effect=[stale, fresh_cache()]) as load, \
                mock.patch.object(USAGE, "compute") as rescan:
            payload = USAGE.build_dashboard("all")
        self.assertEqual(load.call_count, 2)
        rescan.assert_called_once_with()
        self.assertEqual(payload["daily"], [])
        self.assertEqual(payload["wrapped"]["period"], "all")

    def test_scan_cache_is_saved_in_one_atomic_write_and_reads_back(self):
        payload = "y" * 80_000
        with tempfile.TemporaryDirectory() as root:
            target = Path(root, "scan-cache.json")
            cache = {"v": USAGE._SCAN_CACHE_VERSION, "_keys": set(), "_dirty": True,
                     "big_blob": payload, "nested": {"a": [1, 2, 3]}}
            # 逐段 json.dump 会在中途崩溃时留下半个文件；必须整体编码后一次写入。
            no_streaming = AssertionError("扫描缓存不该用 json.dump 流式写")
            with mock.patch.object(USAGE, "_SCAN_CACHE_FILE", str(target)), \
                    mock.patch.object(USAGE.json, "dump", side_effect=no_streaming):
                USAGE._save_scan_cache(cache)
                stored, _meta = USAGE._read_scan_cache_file()
                temp_files = sorted(p.name for p in Path(USAGE._scan_shard_dir()).iterdir()
                                    if p.name.startswith("."))
        self.assertEqual(stored["v"], USAGE._SCAN_CACHE_VERSION)
        self.assertEqual(stored["big_blob"], payload)
        self.assertEqual(stored["nested"], {"a": [1, 2, 3]})
        self.assertEqual(temp_files, [], "临时文件应已被原子替换或清理")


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
