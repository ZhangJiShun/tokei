"""Grok Bot：直接测新采集器——本机会话快照的活动量、额度换算与缓存、后台助手、用量事件存档、账单导出。

涉及的模块：collector/tools/grok_bot.py、collector/quotas/grok_bot.py、grok_bot_helper.py、
collector/grok_bot_import.py、collector/core/provider_days.py。全部用临时 HOME，助手是测试自己写的假脚本，
不碰钥匙串、不联网、不读真实 ~/.tokei。
"""

import csv
import io
import json
import os
import subprocess
import sys
import time
import unittest
from datetime import date, datetime, timedelta
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "collector"))

from collector import grok_bot_import  # noqa: E402
from collector.commands import daily  # noqa: E402
from collector.commands.inputs import Inputs, gather  # noqa: E402
from collector.core import provider_days  # noqa: E402
from collector.core.timeutil import Ranges  # noqa: E402
from collector.quotas import common, cursor, grok_bot, grok_bot_helper as helper  # noqa: E402
from collector.quotas.context import Context  # noqa: E402
from collector.tools import grok_bot as grok_bot_tool  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402

ACCOUNT = "b" * 64
ROOT_NAME = "sand-client-persistence"


class FixedContext(Context):
    def __init__(self, env, moment):
        super().__init__(env=env)
        self.moment = moment

    def now(self):
        return self.moment


class GrokBotCase(CollectorTestCase):
    """临时 HOME 里放好账号目录文件和授权标记，ctx() 给固定时钟的上下文。"""

    def setUp(self):
        super().setUp()
        # 固定的“现在”：2026-12-15 12:00（上海时区）
        self.now = datetime(2026, 12, 15, 12, 0).astimezone().replace(microsecond=0)
        self.today = self.now.date()
        self.secrets = os.path.join(self.work, "sand-secrets.json")
        self.write_secrets(ACCOUNT)
        self.marker_file = os.path.join(self.work, "authorized")
        self.write_marker()
        os.makedirs(os.path.join(self.home, ".tokei"), exist_ok=True)

    def write_secrets(self, account):
        accounts = {account: {"cursor-access-token": "ciphertext"}} if account else {}
        with open(self.secrets, "w", encoding="utf-8") as handle:
            json.dump({"cursor-accounts": json.dumps({"active": account, "accounts": accounts})}, handle)

    def write_marker(self):
        with open(self.marker_file, "w", encoding="utf-8") as handle:
            handle.write("authorized\n")

    def env(self, **extra):
        values = {"HOME": self.home, "PATH": "/usr/bin:/bin", "TOKEI_GROK_BOT_QUOTA": "1",
                  "TOKEI_GROK_BOT_SECRETS": self.secrets, "TOKEI_GROK_BOT_AUTH_MARKER": self.marker_file}
        values.update(extra)
        return values

    def ctx(self, **extra):
        return FixedContext(self.env(**extra), self.now.timestamp())

    def marker(self, generation=None):
        return common.marker("grok-bot-account-v1", ACCOUNT,
                             generation if generation is not None else helper.authorization_generation(self.ctx()))

    def write_blob(self, folder, name, value):
        os.makedirs(folder, exist_ok=True)
        with open(os.path.join(folder, name), "w", encoding="utf-8") as handle:
            json.dump({"schemaVersion": 1, "value": value}, handle)

    def sand_payload(self, usage_events=None, quota_fetched=True, usage_fetched=True, **extra):
        payload = {"quotaFetched": quota_fetched, "usageFetched": usage_fetched,
                   "updated": int(self.now.timestamp())}
        if quota_fetched:
            payload["sandUsage"] = {"hasNonZeroIncludedLimit": True, "usagePercent": 25}
        if usage_events is not None:
            payload["usageEventsDisplay"] = usage_events
        payload.update(extra)
        return payload

    def event(self, tokens_in=100, tokens_out=20, when=None, model="grok-bot-default", **usage):
        moment = when or self.now
        return {"timestamp": str(int(moment.timestamp() * 1000)), "model": model,
                "tokenUsage": {"inputTokens": tokens_in, "outputTokens": tokens_out, **usage}}

    def reap(self):
        for pid, process in list(helper._PROCESSES.items()):
            try:
                process.wait(5)
            except Exception:
                pass
            helper._PROCESSES.pop(pid, None)


