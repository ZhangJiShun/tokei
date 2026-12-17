"""Codex 额度：读数换算、实时额度缓存与退避、重置之后的用量、第三方 provider。

照新采集器 collector/quotas/codex.py 的行为写；联网用 codex_support.FakeCtx（固定时间、按网址应答）。
"""

import builtins, http.server, json, os, threading, unittest
import datetime as dt
import unittest.mock as mock
import codex_support as cs
from codex_support import CodexTestCase, FakeCtx, QuotaTestCase, TOKEN_AUTH
from collector.core import paths
from collector.quotas import codex as quota
from collector.quotas import common
from collector.quotas.context import Context
class QuotaValuesTests(unittest.TestCase):
    def test_old_layout_primary_is_the_5h_window_and_secondary_the_week(self):
        limits = {"primary": {"used_percent": 25.0, "window_minutes": 300, "resets_at": 200},
                  "secondary": {"used_percent": 40.0, "window_minutes": 10080, "resets_at": 300}}
        self.assertEqual(quota.windows(limits, 100),
                         {"p5": 25.0, "pw": 40.0, "r5": 200, "rw": 300, "p5_stale": False, "pw_stale": False})
    def test_a_lone_weekly_primary_leaves_the_5h_blank(self):
        limits = {"primary": {"used_percent": 1.0, "window_minutes": 10080, "resets_at": 300}, "secondary": None}
        self.assertEqual(quota.windows(limits, 100),
                         {"p5": None, "pw": 1.0, "r5": None, "rw": 300, "p5_stale": False, "pw_stale": False})
    def test_an_elapsed_window_with_no_usage_reads_as_zero_after_the_reset(self):
        limits = {"primary": {"used_percent": 90.0, "window_minutes": 10080, "resets_at": 99}}
        self.assertEqual(quota.windows(limits, 100, consumed={"pw": 0}),
                         {"p5": None, "pw": 0.0, "r5": None, "rw": None, "p5_stale": False, "pw_stale": False})
    def test_an_elapsed_window_that_still_shows_usage_is_marked_stale(self):
        limits = {"primary": {"used_percent": 90.0, "window_minutes": 10080, "resets_at": 99}}
        self.assertEqual(quota.windows(limits, 100, consumed={"pw": 12345}),
                         {"p5": None, "pw": 90.0, "r5": None, "rw": 99, "p5_stale": False, "pw_stale": True})
    def test_an_elapsed_window_without_consumption_data_is_marked_stale(self):
        limits = {"primary": {"used_percent": 90.0, "window_minutes": 10080, "resets_at": 99}}
        self.assertEqual(quota.windows(limits, 100, consumed=None),
                         {"p5": None, "pw": 90.0, "r5": None, "rw": 99, "p5_stale": False, "pw_stale": True})
