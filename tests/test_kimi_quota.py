"""Kimi Code 官方额度（collector/quotas/kimi.py）：解析、缓存复用，以及拿不准时宁可不报的降级方式。"""
import hashlib, json, os, shutil, sys, tempfile, unittest
import unittest.mock as mock
from datetime import datetime as DateTime, timedelta, timezone
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from collector import sync
from collector.quotas import kimi
from collector.quotas.context import Context, Response

NOW = 1765760400.0  # 所有时间都以这一刻为基准
LEGACY_URL = "https://api.kimi.com/coding/v1/usages"


def iso(moment):
    return moment.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f") + "Z"


def moment_zero():
    return DateTime.fromtimestamp(NOW, timezone.utc)


def digest_of(token):
    return hashlib.sha256(token.encode()).hexdigest()


def legacy_payload(now=None, five_used="2", sub_used="90"):
    """真实接口的老形态：数值全是字符串，5 小时窗口藏在 limits[]（300 分钟），顶层 usage 没有 window。"""
    now = now or moment_zero()
    pool = lambda used, reset: {"limit": "100", "used": used,
                                "remaining": str(100 - int(used)), "resetTime": iso(reset)}
    member = {"userId": "u-1", "membership": {"level": "LEVEL_INTERMEDIATE"}}
    five_hours = {"window": {"duration": 300, "timeUnit": "TIME_UNIT_MINUTE"},
                  "detail": pool(five_used, now + timedelta(hours=5))}
    return dict(user=member, usage=pool(sub_used, now + timedelta(days=1)), limits=[five_hours])


def ratio_payload(now=None):
    now = now or moment_zero()
    pools = {"limit_5h": (0.25, now + timedelta(hours=5)),
             "limit_month_total": (0.75, now + timedelta(days=30))}
    member = {"userId": "u-2", "membership": {"level": "LEVEL_ADVANCED"}}
    usages = {name: {"used_ratio": ratio, "reset_time": iso(reset)} for name, (ratio, reset) in pools.items()}
    return dict(user=member, usages=usages)


class ParsingTests(unittest.TestCase):
    def test_legacy_string_numbers_are_understood(self):
        parsed = kimi.limits_from_response(legacy_payload())
        self.assertAlmostEqual(parsed["five_hour"]["used_percent"], 2.0)
        self.assertAlmostEqual(parsed["subscription"]["used_percent"], 90.0)
        self.assertEqual((parsed["plan"], parsed["user_id"]), ("LEVEL_INTERMEDIATE", "u-1"))

    def test_both_time_units_describe_a_five_hour_window(self):
        pairs = [({"duration": 300, "timeUnit": "TIME_UNIT_MINUTE"}, 300),
                 ({"duration": 5, "timeUnit": "TIME_UNIT_HOUR"}, 300),
                 ({"duration": 5, "timeUnit": "TIME_UNIT_UNSPECIFIED"}, None)]
        for window, minutes in pairs:
            self.assertEqual(kimi._window_minutes(window), minutes)

    def test_remaining_alone_is_enough_to_derive_usage(self):
        self.assertAlmostEqual(kimi._count_slot({"limit": "100", "remaining": "40"})["used_percent"], 60.0)

    def test_a_zero_limit_yields_no_percentage(self):
        zero_pool = {"limit": "0", "used": "0"}
        self.assertIsNone(kimi._count_slot(zero_pool))

    def test_empty_payload_means_no_quota(self):
        hollow = {"user": {}, "limits": []}
        self.assertIsNone(kimi.limits_from_response(hollow))

    def test_ratio_pools_in_the_current_format(self):
        parsed = kimi.limits_from_response(ratio_payload())
        self.assertEqual([parsed["five_hour"]["used_percent"], parsed["subscription"]["used_percent"]],
                         [25.0, 75.0])
        self.assertEqual((parsed["plan"], parsed["user_id"]), ("LEVEL_ADVANCED", "u-2"))

    def test_month_pool_alias_is_accepted(self):
        body = ratio_payload()
        body["usages"]["limit_month"] = body["usages"].pop("limit_month_total")
        self.assertAlmostEqual(kimi.limits_from_response(body)["subscription"]["used_percent"], 75.0)

    def test_windows_other_than_five_hours_do_not_count_as_the_five_hour_pool(self):
        body = legacy_payload()
        body["limits"][0]["window"] = {"duration": 1, "timeUnit": "TIME_UNIT_HOUR"}
        parsed = kimi.limits_from_response(body)
        self.assertIsNone(parsed["five_hour"])
        self.assertIsNotNone(parsed["subscription"])