class GrokBotTests(GrokBotCase):
    # ---- 本机会话快照
    def test_local_snapshots_count_activity_without_inventing_tokens(self):
        base_ms = int(datetime(2026, 12, 15, 10, 0).astimezone().timestamp() * 1000)
        entries = [
            {"id": "u1", "kind": "message", "role": "user", "requestId": "r1", "timestampMs": base_ms},
            {"id": "a1", "kind": "send-message", "requestId": "r1", "timestampMs": base_ms + 1_000,
             "message": {"type": "text", "content": "one"}},
            {"id": "a2", "kind": "send-message", "requestId": "r1", "timestampMs": base_ms + 2_000,
             "message": {"type": "connector"}},
            {"id": "a3", "kind": "send-message", "requestId": "r1", "timestampMs": base_ms + 3_000,
             "message": {"type": "text", "content": "two"}},
            {"id": "u2", "kind": "message", "role": "user", "requestId": "r2", "timestampMs": base_ms + 400_000},
            {"id": "a4", "kind": "send-message", "requestId": "r2", "timestampMs": base_ms + 401_000,
             "message": {"type": "text", "content": "three"}},
        ]
        root = os.path.join(self.work, "blobs")
        self.write_blob(root, "transcript.blob", {"entries": entries})
        self.write_blob(root, "transcript-copy.blob", {"entries": entries})
        self.write_blob(root, "roster.blob", {"rows": [{"id": "agent-1", "path": "/tmp/grok-project",
                                                        "newestEntryId": "a4"}]})
        with open(os.path.join(root, "broken.blob"), "w", encoding="utf-8") as handle:
            handle.write("not json")
        os.environ["TOKEI_GROK_BOT_DIR"] = root

        result = grok_bot_tool.scan(self.book, self.ranges, cache_dir=self.cache)
        again = grok_bot_tool.scan(self.book, self.ranges, cache_dir=self.cache)

        today = result["ranges"]["today"]
        self.assertEqual((today["sessions"], today["turns"], today["calls"], today["tools"], today["duration"]),
                         (1, 2, 2, 1, 4))
        self.assertEqual((today["in"], today["out"]), (0, 0))
        self.assertNotIn("tokens", today)
        self.assertEqual(result["days"]["2026-12-15"]["sessions"], ["agent-1"])   # 副本不另算一个会话
        self.assertEqual(again, result)
        # 缓存里不留花名册里的项目路径
        stored = ""
        for folder, _dirs, names in os.walk(self.cache):
            for name in names:
                with open(os.path.join(folder, name), encoding="utf-8", errors="ignore") as handle:
                    stored += handle.read()
        self.assertNotIn("grok-project", stored)

    # ---- 额度换算
    def test_quota_is_split_from_sand_usage(self):
        start = self.now
        reset = start + timedelta(days=7)
        quota = grok_bot.normalize_sand({
            "hasNonZeroIncludedLimit": True, "usagePercent": 12.5,
            "currentPeriodStart": int(start.timestamp()), "nextResetTimestampUtc": int(reset.timestamp()),
            "grokPlanLabel": "X Premium+"}, 1_800_000_000)

        self.assertTrue(quota["available"])
        self.assertEqual(quota["plan"], "X Premium+")
        self.assertEqual(quota["windows"][0]["used_pct"], 12.5)
        self.assertEqual(quota["windows"][0]["window_minutes"], 7 * 24 * 60)
        self.assertIsNone(quota["account"])

    def test_missing_included_allowance_does_not_report_fake_quota(self):
        self.assertEqual(grok_bot.normalize_sand({"hasNonZeroIncludedLimit": False, "usagePercent": 0},
                                                 self.now.timestamp()), {})

    def test_bridge_usage_adds_official_tokens_models_and_cost(self):
        event = {"timestamp": str(int(self.now.timestamp() * 1000)), "model": "grok-code-fast-1",
                 "clientType": "sand",
                 "tokenUsage": {"inputTokens": 100, "outputTokens": 20, "cacheReadTokens": 300,
                                "cacheWriteTokens": 10, "totalCents": 1.5}}
        data = grok_bot.from_payload(self.ctx(), self.sand_payload([event, dict(event)]))

        today = data["usage"]["ranges"]["today"]
        self.assertTrue(data["available"])
        self.assertEqual(today["tokens"], 430)
        self.assertEqual(today["requests"], 1)
        self.assertEqual(today["cost"], 0.015)
        self.assertEqual(today["models"][0]["name"], "Grok Code Fast 1")
        self.assertEqual(data["usage"]["ranges"]["all"]["coverage"], "本年")

    def test_bridge_usage_is_kept_when_quota_is_unavailable(self):
        payload = {"quotaFetched": False, "usageFetched": True,
                   "usageEventsDisplay": [self.event(10, 5, model="grok-code-fast-1")]}
        data = grok_bot.from_payload(self.ctx(), payload)

        self.assertFalse(data["available"])
        self.assertEqual(data["usage"]["ranges"]["today"]["tokens"], 15)

    def test_usage_only_reply_preserves_current_quota_for_the_same_authorization(self):
        now = int(self.now.timestamp())
        old = grok_bot.normalize_sand({"usagePercent": 53, "nextResetTimestampUtc": now + 3600}, now - 60,
                                      source="grok-bot-api")
        payload = self.sand_payload([self.event(10, 5, model="grok-code-fast-1")], quota_fetched=False)
        ctx = self.ctx()
        common.save_quota(grok_bot.PROVIDER, "account-one", old, now - 60)

        result = grok_bot._use_result(ctx, payload, "account-one")
        self.assertEqual(result["windows"], old["windows"])
        self.assertTrue(result["stale"])
        self.assertEqual(result["updated"], now - 60)
        self.assertEqual(result["usage"]["ranges"]["today"]["tokens"], 15)
        self.assertEqual(common.cached_quota(grok_bot.PROVIDER, "account-one", 300, now), old)
        # 换了授权（另一个账号指纹）就不沿用别人的额度
        self.assertFalse(grok_bot._use_result(ctx, payload, "another-account")["available"])
        common.save_quota(grok_bot.PROVIDER, "account-one", old, now)
        no_limit = {**payload, "quotaFetched": True, "sandUsage": {"hasNonZeroIncludedLimit": False}}
        self.assertFalse(grok_bot._use_result(ctx, no_limit, "account-one").get("available"))

    def test_provider_scan_uses_native_grok_bot_without_cursor_login(self):
        native = {"available": True, "windows": [], "source": "grok-bot-api"}
        ctx = self.ctx(TOKEI_CURSOR_QUOTA="0")
        with mock.patch.object(grok_bot, "native_quota", return_value=native) as native_quota, \
                mock.patch.object(cursor, "session") as session, \
                mock.patch.object(cursor, "fetch_quota") as fetch_cursor:
            self.assertEqual(grok_bot.fetch(ctx), native)
        native_quota.assert_called_once_with(ctx)
        session.assert_not_called()
        fetch_cursor.assert_not_called()

    def test_native_grok_bot_login_is_preferred_and_cached(self):
        reset = self.now + timedelta(days=7)
        payload = {"hasNonZeroIncludedLimit": True, "usagePercent": 37.5,
                   "nextResetTimestampUtc": int(reset.timestamp()), "grokPlanLabel": "X Premium+"}
        ctx = self.ctx()
        with mock.patch.object(helper, "poll", return_value=payload) as poll, \
                mock.patch.object(helper, "start") as start, \
                mock.patch.object(cursor, "session") as session:
            first = grok_bot.native_quota(ctx)
            second = grok_bot.native_quota(ctx)

        self.assertEqual(first["windows"][0]["used_pct"], 37.5)
        self.assertEqual(first["source"], "grok-bot-api")
        self.assertEqual(second, first)
        poll.assert_called_once_with(ctx, self.marker())
        start.assert_not_called()
        session.assert_not_called()

    def test_active_account_id_comes_from_plaintext_account_index(self):
        account_id = "b" * 64
        with open(self.secrets, "w", encoding="utf-8") as handle:
            json.dump({"cursor-accounts": json.dumps({
                "active": account_id, "accounts": {account_id: {"cursor-access-token": "ciphertext"}}})}, handle)
        self.assertEqual(grok_bot.active_account(self.ctx()), account_id)
        # 账号目录里没有这个活跃账号、或不是 64 位十六进制，都不认
        self.write_secrets(None)
        self.assertIsNone(grok_bot.active_account(self.ctx()))
        with open(self.secrets, "w", encoding="utf-8") as handle:
            json.dump({"cursor-accounts": json.dumps({"active": "short", "accounts": {"short": {}}})}, handle)
        self.assertIsNone(grok_bot.active_account(self.ctx()))

    def test_native_auth_failure_is_backed_off_for_five_minutes(self):
        ctx = self.ctx()
        with mock.patch.object(helper, "poll", return_value=None) as poll, \
                mock.patch.object(cursor, "session") as session:
            self.assertEqual(grok_bot.native_quota(ctx), {})
            self.assertEqual(grok_bot.native_quota(ctx), {})
        poll.assert_called_once_with(ctx, self.marker())
        session.assert_not_called()

    def test_recent_usage_cache_survives_missing_authorization_marker(self):
        cached = grok_bot.from_payload(self.ctx(), self.sand_payload([self.event(100, 20)]))
        common.save_quota(grok_bot.PROVIDER, "old-marker", cached, self.now.timestamp())
        os.remove(self.marker_file)
        quota = grok_bot.native_quota(self.ctx())

        self.assertTrue(quota["stale"])
        self.assertEqual(quota["source"], "cache")
        self.assertEqual(quota["usage"]["ranges"]["today"]["tokens"], 120)

    def test_historical_usage_has_no_quota_expiry(self):
        cached = grok_bot.from_payload(
            self.ctx(), self.sand_payload([self.event(100, 20)], updated=int(self.now.timestamp()) - 2 * 3600))
        common.save_quota(grok_bot.PROVIDER, "old-marker", cached, self.now.timestamp() - 400 * 24 * 3600)
        os.remove(self.marker_file)
        quota = grok_bot.native_quota(self.ctx())

        self.assertFalse(quota["available"])
        self.assertEqual(quota["windows"], [])
        self.assertTrue(quota["stale"])
        self.assertEqual(quota["usage"]["ranges"]["today"]["tokens"], 120)

    def test_missing_authorization_marker_never_launches_a_helper(self):
        os.remove(self.marker_file)
        ctx = self.ctx()
        ctx.run = mock.Mock(side_effect=AssertionError("must not run any command"))
        with mock.patch.object(helper, "poll") as poll, mock.patch.object(helper, "start") as start, \
                mock.patch.object(helper, "_spawn") as spawn, mock.patch.object(cursor, "session") as session:
            for _ in range(3):
                self.assertEqual(grok_bot.native_quota(ctx), {})
        for guard in (poll, start, spawn, session, ctx.run):
            guard.assert_not_called()

    def test_missing_account_does_not_probe_other_keychain_credentials(self):
        self.write_secrets(None)
        ctx = self.ctx()
        ctx.run = mock.Mock(side_effect=AssertionError("must not run any command"))
        with mock.patch.object(helper, "poll") as poll, mock.patch.object(helper, "_spawn") as spawn, \
                mock.patch.object(cursor, "session") as session:
            self.assertEqual(grok_bot.native_quota(ctx), {})
        for guard in (poll, spawn, session, ctx.run):
            guard.assert_not_called()

    def test_blocked_legacy_helper_keeps_history_without_starting_any_helper(self):
        cached = grok_bot.from_payload(self.ctx(), self.sand_payload([self.event(100, 20)]))
        common.save_quota(grok_bot.PROVIDER, self.marker(), cached, self.now.timestamp())
        ctx = self.ctx(TOKEI_GROK_BOT_HELPER_BLOCKED="1")
        ctx.run = mock.Mock(side_effect=AssertionError("must not run any command"))
        with mock.patch.object(helper, "poll") as poll, mock.patch.object(helper, "_spawn") as spawn, \
                mock.patch.object(cursor, "session") as session:
            for _ in range(3):
                quota = grok_bot.native_quota(ctx)
                self.assertTrue(quota["stale"])
                self.assertEqual(quota["usage"], cached["usage"])
            self.assertIsNone(helper.helper_path(ctx))
        for guard in (poll, spawn, session, ctx.run):
            guard.assert_not_called()

    def test_confirmed_empty_native_quota_does_not_fall_back_to_cursor(self):
        payload = {"hasNonZeroIncludedLimit": False, "usagePercent": 0}
        ctx = self.ctx()
        with mock.patch.object(helper, "poll", return_value=payload) as poll, \
                mock.patch.object(cursor, "session") as session:
            self.assertEqual(grok_bot.native_quota(ctx), {})
            self.assertEqual(grok_bot.native_quota(ctx), {})
        poll.assert_called_once_with(ctx, self.marker())
        session.assert_not_called()

    def test_quota_failure_uses_one_hour_stale_cache(self):
        # Cursor 用同一个账号登录时会顺手把 Grok Bot 额度存进缓存（用 Cursor 凭据的指纹）；
        # Grok Bot 自己拿不到时，1 小时内的那份当过期兜底
        cached = {"available": True, "plan": None, "account": None, "windows": [
            common.window("grok-bot-period", "本周期额度", 20, self.now.timestamp() + 86400, 10080)],
            "details": [], "source": "cursor-sand-api", "updated": int(self.now.timestamp()) - 600, "stale": False}
        cursor_marker = common.marker("cursor-usage-v1", "cursor-marker")
        common.save_quota(grok_bot.PROVIDER, cursor_marker, cached, self.now.timestamp() - 10 * 60)
        os.remove(self.marker_file)
        quota = grok_bot.native_quota(self.ctx())

        self.assertTrue(quota["stale"])
        self.assertEqual(quota["source"], "cache")
        self.assertEqual(quota["windows"][0]["used_pct"], 20)
        # 超过 1 小时就不再兜底
        common.save_quota(grok_bot.PROVIDER, cursor_marker, cached, self.now.timestamp() - 2 * 3600)
        self.assertEqual(grok_bot.native_quota(self.ctx()), {})


