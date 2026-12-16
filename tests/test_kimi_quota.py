"""Kimi Code 官方额度（新采集器 collector/quotas/kimi.py）：解析、缓存、以及“宁可说不知道也不谎报”的降级行为。"""
import hashlib
import json
import os
import shutil
import sys
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from collector import sync
from collector.quotas import kimi
from collector.quotas.context import Context, Response

NOW = 1765760400.0   # 固定时刻，所有时间都从它推算


def iso(dt):
    return dt.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f") + "Z"


def base_time():
    return datetime.fromtimestamp(NOW, timezone.utc)


# 取自真实响应（api.kimi.com/coding/v1/usages）：数字一律是字符串，
# 5h 窗口在 limits[] 里按 TIME_UNIT_MINUTE/300 描述，顶层 usage 不带 window。
def sample(now=None, five_used="2", sub_used="90"):
    now = now or base_time()
    return {
        "user": {"userId": "u-1", "membership": {"level": "LEVEL_INTERMEDIATE"}},
        "usage": {
            "limit": "100", "used": sub_used,
            "remaining": str(100 - int(sub_used)),
            "resetTime": iso(now + timedelta(days=1)),
        },
        "limits": [{
            "window": {"duration": 300, "timeUnit": "TIME_UNIT_MINUTE"},
            "detail": {
                "limit": "100", "used": five_used,
                "remaining": str(100 - int(five_used)),
                "resetTime": iso(now + timedelta(hours=5)),
            },
        }],
    }


def current_sample(now=None):
    now = now or base_time()
    return {
        "user": {"userId": "u-2", "membership": {"level": "LEVEL_ADVANCED"}},
        "usages": {
            "limit_5h": {
                "used_ratio": 0.25,
                "reset_time": iso(now + timedelta(hours=5)),
            },
            "limit_month_total": {
                "used_ratio": 0.75,
                "reset_time": iso(now + timedelta(days=30)),
            },
        },
    }


class KimiQuotaParseTests(unittest.TestCase):
    def test_parses_string_numbers_from_real_payload(self):
        limits = kimi.limits_from_response(sample())
        self.assertAlmostEqual(limits["five_hour"]["used_percent"], 2.0)
        self.assertAlmostEqual(limits["subscription"]["used_percent"], 90.0)
        self.assertEqual(limits["plan"], "LEVEL_INTERMEDIATE")
        self.assertEqual(limits["user_id"], "u-1")

    def test_five_hour_window_accepts_both_time_units(self):
        self.assertEqual(kimi._window_minutes(
            {"duration": 300, "timeUnit": "TIME_UNIT_MINUTE"}), 300)
        self.assertEqual(kimi._window_minutes(
            {"duration": 5, "timeUnit": "TIME_UNIT_HOUR"}), 300)
        self.assertIsNone(kimi._window_minutes(
            {"duration": 5, "timeUnit": "TIME_UNIT_UNSPECIFIED"}))

    def test_used_is_derived_when_only_remaining_is_given(self):
        slot = kimi._count_slot({"limit": "100", "remaining": "40"})
        self.assertAlmostEqual(slot["used_percent"], 60.0)

    def test_zero_limit_is_not_a_percentage(self):
        self.assertIsNone(kimi._count_slot({"limit": "0", "used": "0"}))

    def test_payload_without_any_quota_returns_none(self):
        self.assertIsNone(kimi.limits_from_response({"user": {}, "limits": []}))

    def test_parses_current_ratio_pools(self):
        limits = kimi.limits_from_response(current_sample())
        self.assertAlmostEqual(limits["five_hour"]["used_percent"], 25.0)
        self.assertAlmostEqual(limits["subscription"]["used_percent"], 75.0)
        self.assertEqual(limits["plan"], "LEVEL_ADVANCED")
        self.assertEqual(limits["user_id"], "u-2")

    def test_parses_limit_month_alias(self):
        data = current_sample()
        data["usages"]["limit_month"] = data["usages"].pop("limit_month_total")
        limits = kimi.limits_from_response(data)
        self.assertAlmostEqual(limits["subscription"]["used_percent"], 75.0)

    def test_non_five_hour_windows_are_ignored(self):
        data = sample()
        data["limits"][0]["window"] = {"duration": 1, "timeUnit": "TIME_UNIT_HOUR"}
        limits = kimi.limits_from_response(data)
        self.assertIsNone(limits["five_hour"])
        self.assertIsNotNone(limits["subscription"])