class LiveQuotaTests(QuotaTestCase):
    PAYLOAD = {"rate_limit": {"primary_window": {"used_percent": 25, "limit_window_seconds": 604800, "reset_at": 200}}}
    def test_live_quota_refuses_a_redirect_to_another_host(self):
        """服务器把请求转去别的主机：Context.request 不跟随跳转，凭据不会被带过去。"""
        seen = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                seen.append((self.path, self.headers.get("Authorization")))
                self.send_response(302)
                self.send_header("Location", "http://example.invalid/usage")
                self.end_headers()

            def log_message(self, *_):
                pass

        server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        response = Context({}).request(f"http://127.0.0.1:{server.server_port}/usage",
                                       headers={"Authorization": "Bearer test-token"})
        self.assertEqual(response.status, 302)
        self.assertEqual(seen, [("/usage", "Bearer test-token")], "只发了第一次请求")
        ctx = FakeCtx()
        ctx.route("wham/usage", {}, status=302)
        self.assertIsNone(quota.fetch_live(ctx, self.cred(), ctx.now_value))

    def test_live_quota_sends_credentials_with_the_request(self):
        ctx = FakeCtx(now=1_000.0)
        ctx.route("wham/usage", self.PAYLOAD)
        limits, _plan, fetched = quota.fetch_live(ctx, self.cred(), 1_000.0)
        self.assertEqual(len(ctx.calls), 1)
        headers = ctx.calls[0][1]
        self.assertEqual(headers["Authorization"], "Bearer test-token")
        self.assertEqual(headers["ChatGPT-Account-Id"], "test-account")
        self.assertEqual(25.0, limits["primary"]["used_percent"])
        self.assertEqual(fetched, 1_000.0)

    def seed(self, now, limits, **extra):
        cred = self.cred()
        self.write_state(quota.LIVE_CACHE, {"fetched_at": now - 3600, "limits": limits, "plan": "pro",
                                            "account_key": cred["account"], **extra})
        return cred
    def test_after_a_recent_failure_the_still_active_official_reading_is_reused(self):
        now = 1_785_000_000.0
        limits = {"primary": {"used_percent": 69.0, "window_minutes": 10080, "resets_at": int(now + 3 * 86400)}}
        cred = self.seed(now, limits, last_failure_at=now)
        ctx = FakeCtx(now=now)
        cached, plan, fetched = quota.fetch_live(ctx, cred, now)
        self.assertEqual(ctx.calls, [])
        self.assertEqual((cached["primary"]["used_percent"], plan, fetched), (69.0, "pro", now - 3600))
    def test_after_a_recent_failure_a_reading_from_before_the_reset_is_dropped(self):
        now = 1_785_000_000.0
        limits = {"primary": {"used_percent": 69.0, "window_minutes": 10080, "resets_at": int(now - 1)}}
        cred = self.seed(now, limits, last_failure_at=now)
        self.assertIsNone(quota.fetch_live(FakeCtx(now=now), cred, now))
    def test_the_official_reading_cache_belongs_to_one_codex_account(self):
        now = 1_785_000_000.0
        limits = {"primary": {"used_percent": 69.0, "window_minutes": 10080, "resets_at": int(now + 3600)}}
        self.seed(now, limits, last_failure_at=now)
        other = self.cred(account_id="current-account")   # 缓存属于 test-account
        self.assertIsNone(quota.fetch_live(FakeCtx(now=now), other, now))
    def test_a_newer_local_snapshot_beats_an_older_official_reading(self):
        now = 1_785_000_000.0
        official = {"limit_id": "codex", "plan_type": "pro",
                    "primary": {"used_percent": 10.0, "window_minutes": 300, "resets_at": int(now + 3600)}}
        self.codex_file("auth.json", TOKEN_AUTH)
        self.seed(now, official, fetched_at=now - 1000, auth_key=self.cred()["auth"])
        local = {"limit_id": "codex", "plan_type": "pro",
                 "primary": {"used_percent": 77.0, "window_minutes": 300, "resets_at": int(now + 3600)}}
        iso = lambda t: dt.datetime.fromtimestamp(t).astimezone().isoformat()
        for log_time, expect in ((now - 1001, 10.0), (now - 999, 77.0)):
            ctx = FakeCtx(now=now)
            ctx.tools = {"codex": {"_quota_inputs": {"limits": {"codex": [iso(log_time), local]}, "days": {}}}}
            self.assertEqual(quota.fetch(ctx)["p5"], expect, log_time)

    def exhausted_cache(self, now, **limits_extra):
        limits = {"primary": {"used_percent": 100.0, "window_minutes": 300, "resets_at": int(now + 1800)},
                  "secondary": {"used_percent": 45.0, "window_minutes": 10080, "resets_at": int(now + 86400)},
                  **limits_extra}
        cred = self.cred()
        self.write_state(quota.LIVE_CACHE, {"fetched_at": now - 600, "limits": limits, "plan": "plus",
                                            "account_key": cred["account"], "auth_key": cred["auth"]})
        return cred
    def test_exhausted_limits_stay_quiet_until_the_reset(self):
        """额度用尽且离重置仍有时长：缓存超过 5 分钟也不发网络请求。"""
        now = 1_785_000_000.0
        cred = self.exhausted_cache(now)
        ctx = FakeCtx(now=now)
        limits, plan, fetched = quota.fetch_live(ctx, cred, now)
        self.assertEqual(ctx.calls, [])
        self.assertEqual((limits["primary"]["used_percent"], plan, fetched), (100.0, "plus", now - 600))
    def test_exhausted_limits_are_rechecked_every_hour(self):
        """耗尽之后放慢成每小时复查一次、而不是一觉睡到重置：这样提前重置或升级套餐也能及时看见。"""
        now = 1_785_000_000.0
        limits = {"primary": {"used_percent": 100.0, "window_minutes": 300, "resets_at": int(now + 86400)}}
        self.write_state(quota.LIVE_CACHE, {"fetched_at": now, "limits": limits})
        path = self.state(quota.LIVE_CACHE)
        recheck = quota.EXHAUSTED_RECHECK
        self.assertIsNotNone(quota._cached_live(path, quota.LIVE_TTL, now + recheck - 60, None))
        self.assertIsNone(quota._cached_live(path, quota.LIVE_TTL, now + recheck + 60, None))
    def test_an_exhausted_window_cannot_hide_the_reset_of_another_one(self):
        """周额度用尽时，5h 窗口只要过了自己的重置时刻，照样要刷新。"""
        now = 1_785_000_000.0
        limits = {"primary": {"used_percent": 60.0, "resets_at": int(now - 1)},
                  "secondary": {"used_percent": 100.0, "resets_at": int(now + 86400)}}
        self.assertIsNone(quota.exhausted_until(limits, now))
        limits["primary"].update(resets_at=int(now + 60))
        self.assertEqual(quota.exhausted_until(limits, now), int(now + 86400))
    def test_exhausted_limits_refresh_as_soon_as_the_reset_time_arrives(self):
        now = 1_785_000_000.0
        cred = self.cred()
        old = {"primary": {"used_percent": 100.0, "window_minutes": 300, "resets_at": int(now - 1)}}
        self.write_state(quota.LIVE_CACHE, {"fetched_at": now - 900, "limits": old, "plan": "plus",
                                            "account_key": cred["account"], "auth_key": cred["auth"]})
        ctx = FakeCtx(now=now)
        ctx.route("wham/usage", {"rate_limit": {"primary_window": {
            "used_percent": 0.0, "limit_window_seconds": 18000, "reset_at": int(now + 18000)}},
            "plan_type": "plus"})
        limits, _plan, _fetched = quota.fetch_live(ctx, cred, now)
        self.assertEqual(len(ctx.calls), 1)
        self.assertEqual(0.0, limits["primary"]["used_percent"])
    def test_exhausted_limits_with_credits_left_keep_the_normal_refresh_rhythm(self):
        """有正余额 Credits 可供调用，不视为彻底耗尽：照常 5 分钟刷新。"""
        now = 1_785_000_000.0
        cred = self.cred()
        cached = {"primary": {"used_percent": 100.0, "window_minutes": 300, "resets_at": int(now + 1800)},
                  "credits": {"has_credits": True, "balance": "25.0"}}
        self.write_state(quota.LIVE_CACHE, {"fetched_at": now - 900, "limits": cached, "plan": "plus",
                                            "account_key": cred["account"], "auth_key": cred["auth"]})
        ctx = FakeCtx(now=now)
        ctx.route("wham/usage", {"rate_limit": {"primary_window": {
            "used_percent": 100.0, "limit_window_seconds": 18000, "reset_at": int(now + 1500)}},
            "credits": {"has_credits": True, "balance": "24.0"}, "plan_type": "plus"})
        quota.fetch_live(ctx, cred, now)
        self.assertEqual(len(ctx.calls), 1)