class StalenessTests(unittest.TestCase):
    def test_current_reading_is_marked_fresh(self):
        parsed = kimi.limits_from_response(legacy_payload())
        out = kimi.quota_values(parsed, int(NOW), int(NOW))
        self.assertEqual((out["p5_stale"], out["pw_stale"]), (False, False))
        self.assertAlmostEqual(out["p5"], 2.0)

    def test_rolled_over_window_is_stale_not_reset_to_full(self):
        """窗口已经翻篇时不能显示成"回满"：Kimi 按次计额，本机没法推算真实消耗。"""
        parsed = dict(five_hour={"used_percent": 80.0, "resets_at": 1000},
                      subscription={"used_percent": 90.0, "resets_at": 5000})
        out = kimi.quota_values(parsed, 1900, 2000)
        self.assertEqual((out["p5_stale"], out["pw_stale"]), (True, False))
        self.assertAlmostEqual(out["p5"], 80.0)

    def test_an_aged_reading_is_stale_even_before_the_window_ends(self):
        clock = 100000
        taken = clock - kimi.STALE_AFTER - 1
        parsed = dict(five_hour={"used_percent": 10.0, "resets_at": clock + 3600},
                      subscription={"used_percent": 20.0, "resets_at": clock + 86400})
        out = kimi.quota_values(parsed, taken, clock)
        self.assertEqual((out["p5_stale"], out["pw_stale"]), (True, True))

    def test_nothing_to_report_is_not_called_stale(self):
        out = kimi.quota_values(None, 1, 1000)
        self.assertFalse(out["p5_stale"])
        self.assertIsNone(out["p5"])


class StubContext(Context):
    """时间钉死；每个请求都先记账，再交给 handler 回答，不碰真实网络。"""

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


def answer_with(data):
    raw = json.dumps(data).encode()
    return lambda url: Response(200, {}, raw)