class GrokBotBackgroundHelperTests(GrokBotCase):
    """助手拉全年用量可能要一分多钟：放到后台跑，不拖住刷新，也不因超时丢结果。"""

    PAYLOAD = {"quotaFetched": True, "usageFetched": False,
               "sandUsage": {"hasNonZeroIncludedLimit": True, "usagePercent": 42}}

    def helper_script(self, delay=0.0, exit_code=0):
        script = os.path.join(self.work, "helper.sh")
        counter = os.path.join(self.work, "runs")
        with open(script, "w", encoding="utf-8") as handle:
            handle.write("#!/bin/sh\n"
                         f"echo run >> '{counter}'\n"
                         f"sleep {delay}\n"
                         f"[ {exit_code} -eq 0 ] || exit {exit_code}\n"
                         f"printf '%s' '{json.dumps(self.PAYLOAD)}'\n")
        os.chmod(script, 0o700)
        return script, counter

    def runs(self, counter):
        with open(counter, encoding="utf-8") as handle:
            return handle.read().count("run")

    def test_a_slow_helper_finishes_in_the_background_and_is_picked_up_next_round(self):
        script, counter = self.helper_script(delay=1.0)
        ctx = self.ctx(TOKEI_GROK_BOT_HELPER=script)
        self.addCleanup(self.reap)
        with mock.patch.object(helper, "WAIT", 0.2):
            first = grok_bot.native_quota(ctx)
            time.sleep(1.6)
            second = grok_bot.native_quota(ctx)
        self.assertEqual(first, {}, "当轮没跑完：先用上一次的结果（这里没有）")
        self.assertEqual(second["windows"][0]["used_pct"], 42, "下一轮取到后台跑完的结果")
        self.assertEqual(self.runs(counter), 1, "在跑的时候不重复启动")

    def test_a_fast_helper_is_still_answered_in_the_same_round(self):
        script, _ = self.helper_script(delay=0)
        ctx = self.ctx(TOKEI_GROK_BOT_HELPER=script)
        self.addCleanup(self.reap)
        with mock.patch.object(helper, "WAIT", 5):
            quota = grok_bot.native_quota(ctx)
        self.assertEqual(quota["windows"][0]["used_pct"], 42)

    def test_a_failing_helper_is_backed_off(self):
        script, counter = self.helper_script(delay=0, exit_code=2)
        ctx = self.ctx(TOKEI_GROK_BOT_HELPER=script)
        self.addCleanup(self.reap)
        with mock.patch.object(helper, "WAIT", 5):
            results = [grok_bot.native_quota(ctx), grok_bot.native_quota(ctx)]
        self.assertEqual(results, [{}, {}])
        self.assertEqual(self.runs(counter), 1, "失败后五分钟内不再启动")