def epoch_of(year, month, day, hour=0, minute=0):
    return int(dt.datetime(year, month, day, hour, minute).timestamp())
class UsedSinceTests(unittest.TestCase):
    def days(self) -> dict:
        boundary, later = [0] * 24, [0] * 24
        boundary[3], boundary[9], later[1] = 40, 80, 230
        return {"2026-08-09": {"in": 500, "out": 50, "hours": [0] * 24},
                "2026-08-10": {"in": 100, "out": 20, "hours": boundary},
                "2026-08-11": {"in": 200, "out": 30, "hours": later}}
    def test_the_day_of_the_reset_counts_only_from_the_reset_hour(self):
        self.assertEqual(quota.used_since(self.days(), epoch_of(2026, 8, 10, 6)), 310)
    def test_a_reset_at_midnight_counts_the_whole_day(self):
        self.assertEqual(quota.used_since(self.days(), epoch_of(2026, 8, 10)), 350)
    def test_a_reset_still_ahead_reports_no_usage(self):
        self.assertEqual(quota.used_since(self.days(), epoch_of(2026, 8, 12)), 0)
    def test_without_hour_buckets_the_reset_day_counts_in_full(self):
        ledger_days = self.days()
        del ledger_days["2026-08-10"]["hours"]
        self.assertEqual(quota.used_since(ledger_days, epoch_of(2026, 8, 10, 6)), 350)
    def test_an_unknown_reset_time_is_unknown_and_not_zero(self):
        self.assertIsNone(quota.used_since(self.days(), None))