class FetchTests(unittest.TestCase):
    def setUp(self) -> None:
        self.home = tempfile.mkdtemp(prefix="kimi-q-")
        self.addCleanup(shutil.rmtree, self.home, ignore_errors=True)
        self.current_token = None
        self.kimi_dir = os.path.join(self.home, "kimi")
        self.cache = os.path.join(self.home, "kimi_quota_cache.json")  # 与采集器同名的缓存文件
        self.creds_dir = os.path.join(self.kimi_dir, "credentials")
        os.makedirs(self.creds_dir)
        env = mock.patch.dict(os.environ, {"HOME": self.home, "TOKEI_HOME": self.home})
        env.start()
        self.addCleanup(env.stop)

    def context(self, handler=None, **env):
        return StubContext({"TOKEI_KIMI_DIR": self.kimi_dir, **env}, handler)

    def login(self, expires_in, token=None):
        self.current_token = token or "tok-%s" % expires_in
        record = {"access_token": self.current_token,
                  "refresh_token": "refresh-should-never-be-used",
                  "expires_at": int(NOW) + expires_in}
        with open(os.path.join(self.creds_dir, "kimi-code.json"), "w") as out:
            json.dump(record, out)

    def read_cache(self):
        with open(self.cache) as src:
            return json.load(src)

    def store_cache(self, age, used=42.0, token=None, last_failure_at=None):
        owner = token or self.current_token
        doc = {
            "fetched_at": NOW - age,
            "limits": {"five_hour": {"used_percent": used, "resets_at": int(NOW) + 3600},
                       "subscription": {"used_percent": 90.0, "resets_at": int(NOW) + 86400}},
            "user_id": "u-1", "plan": "LEVEL_INTERMEDIATE"}
        if owner:
            doc["auth_key"] = digest_of(owner)
        if last_failure_at:
            doc["last_failure_at"] = last_failure_at
        with open(self.cache, "w") as out:
            json.dump(doc, out)

    def test_lapsed_login_stays_offline(self):
        """CLI 的登录很短命：过期后请求一定 401，更要紧的是绝不能替用户刷新 refresh_token。"""
        self.login(-60)
        self.store_cache(kimi.TTL + 10)
        ctx = self.context()
        got = kimi._limits(ctx, NOW)
        self.assertEqual(ctx.requests, [])
        self.assertAlmostEqual(got[0]["five_hour"]["used_percent"], 42.0)

    def test_refresh_token_stays_unread(self):
        self.login(-60)
        auth = kimi._credentials(self.context(), NOW)
        self.assertIs(auth["expired"], True)
        self.assertFalse("refresh_token" in auth)
        self.assertNotIn("refresh-should-never-be-used", str(auth))

    def test_recent_cache_for_same_login_avoids_network(self):
        self.login(1800)
        self.store_cache(1)
        ctx = self.context()
        limits, plan, _ = kimi._limits(ctx, NOW)
        self.assertFalse(ctx.requests)
        self.assertEqual((plan, round(limits["five_hour"]["used_percent"], 3)), ("LEVEL_INTERMEDIATE", 42.0))

    def test_full_quota_waits_for_reset_before_asking_again(self):
        """5 小时额度或订阅额度用满（>=100%）时，重置之前不再发请求。"""
        self.login(7200)
        # 缓存已超过 TTL，但额度已满且一小时后才重置
        self.store_cache(kimi.TTL + 500, used=100.0)
        ctx = self.context()
        limits, plan, _ = kimi._limits(ctx, NOW)
        self.assertFalse(ctx.requests)
        self.assertEqual((plan, limits["five_hour"]["used_percent"]), ("LEVEL_INTERMEDIATE", 100.0))

    def test_full_quota_is_rechecked_once_an_hour(self):
        """用满后放慢到每小时复查一次，超过这个间隔照常视为过期。"""
        self.login(7200)
        self.store_cache(3000, used=100.0)
        key = digest_of(self.current_token)
        self.assertIsNotNone(kimi._saved(key, kimi.TTL, NOW))
        self.assertIsNone(kimi._saved(key, kimi.TTL, NOW + 700))

    def test_full_quota_is_refetched_once_reset_time_passed(self):
        """过了重置时间，缓存就不再因"用满"而休眠，要立刻重新请求。"""
        self.login(7200)
        now = int(NOW)
        spent = {"used_percent": 100.0, "resets_at": now - 10}
        with open(self.cache, "w") as out:
            json.dump({"fetched_at": now - (kimi.TTL + 500),
                       "limits": {"five_hour": dict(spent), "subscription": dict(spent)},
                       "plan": "LEVEL_INTERMEDIATE",
                       "auth_key": digest_of(self.current_token)}, out)
        ctx = self.context(answer_with(ratio_payload()))
        limits, _plan, _ = kimi._limits(ctx, NOW)
        self.assertEqual(len(ctx.requests), 1)
        self.assertEqual(limits["five_hour"]["used_percent"], 25.0)  # 取到的是新读数
    def test_switching_login_discards_the_other_accounts_cache(self):
        self.login(1800, token="token-a")
        self.store_cache(1, used=73.0)
        self.login(1800, token="token-b")
        def unreachable(url):
            raise OSError("offline")

        ctx = self.context(unreachable)
        got = kimi._limits(ctx, NOW)
        self.assertEqual(len(ctx.requests), 1)
        self.assertIsNone(got)
        stored = self.read_cache()
        self.assertNotIn("limits", stored)
        self.assertEqual(stored["auth_key"], digest_of("token-b"))
        text = json.dumps(stored)
        for secret in ("token-a", "token-b"):
            self.assertNotIn(secret, text)

    def test_lapsed_login_cannot_borrow_another_accounts_cache(self):
        self.login(1800, token="token-a")
        self.store_cache(kimi.TTL + 10, used=73.0)
        self.login(-60, token="token-b")
        ctx = self.context()
        got = kimi._limits(ctx, NOW)
        self.assertEqual(ctx.requests, [])
        self.assertIsNone(got)

    def test_backoff_of_a_different_account_does_not_block_fetching(self):
        self.login(1800, token="token-a")
        self.store_cache(kimi.TTL + 10, token="token-a", last_failure_at=NOW)
        self.login(1800, token="token-b")
        ctx = self.context(answer_with(ratio_payload()))
        limits, _plan, _ = kimi._limits(ctx, NOW)
        self.assertEqual(len(ctx.requests), 1)
        self.assertEqual(limits["five_hour"]["used_percent"], 25.0)

    def test_successful_fetch_is_cached_without_the_token(self):
        self.login(1800)
        ctx = self.context(answer_with(legacy_payload()))
        limits, plan, _fetched = kimi._limits(ctx, NOW)
        self.assertEqual((plan, limits["subscription"]["used_percent"]), ("LEVEL_INTERMEDIATE", 90.0))
        stored = self.read_cache()
        self.assertEqual((stored["user_id"], stored["source"]), ("u-1", "live"))
        self.assertEqual(stored["auth_key"], digest_of(self.current_token))
        self.assertNotIn(self.current_token, json.dumps(stored))
        # 令牌只出现在发往官方地址的请求头里
        sent = ctx.requests[0]
        self.assertEqual(sent["url"], LEGACY_URL)
        self.assertEqual(sent["headers"]["Authorization"], "Bearer " + self.current_token)

    def test_base_url_override_moves_endpoint_and_trusted_host(self):
        self.login(1800)
        target = "https://api.kimi.ai/coding/v1/usages"
        ctx = self.context(answer_with(ratio_payload()), KIMI_CODE_BASE_URL="https://api.kimi.ai/coding/v1/")
        limits, _plan, _ = kimi._limits(ctx, NOW)
        self.assertEqual(ctx.requests[0]["url"], target)
        self.assertEqual(limits["five_hour"]["used_percent"], 25.0)
        # 只接受干净的 https 地址，换主机后令牌也只发给这个新主机
        self.assertEqual(kimi.usage_target("https://api.kimi.ai/coding/v1/"), (target, "api.kimi.ai", None))
        for bad in ("http://api.kimi.ai/coding/v1", "https://user:pw@api.kimi.ai/coding/v1"):
            self.assertIsNone(kimi.usage_target(bad))

    def test_broken_base_url_is_refused_before_any_request(self):
        self.login(1800)
        ctx = self.context(KIMI_CODE_BASE_URL="https://api.kimi.ai:not-a-port/coding/v1")
        self.assertEqual(kimi.fetch(ctx), {})
        self.assertFalse(ctx.requests)

    def test_cross_host_redirect_counts_as_failure(self):
        """联网层从不跟随跳转：被引到别的主机的应答算失败，令牌不会跟着过去。"""
        self.login(1800)
        redirect = lambda url: Response(302, {"Location": "https://evil.example.com/usages"},
                                        json.dumps(legacy_payload()).encode())
        ctx = self.context(redirect)
        self.assertEqual(kimi.fetch(ctx), {})
        self.assertEqual([r["url"] for r in ctx.requests], [LEGACY_URL])
        # Context.request 使用的处理器本身会拒绝任何跳转
        from collector.quotas import context
        verdict = context._NoRedirect().redirect_request(
            mock.Mock(), None, 302, "Found", {}, "https://evil.example.com/usages")
        self.assertIsNone(verdict, "跳转必须被拒")
    def test_failed_request_serves_cache_and_records_the_failure(self):
        self.login(1800)
        self.store_cache(kimi.TTL + 10)

        def explode(url):
            raise OSError("boom")

        self.assertIsNotNone(kimi._limits(self.context(explode), NOW))
        self.assertIn("last_failure_at", self.read_cache().keys())
    def test_env_switch_turns_the_live_lookup_off(self):
        self.login(1800)
        ctx = self.context(answer_with(legacy_payload()), TOKEI_KIMI_LIVE_QUOTA="0")
        self.assertEqual(kimi.fetch(ctx), {})
        self.assertEqual(len(ctx.requests), 0)
    def test_missing_login_gives_nothing(self):
        ctx = self.context()
        self.assertIsNone(kimi._limits(ctx, NOW))
        self.assertEqual(kimi.fetch(ctx), {})
        self.assertEqual(ctx.requests, list())


class SyncRedactionTests(unittest.TestCase):
    def test_snapshot_retains_usage_and_drops_account_quota(self):
        quota_keys = {"p5": 25.0, "pw": 75.0, "r5": 100, "rw": 200, "q_updated": 300,
                      "p5_stale": False, "pw_stale": False, "plan": "LEVEL_ADVANCED"}
        usage = {"today": {"in": 12}}
        source = {"kimicode": {"ranges": usage, **quota_keys}, "claude": {"ranges": {}}}
        shipped = sync.safe_payload(source)
        self.assertEqual(shipped["kimicode"], {"ranges": usage})
        self.assertEqual(source["kimicode"]["plan"], "LEVEL_ADVANCED")
if __name__ == '__main__':
    raise SystemExit(unittest.main())