class KimiQuotaStaleTests(unittest.TestCase):
    def test_fresh_reading_is_not_stale(self):
        now = int(NOW)
        limits = kimi.limits_from_response(sample())
        values = kimi.quota_values(limits, now, now)
        self.assertFalse(values["p5_stale"])
        self.assertFalse(values["pw_stale"])
        self.assertAlmostEqual(values["p5"], 2.0)

    def test_window_rollover_marks_stale_instead_of_reporting_full(self):
        """窗口翻篇后不能显示“已回满”：Kimi 额度按次计，本机无从反推真实消耗。"""
        limits = {"five_hour": {"used_percent": 80.0, "resets_at": 1000},
                  "subscription": {"used_percent": 90.0, "resets_at": 5000}}
        values = kimi.quota_values(limits, 1900, 2000)
        self.assertTrue(values["p5_stale"])
        self.assertFalse(values["pw_stale"])
        self.assertAlmostEqual(values["p5"], 80.0)

    def test_old_reading_marks_stale_even_inside_window(self):
        now = 100000
        old = now - kimi.STALE_AFTER - 1
        limits = {"five_hour": {"used_percent": 10.0, "resets_at": now + 3600},
                  "subscription": {"used_percent": 20.0, "resets_at": now + 86400}}
        values = kimi.quota_values(limits, old, now)
        self.assertTrue(values["p5_stale"])
        self.assertTrue(values["pw_stale"])

    def test_missing_quota_is_not_stale(self):
        values = kimi.quota_values(None, 1, 1000)
        self.assertFalse(values["p5_stale"])
        self.assertIsNone(values["p5"])


class FakeContext(Context):
    """时间固定；请求按 handler 应答并记下来，绝不联网。"""

    def __init__(self, env, handler=None):
        super().__init__(env=env)
        self.handler = handler
        self.requests = []

    def now(self):
        return NOW

    def request(self, url, *, method="GET", headers=None, body=None, timeout=5, max_bytes=1 << 20,
                insecure_loopback_tls=False):
        self.requests.append({"url": url, "headers": dict(headers or {})})
        if self.handler is None:
            raise AssertionError("不该发请求: " + url)
        return self.handler(url)


def ok(data):
    payload = json.dumps(data).encode()
    return lambda url: Response(200, {}, payload)