class GrokBotIncrementalEventsTests(GrokBotCase):
    """用量事件按天存档，平时只拉最近两天，不再每次从年初全量拉。"""

    def ms(self, day, hour=12):
        return int(datetime(day.year, day.month, day.day, hour).timestamp() * 1000)

    def day_event(self, day, tokens, hour=12, **extra):
        event = {"timestamp": str(self.ms(day, hour)), "model": "grok-bot-default",
                 "tokenUsage": {"inputTokens": tokens, "outputTokens": 0}}
        event.update(extra)
        return event

    def payload(self, start_day, events, **extra):
        return {"quotaFetched": True, "usageFetched": True, "usageStartDate": str(self.ms(start_day, 0)),
                "usageEventsDisplay": events, "totalUsageEventsCount": len(events),
                "sandUsage": {"hasNonZeroIncludedLimit": True, "usagePercent": 10}, **extra}

    def merge(self, payload):
        return helper.merge_events(self.ctx(), payload)

    def quota(self, payload):
        return grok_bot.from_payload(self.ctx(), self.merge(payload))

    def test_a_full_fetch_then_a_two_day_fetch_keep_the_whole_year(self):
        jan1 = self.today.replace(month=1, day=1)
        days = sorted({jan1, self.today - timedelta(days=2), self.today})
        full = self.merge(self.payload(jan1, [self.day_event(day, 100) for day in days]))
        self.assertEqual(len(full["usageEventsDisplay"]), len(days))

        since = helper.events_since(self.ctx())
        self.assertEqual(since, self.ms(self.today - timedelta(days=1), 0), "从最后一天的前一天零点起补拉")
        fresh = self.merge(self.payload(self.today - timedelta(days=1), [
            self.day_event(self.today, 100), self.day_event(self.today, 50, hour=13)]))
        tokens = sum(e["tokenUsage"]["inputTokens"] for e in fresh["usageEventsDisplay"])
        self.assertEqual(tokens, 100 * (len(days) - 1) + 150, "窗口里的今天整天替换，更早的留着")

    def test_quota_only_payload_still_shows_stored_usage(self):
        self.merge(self.payload(self.today, [self.day_event(self.today, 70)]))
        merged = self.merge({"quotaFetched": True, "usageFetched": False,
                             "sandUsage": {"hasNonZeroIncludedLimit": True, "usagePercent": 15}})
        self.assertEqual(merged["usageEventsDisplay"][0]["tokenUsage"]["inputTokens"], 70, "这次没拉到用量时用存档")
        quota = grok_bot.from_payload(self.ctx(), merged)
        self.assertTrue(quota["available"])
        self.assertEqual(quota["usage_fetch"], {"status": "unavailable", "latest_day": self.today.isoformat()})

    def test_dashboard_export_restores_missing_days_without_adding_duplicate_tokens(self):
        directory = self.work
        export = os.path.join(directory, "usage.csv")
        today = self.today.isoformat()
        event_time = datetime.fromtimestamp(self.ms(self.today) / 1000).astimezone().isoformat()
        past = self.today - timedelta(days=1)
        past_time = datetime.fromtimestamp(self.ms(past) / 1000).astimezone().isoformat()
        usage = json.dumps({"prompt-text-tokens": "18", "cached-prompt-text-tokens": "70",
                            "completion-text-tokens": "9", "cache-write-text-tokens": "3"})
        bill = ["bill-1", event_time, "grok-bot", "usage", "fixture-principal", usage, "grok-bot-default",
                "fixture@example.invalid"]
        with open(export, "w", encoding="utf-8", newline="") as handle:
            writer = csv.writer(handle)
            writer.writerow(["Billing Item ID", "Event Time", "Product", "Charge Category", "Principal ID",
                             "Usage", "Model", "User Email"])
            writer.writerow(bill)
            writer.writerow(bill)
            writer.writerow(["bill-2", past_time, *bill[2:]])
            writer.writerow(["bill-3", event_time, "grok-build", *bill[3:]])

        ctx = self.ctx()
        out = io.StringIO()
        for _ in range(2):   # 重复导入不会重复计数
            self.assertEqual(grok_bot_import.run([export, today], ctx=ctx, out=out, err=io.StringIO(),
                                                 today=self.today), 0)
        self.assertEqual(json.loads(out.getvalue().splitlines()[0]),
                         {"from": today, "through": today, "days": 1, "tokens": 100, "events": 1})

        # 逐日表里只有昨天的旧合计：导出补上今天，但不写进逐日表（只在读出时并入）
        stored = {past.isoformat(): {"tokens": 42}}
        common.write_json(provider_days.file_path(), {"grok_bot": stored})
        result = {"errors": {}, "grok_bot": {"quota": {"available": True,
                                                       "usage_fetch": {"status": "unavailable"}}}}
        self.assertIsNone(provider_days.update(result, ctx, ["grok_bot"], Ranges(self.now)))
        with open(provider_days.file_path(), encoding="utf-8") as handle:
            self.assertNotIn(today, json.load(handle)["grok_bot"])
        quota = result["grok_bot"]["quota"]
        self.assertEqual(quota["usage_fetch"]["latest_day"], today)
        day = quota["usage"]["ranges"]["today"]
        self.assertEqual(quota["usage_fetch"]["latest_usage"], day)
        self.assertEqual((day["tokens"], day["in"], day["out"], day["cr"], day["cw"], day["requests"]),
                         (100, 18, 9, 70, 3, 1))
        self.assertEqual(day["models"][0]["tokens"], 100)

        # 统计页的逐日明细也认导出（经 gather 读逐日表 + 导出）
        with mock.patch.dict(os.environ, self.env()):
            inputs = gather({}, [], today=self.today)
        dashboard = daily.build_daily_costs(inputs, "all")
        self.assertTrue(any(row["tool"] == "grok_bot" and row["tokens"] == 100 for row in dashboard["models"]))
        # 逐日表里同一天的合计更大时，以逐日表为准
        merged = grok_bot_import.days_with_exports(ctx, {today: {"tokens": 120}})
        self.assertEqual(merged[today], {"tokens": 120})

        with open(grok_bot_import.export_path(ctx), encoding="utf-8") as handle:
            content = handle.read()
        for private_value in ("bill-1", "fixture-principal", "fixture@example.invalid"):
            self.assertNotIn(private_value, content)

    def test_partial_success_preserves_days_and_adds_new_rows_without_double_counting(self):
        previous = self.today - timedelta(days=1)
        common_event = self.day_event(self.today, 100, 8)
        self.merge(self.payload(previous, [self.day_event(previous, 90), common_event,
                                           self.day_event(self.today, 50, 9)]))
        old_file = helper.stored_days(self.ctx())[previous.isoformat()]
        with open(old_file, "rb") as handle:
            old_content = handle.read()
        unknown_model = self.day_event(self.today, 30, 10)
        del unknown_model["model"]
        partial = self.payload(previous, [common_event, unknown_model], totalUsageEventsCount=4)

        self.merge(partial)
        quota = self.quota(partial)

        self.assertTrue(quota["available"])
        self.assertFalse(quota["stale"])
        with open(old_file, "rb") as handle:
            self.assertEqual(handle.read(), old_content)
        self.assertEqual(quota["usage"]["ranges"]["yesterday"]["tokens"], 90)
        today = quota["usage"]["ranges"]["today"]
        self.assertEqual((today["tokens"], today["requests"]), (180, 3))
        self.assertTrue(any(m["name"] == "未知" and m["tokens"] == 30 for m in today["models"]))
        self.assertEqual(quota["usage_fetch"], {"status": "partial", "reported_events": 4, "received_events": 2,
                                                "latest_day": self.today.isoformat()})

        # 之后一次完整的回复可以更正更早的事件
        complete = self.payload(self.today, [common_event, self.day_event(self.today, 60, 9), unknown_model])
        quota = self.quota(complete)
        self.assertEqual(quota["usage"]["ranges"]["today"]["tokens"], 190)
        self.assertEqual(quota["usage_fetch"]["status"], "complete")

    def test_partial_reply_cannot_overwrite_full_totals_saved_by_an_older_scan(self):
        previous = self.today - timedelta(days=1)
        full = self.payload(previous, [self.day_event(previous, 100), self.day_event(previous, 50, 13)])
        cached_quota = grok_bot.from_payload(self.ctx(), full)   # 没经过存档：事件存档此时是空的
        common.write_json(provider_days.file_path(), {"grok_bot": cached_quota["usage"]["days"]})
        self.assertFalse(helper.stored_days(self.ctx()), "the event archive is already missing")
        partial = self.payload(previous, [full["usageEventsDisplay"][0]], totalUsageEventsCount=2)
        result = {"errors": {}, "grok_bot": {"quota": self.quota(partial)}}
        ranges = Ranges(self.now)

        provider_days.update(result, self.ctx(), ["grok_bot"], ranges)

        day = result["grok_bot"]["quota"]["usage"]["ranges"]["yesterday"]
        self.assertEqual((day["tokens"], day["requests"]), (150, 2))
        self.assertEqual(result["grok_bot"]["quota"]["usage_fetch"]["status"], "partial")

        # 昨天的存档里仍只有一条事件：今天的完整回复不能把昨天已存的合计压低
        complete = self.payload(self.today, [self.day_event(self.today, 20)])
        result = {"errors": {}, "grok_bot": {"quota": self.quota(complete)}}
        provider_days.update(result, self.ctx(), ["grok_bot"], ranges)
        usage = result["grok_bot"]["quota"]["usage"]["ranges"]
        self.assertEqual(usage["today"]["tokens"], 20)
        self.assertEqual(usage["yesterday"]["tokens"], 150)

    def test_fresh_quota_distinguishes_complete_empty_from_missing_detail(self):
        for reported, expected in ((0, "complete"), (287, "partial")):
            with self.subTest(reported=reported):
                reply = dict(self.payload(self.today, []), totalUsageEventsCount=reported)
                quota = self.quota(reply)
                self.assertTrue(quota["available"])
                self.assertNotIn("usage", quota)
                self.assertEqual(quota["usage_fetch"]["status"], expected)
                self.assertEqual(quota["usage_fetch"]["received_events"], 0)
                self.assertEqual(quota["usage_fetch"]["reported_events"], reported)

    def test_initial_backfill_accepts_the_reported_seventeen_megabyte_result(self):
        path, state = helper.files()
        payload = self.payload(self.today, [self.day_event(self.today, 123)])
        raw = json.dumps(payload).encode("utf-8")
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as handle:
            handle.write(raw.ljust(17_378_979, b" "))
        common.write_json(state, {"marker": "fixture", "done": False})
        self.assertEqual(helper.take_result(self.ctx(), "fixture"), payload)
        self.assertFalse(os.path.exists(path))
        self.assertTrue(common.load_json(state, {})["done"])

    def test_oversize_backfill_retries_recent_usage_for_the_same_authorization(self):
        path, state = helper.files()
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as handle:
            handle.write(b"x" * 1025)
        common.write_json(state, {"marker": "fixture", "done": False})
        ctx = self.ctx(TOKEI_GROK_BOT_HELPER=os.path.join(self.work, "fixture-helper"))
        with open(os.path.join(self.work, "fixture-helper"), "w", encoding="utf-8") as handle:
            handle.write("#!/bin/sh\n")
        os.chmod(os.path.join(self.work, "fixture-helper"), 0o700)
        with mock.patch.object(helper, "MAX_RESULT_BYTES", 1024):
            self.assertIsNone(helper.take_result(ctx, "fixture"))
        start = max(self.today - timedelta(days=1), self.today.replace(month=1, day=1))
        expected = self.ms(start, 0)
        self.assertEqual(common.load_json(state, {})["minimum_start"], expected)
        self.addCleanup(helper._PROCESSES.pop, 123, None)
        with mock.patch.object(helper, "_spawn", return_value=mock.Mock(pid=123)) as launch:
            self.assertEqual(helper.start(ctx, "fixture"), (True, True))
            self.assertEqual(launch.call_args.args[0][-2], str(expected))
            self.assertEqual(helper.start(ctx, "other-account"), (True, True))
            self.assertEqual(launch.call_args.args[0][-2], "")

    def test_last_years_files_are_removed(self):
        directory = helper.events_dir()
        os.makedirs(directory)
        old = os.path.join(directory, f"{self.today.year - 1}-12-31.json")
        with open(old, "w", encoding="utf-8") as handle:
            handle.write("[]")
        self.merge(self.payload(self.today, [self.day_event(self.today, 1)]))
        self.assertFalse(os.path.exists(old))

    def test_the_helper_is_asked_only_for_recent_days(self):
        self.merge(self.payload(self.today, [self.day_event(self.today, 1)]))
        args_file = os.path.join(self.work, "args")
        script = os.path.join(self.work, "helper.sh")
        with open(script, "w", encoding="utf-8") as handle:
            handle.write(f"#!/bin/sh\necho \"$@\" > '{args_file}'\nexit 2\n")
        os.chmod(script, 0o700)
        ctx = self.ctx(TOKEI_GROK_BOT_HELPER=script)
        self.addCleanup(self.reap)
        running, started = helper.start(ctx, "marker")
        for _ in range(100):
            if os.path.exists(args_file) and os.path.getsize(args_file):
                break
            time.sleep(0.05)
        self.assertTrue(running and started)
        with open(args_file, encoding="utf-8") as handle:
            self.assertEqual(handle.read().split(),
                             ["--grok-bot-data-json", "--since", str(helper.events_since(ctx))])

    def test_take_result_preserves_file_when_marker_mismatches(self):
        result_path, state_path = helper.files()
        os.makedirs(os.path.dirname(result_path), exist_ok=True)
        common.write_json(state_path, {"marker": "acct-A", "pid": 123, "started": 100})
        common.write_json(result_path, {"usageFetched": True, "usageEventsDisplay": []})

        self.assertIsNone(helper.take_result(self.ctx(), "acct-B"))
        self.assertTrue(os.path.exists(result_path))

        got = helper.take_result(self.ctx(), "acct-A")
        self.assertEqual(got, {"usageFetched": True, "usageEventsDisplay": []})
        self.assertFalse(os.path.exists(result_path))

    def test_helper_reaps_crashed_child_without_waiting_full_timeout(self):
        script = os.path.join(self.work, "crash.sh")
        with open(script, "w", encoding="utf-8") as handle:
            handle.write("#!/bin/sh\nexit 1\n")
        os.chmod(script, 0o700)
        ctx = self.ctx(TOKEI_GROK_BOT_HELPER=script)
        self.addCleanup(self.reap)
        started_at = time.monotonic()
        with mock.patch.object(helper, "WAIT", 5.0):
            got = helper.poll(ctx, "m-crash")
        self.assertIsNone(got)
        self.assertLess(time.monotonic() - started_at, 2.0)

    def test_helper_takes_result_written_just_before_exit(self):
        expected = {"usageFetched": True, "usageEventsDisplay": []}
        with mock.patch.object(helper, "start", return_value=(True, True)), \
                mock.patch.object(helper, "running", return_value=False), \
                mock.patch.object(helper, "take_result", side_effect=[None, None, expected]), \
                mock.patch.object(helper, "_sleep"):
            got = helper.poll(self.ctx(), "m-race")
        self.assertEqual(got, expected)


if __name__ == "__main__":
    unittest.main()