class ScanFreshnessTests(QuotaTestCase):
    RESET_HOUR = (2024, 1, 8, 2)
    def setUp(self):
        super().setUp()
        self.reset = epoch_of(*self.RESET_HOUR)
        limits = {"limit_id": "codex", "plan_type": "pro",
                  "primary": {"used_percent": 90.0, "window_minutes": 10080, "resets_at": self.reset},
                  "secondary": None}
        def stamp(hour, minute):
            return dt.datetime(2024, 1, 8, hour, minute).astimezone().isoformat()
        self.put("rollout-freshness.jsonl", cs.session_meta("freshness"),
                 cs.token_count(stamp(0, 30), (100, 80, 10, 4), (100, 80, 10, 4), rate_limits=limits),
                 cs.token_count(stamp(5, 0), (150, 120, 15, 6), (50, 40, 5, 2)))
        self.inputs = self.scan()
    def quota_at(self, now):
        ctx = FakeCtx(now=now, local_only=True)
        ctx.tools = {"codex": self.inputs}
        return quota.fetch(ctx)

    def test_scan_reports_reading_time_and_usage_since_reset(self):
        value = self.quota_at(self.reset - 60)
        self.assertEqual(value["q_updated"], epoch_of(2024, 1, 8, 0, 30))
        days = self.inputs["_quota_inputs"]["days"]["main"]
        # 重置点在 02:00，只有 05:00 那笔（50 输入 + 5 输出）算在窗口翻篇之后
        self.assertEqual(quota.used_since(days, self.reset), 55)

    def test_expired_reading_with_usage_is_reported_stale(self):
        value = self.quota_at(self.reset + 3600)
        self.assertTrue(value["pw_stale"])
        self.assertEqual(value["pw"], 90.0)
        self.assertEqual(value["rw"], self.reset)

    def test_updated_at_staleness_respects_normal_and_exhausted_ttls(self):
        now = 1_800_000_000
        limits = {"primary": {"used_percent": 50.0, "window_minutes": 300, "resets_at": now + 10_000},
                  "secondary": {"used_percent": 100.0, "window_minutes": 10080, "resets_at": now + 100_000}}
        fresh = quota.windows(limits, now, updated=now - 1800)
        self.assertEqual((fresh["p5_stale"], fresh["pw_stale"]), (False, False))
        partial = quota.windows(limits, now, updated=now - 1801)
        self.assertEqual((partial["p5_stale"], partial["pw_stale"]), (True, False))
        both = quota.windows(limits, now, updated=now - 3601)
        self.assertEqual((both["p5_stale"], both["pw_stale"]), (True, True))