class KimiQuotaFetchTests(unittest.TestCase):
    def setUp(self):
        self.home = tempfile.mkdtemp(prefix="kimi-quota-")
        self.addCleanup(shutil.rmtree, self.home, ignore_errors=True)
        self.kimi_dir = os.path.join(self.home, "kimi")
        self.cache = os.path.join(self.home, "kimi_quota_cache.json")
        self.creds_dir = os.path.join(self.kimi_dir, "credentials")
        self.current_token = None
        os.makedirs(self.creds_dir, exist_ok=True)
        patcher = mock.patch.dict(os.environ, {"HOME": self.home, "TOKEI_HOME": self.home})
        patcher.start()
        self.addCleanup(patcher.stop)

    def ctx(self, handler=None, **env):
        return FakeContext(dict({"TOKEI_KIMI_DIR": self.kimi_dir}, **env), handler)

    def write_creds(self, expires_in_seconds, token=None):
        self.current_token = token or "tok-" + str(expires_in_seconds)
        path = os.path.join(self.creds_dir, "kimi-code.json")
        with open(path, "w") as fh:
            json.dump({
                "access_token": self.current_token,
                "refresh_token": "refresh-should-never-be-used",
                "expires_at": int(NOW) + expires_in_seconds,
            }, fh)

    def write_cache(self, age_seconds, used=42.0, token=None, last_failure_at=None):
        token = token or self.current_token
        payload = {
            "fetched_at": NOW - age_seconds,
            "limits": {
                "five_hour": {"used_percent": used, "resets_at": int(NOW) + 3600},
                "subscription": {"used_percent": 90.0, "resets_at": int(NOW) + 86400},
            },
            "plan": "LEVEL_INTERMEDIATE",
            "user_id": "u-1",
        }
        if token:
            payload["auth_key"] = hashlib.sha256(token.encode()).hexdigest()
        if last_failure_at is not None:
            payload["last_failure_at"] = last_failure_at
        with open(self.cache, "w") as fh:
            json.dump(payload, fh)

    def test_expired_token_never_hits_the_network(self):
        """CLI 的登录态很短命。过期后发请求必然 401，更重要的是不能代刷 refresh_token。"""
        self.write_creds(expires_in_seconds=-60)
        self.write_cache(age_seconds=kimi.TTL + 10)
        ctx = self.ctx()
        result = kimi._limits(ctx, NOW)
        self.assertEqual(ctx.requests, [])
        self.assertIsNotNone(result)
        self.assertAlmostEqual(result[0]["five_hour"]["used_percent"], 42.0)

    def test_refresh_token_is_never_read(self):
        self.write_creds(expires_in_seconds=-60)
        auth = kimi._credentials(self.ctx(), NOW)
        self.assertTrue(auth["expired"])
        self.assertNotIn("refresh_token", auth)
        self.assertNotIn("refresh-should-never-be-used", json.dumps(auth))

    def test_fresh_matching_cache_short_circuits_network(self):
        self.write_creds(expires_in_seconds=1800)
        self.write_cache(age_seconds=1)
        ctx = self.ctx()
        limits, plan, _ = kimi._limits(ctx, NOW)
        self.assertEqual(ctx.requests, [])
        self.assertEqual(plan, "LEVEL_INTERMEDIATE")
        self.assertAlmostEqual(limits["five_hour"]["used_percent"], 42.0)

    def test_exhausted_limits_sleeps_until_reset(self):
        """当 5h 窗口或订阅额度已满（used_percent >= 100），在重置之前不发网络请求。"""
        self.write_creds(expires_in_seconds=7200)
        # 缓存时间超过 300s TTL，但 5h 额度已用满且 resets_at 在 1 小时后
        self.write_cache(age_seconds=kimi.TTL + 500, used=100.0)
        ctx = self.ctx()
        limits, plan, _ = kimi._limits(ctx, NOW)
        self.assertEqual(ctx.requests, [])
        self.assertEqual(plan, "LEVEL_INTERMEDIATE")
        self.assertAlmostEqual(limits["five_hour"]["used_percent"], 100.0)

    def test_exhausted_limits_recheck_hourly(self):
        """耗尽时放慢到每小时复查，超过复查间隔照样视为过期。"""
        self.write_creds(expires_in_seconds=7200)
        self.write_cache(age_seconds=3000, used=100.0)
        auth_key = hashlib.sha256(self.current_token.encode()).hexdigest()
        self.assertIsNotNone(kimi._saved(auth_key, kimi.TTL, NOW))
        self.assertIsNone(kimi._saved(auth_key, kimi.TTL, NOW + 700))

    def test_exhausted_limits_refreshes_after_reset(self):
        """重置时间过后，缓存不再因用尽而休眠，立即发请求刷新。"""
        self.write_creds(expires_in_seconds=7200)
        now = int(NOW)
        payload = {
            "fetched_at": now - (kimi.TTL + 500),
            "limits": {
                "five_hour": {"used_percent": 100.0, "resets_at": now - 10},
                "subscription": {"used_percent": 100.0, "resets_at": now - 10},
            },
            "plan": "LEVEL_INTERMEDIATE",
            "auth_key": hashlib.sha256(self.current_token.encode()).hexdigest(),
        }
        with open(self.cache, "w") as fh:
            json.dump(payload, fh)
        ctx = self.ctx(ok(current_sample()))
        limits, plan, _ = kimi._limits(ctx, NOW)
        self.assertEqual(len(ctx.requests), 1)
        self.assertAlmostEqual(limits["five_hour"]["used_percent"], 25.0)

    def test_account_switch_never_returns_or_relabels_previous_cache(self):
        self.write_creds(expires_in_seconds=1800, token="token-a")
        self.write_cache(age_seconds=1, used=73.0)
        self.write_creds(expires_in_seconds=1800, token="token-b")

        def offline(url):
            raise OSError("offline")

        ctx = self.ctx(offline)
        result = kimi._limits(ctx, NOW)

        self.assertEqual(len(ctx.requests), 1)
        self.assertIsNone(result)
        with open(self.cache) as fh:
            saved = json.load(fh)
        self.assertNotIn("limits", saved)
        self.assertEqual(saved["auth_key"], hashlib.sha256(b"token-b").hexdigest())
        serialized = json.dumps(saved)
        self.assertNotIn("token-a", serialized)
        self.assertNotIn("token-b", serialized)

    def test_expired_token_cannot_fall_back_to_another_accounts_cache(self):
        self.write_creds(expires_in_seconds=1800, token="token-a")
        self.write_cache(age_seconds=kimi.TTL + 10, used=73.0)
        self.write_creds(expires_in_seconds=-60, token="token-b")
        ctx = self.ctx()
        result = kimi._limits(ctx, NOW)
        self.assertEqual(ctx.requests, [])
        self.assertIsNone(result)

    def test_another_accounts_backoff_does_not_suppress_live_fetch(self):
        self.write_creds(expires_in_seconds=1800, token="token-a")
        self.write_cache(age_seconds=kimi.TTL + 10, token="token-a", last_failure_at=NOW)
        self.write_creds(expires_in_seconds=1800, token="token-b")
        ctx = self.ctx(ok(current_sample()))
        limits, _, _ = kimi._limits(ctx, NOW)
        self.assertEqual(len(ctx.requests), 1)
        self.assertAlmostEqual(limits["five_hour"]["used_percent"], 25.0)

    def test_live_fetch_writes_cache(self):
        self.write_creds(expires_in_seconds=1800)
        ctx = self.ctx(ok(sample()))
        limits, plan, fetched = kimi._limits(ctx, NOW)
        self.assertAlmostEqual(limits["subscription"]["used_percent"], 90.0)
        self.assertEqual(plan, "LEVEL_INTERMEDIATE")
        with open(self.cache) as fh:
            saved = json.load(fh)
        self.assertEqual(saved["user_id"], "u-1")
        self.assertEqual(saved["source"], "live")
        self.assertEqual(saved["auth_key"], hashlib.sha256(self.current_token.encode()).hexdigest())
        self.assertNotIn(self.current_token, json.dumps(saved))
        # 令牌只放在请求头里发给官方地址
        self.assertEqual(ctx.requests[0]["url"], "https://api.kimi.com/coding/v1/usages")
        self.assertEqual(ctx.requests[0]["headers"]["Authorization"], "Bearer " + self.current_token)

    def test_configured_base_url_controls_usage_endpoint_and_redirect_host(self):
        self.write_creds(expires_in_seconds=1800)
        expected = "https://api.kimi.ai/coding/v1/usages"
        ctx = self.ctx(ok(current_sample()), KIMI_CODE_BASE_URL="https://api.kimi.ai/coding/v1/")
        limits, _, _ = kimi._limits(ctx, NOW)
        self.assertEqual(ctx.requests[0]["url"], expected)
        self.assertAlmostEqual(limits["five_hour"]["used_percent"], 25.0)
        # 地址只认干净的 https，且换主机后令牌只会发给这个主机
        self.assertEqual(kimi.usage_target("https://api.kimi.ai/coding/v1/"),
                         (expected, "api.kimi.ai", None))
        self.assertIsNone(kimi.usage_target("http://api.kimi.ai/coding/v1"))
        self.assertIsNone(kimi.usage_target("https://user:pw@api.kimi.ai/coding/v1"))

    def test_malformed_configured_base_url_is_rejected_without_network(self):
        self.write_creds(expires_in_seconds=1800)
        ctx = self.ctx(KIMI_CODE_BASE_URL="https://api.kimi.ai:not-a-port/coding/v1")
        self.assertEqual(kimi.fetch(ctx), {})
        self.assertEqual(ctx.requests, [])

    def test_redirect_off_host_is_rejected(self):
        """新采集器的联网层从不跟随跳转：跳到别的主机的应答按失败算，令牌不会被带过去。"""
        self.write_creds(expires_in_seconds=1800)
        ctx = self.ctx(lambda url: Response(
            302, {"Location": "https://evil.example.com/usages"}, json.dumps(sample()).encode()))
        self.assertEqual(kimi.fetch(ctx), {})
        self.assertEqual([r["url"] for r in ctx.requests], ["https://api.kimi.com/coding/v1/usages"])
        # Context.request 用的跳转处理器确实拒绝一切跳转
        from collector.quotas import context
        self.assertIsNone(context._NoRedirect().redirect_request(
            mock.Mock(), None, 302, "Found", {}, "https://evil.example.com/usages"))

    def test_network_failure_falls_back_to_cache_and_backs_off(self):
        self.write_creds(expires_in_seconds=1800)
        self.write_cache(age_seconds=kimi.TTL + 10)

        def boom(url):
            raise OSError("boom")

        result = kimi._limits(self.ctx(boom), NOW)
        self.assertIsNotNone(result)
        with open(self.cache) as fh:
            self.assertIn("last_failure_at", json.load(fh))

    def test_disabled_by_env(self):
        self.write_creds(expires_in_seconds=1800)
        ctx = self.ctx(ok(sample()), TOKEI_KIMI_LIVE_QUOTA="0")
        self.assertEqual(kimi.fetch(ctx), {})
        self.assertEqual(ctx.requests, [])

    def test_no_credentials_returns_none(self):
        ctx = self.ctx()
        self.assertIsNone(kimi._limits(ctx, NOW))
        self.assertEqual(kimi.fetch(ctx), {})
        self.assertEqual(ctx.requests, [])


class KimiQuotaSyncTests(unittest.TestCase):
    def test_sync_snapshot_keeps_usage_but_strips_account_quota(self):
        payload = {
            "kimicode": {
                "ranges": {"today": {"in": 12}},
                "p5": 25.0,
                "pw": 75.0,
                "r5": 100,
                "rw": 200,
                "q_updated": 300,
                "p5_stale": False,
                "pw_stale": False,
                "plan": "LEVEL_ADVANCED",
            },
            "claude": {"ranges": {}},
        }

        snapshot = sync.safe_payload(payload)

        self.assertEqual(snapshot["kimicode"], {
            "ranges": {"today": {"in": 12}},
        })
        self.assertEqual(payload["kimicode"]["plan"], "LEVEL_ADVANCED")


if __name__ == "__main__":
    unittest.main()