class CustomProviderTests(QuotaTestCase):
    def setUp(self) -> None:
        super().setUp()
        self.codex_file("auth.json", TOKEN_AUTH)

    def config(self, text):
        self.codex_file("config.toml", text=text)
    def test_a_provider_named_custom_is_third_party(self):
        self.config('model_provider = "custom"\nmodel = "deepseek-v4-flash"\n')
        self.assertTrue(quota.uses_third_party_provider())
    def test_the_openai_provider_is_not_third_party(self):
        self.config('model_provider = "openai"\nmodel = "gpt-5.5"\n')
        self.assertFalse(quota.uses_third_party_provider())
    def test_no_config_file_means_not_third_party(self):
        self.assertFalse(quota.uses_third_party_provider())
    def test_a_provider_block_that_is_not_selected_stays_official(self):
        # 只准备了 provider 段、没把 model_provider 指过去的人还在用官方额度，误判会把额度卡整块藏掉
        self.config('[model_providers.packycode]\nbase_url = "https://x"\n')
        self.assertFalse(quota.uses_third_party_provider())
    def test_third_party_detection_still_works_when_tomllib_is_missing(self):
        # macOS 自带 Python 3.9 没有 tomllib：惰性导入失败时只认顶层 model_provider 一行
        self.config('model_provider = "packycode"\n[model_providers.packycode]\nbase_url = "https://x"\n')
        genuine = builtins.__import__
        def refuse_tomllib(name, *args, **kwargs):
            if name != "tomllib":
                return genuine(name, *args, **kwargs)
            raise ImportError("no tomllib on 3.9")
        with mock.patch.object(builtins, "__import__", side_effect=refuse_tomllib):
            self.assertTrue(quota.uses_third_party_provider())
    def test_live_quota_is_skipped_for_a_third_party_provider(self):
        self.config('model_provider = "custom"\n')
        self.write_state(quota.LIVE_CACHE, {"fetched_at": 1_785_000_000,
                                            "limits": {"primary": {"used_percent": 80.0}}, "plan": "pro"})
        ctx = FakeCtx()
        value = quota.fetch(ctx)
        self.assertEqual([url for url, _ in ctx.calls if "wham/usage" in url], [], "第三方 provider 不问官方额度接口")
        self.assertIsNone(value["p5"])
        self.assertFalse(os.path.exists(self.state(quota.LIVE_CACHE)), "旧的官方读数要清掉")
    def test_reset_cards_remain_for_a_third_party_provider(self):
        # 重置卡挂在 OpenAI 账号上，临时切到第三方中转不会让卡消失
        self.config('model_provider = "custom"\n')
        now = 1_785_000_000  # 固定的当前时刻
        cred = self.cred()
        self.write_state(quota.CARDS_CACHE, {"account_key": cred["account"], "auth_key": cred["auth"],
                                             "next_attempt_at": now + 3600,
                                             "cards": {"count": 1, "expires": [now + 86400], "updated": now - 60}})
        ctx = FakeCtx(now=now)
        cards = quota.fetch_reset_cards(ctx, cred, now)
        self.assertEqual(ctx.calls, [])
        self.assertEqual((cards["count"], cards["expires"]), (1, [now + 86400]))
        self.assertTrue(os.path.exists(self.state(quota.CARDS_CACHE)))
        self.assertEqual(quota.fetch(FakeCtx(now=now))["reset_cards"]["count"], 1)

    def test_parser_reads_token_count_with_ordinal_field(self):
        """自定义 provider 的日志在 timestamp 和 type 之间多一个 ordinal 字段。"""
        from collector.tools import codex
        parser = codex.FileParser("s")
        parser.feed(cs.line({"timestamp": "2026-08-07T08:00:01.000Z", "ordinal": 0, "type": "session_meta",
                             "payload": {"model": "deepseek-v4-flash"}}))
        parser.feed(cs.line({"timestamp": "2026-08-07T08:00:04.000Z", "ordinal": 18, "type": "event_msg",
                             "payload": {"type": "token_count", "info": {"last_token_usage": {
                                 "input_tokens": 1000, "cached_input_tokens": 800,
                                 "output_tokens": 200, "reasoning_output_tokens": 50}}}}))
        self.assertEqual(parser.model, "deepseek-v4-flash")
        self.assertEqual(len(parser.events), 1)
        self.assertEqual((parser.events[0][codex.MODEL], parser.events[0][codex.USAGE]),
                         ("deepseek-v4-flash", [1000, 800, 200, 50]))

    def test_parser_reads_usage_record_and_task_started_with_type_before_timestamp(self):
        from collector.tools import codex
        usage_record = json.dumps({"type": "token_usage_record", "payload": {"total_tokens": 42},
                                   "timestamp": "2026-08-07T08:00:04.000Z"}, separators=(",", ":")).encode()
        task_started = json.dumps({"type": "event_msg", "payload": {"type": "task_started", "turn_id": "t1"},
                                   "timestamp": "2026-08-07T08:00:05.000Z"}, separators=(",", ":")).encode()
        parser = codex.FileParser("s")
        parser.feed(usage_record + b"\n")
        self.assertEqual(parser.pending, [[0, 0, 0, 0]], "新式记录先记进待配对队列")
        parser.feed(task_started + b"\n")
        self.assertEqual(parser.pending, [], "新一轮开始，待配对队列清空")
        self.assertIsNotNone(parser.trigger)
        self.assertEqual(parser.events, [])
