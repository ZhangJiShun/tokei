"""Grok（Grok Build CLI）额度：直接测新采集器 collector/quotas/grok.py。

联网和跑命令都换成假的（collector.quotas.context.Context 的子类），时间固定在 2026-07-19 12:00 UTC；
全部用临时 HOME，不读真实 ~/.grok、~/.tokei，不联网。
"""

import json
import os
import subprocess
import sys
import unittest
from datetime import datetime, timezone

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "collector"))

from collector.quotas import common, grok  # noqa: E402
from collector.quotas.context import Completed, Context, Response  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402

NOW = datetime(2026, 7, 19, 12, 0, tzinfo=timezone.utc).timestamp()
WEEK_START, WEEK_END = "2026-07-14T08:24:06+00:00", "2026-07-21T08:24:06+00:00"


def write_jsonl(path, records):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as handle:
        for record in records:
            handle.write(json.dumps(record) + "\n")


class FakeContext(Context):
    """固定时钟；请求按顺序给应答（异常对象会被抛出），命令按 on_run 应答；并记下每次调用。"""

    def __init__(self, env, responses=(), on_run=None):
        super().__init__(env=env)
        self.responses = list(responses)
        self.on_run = on_run
        self.requests = []
        self.commands = []

    def now(self):
        return NOW

    def request(self, url, *, method="GET", headers=None, body=None, timeout=5, max_bytes=1 << 20,
                insecure_loopback_tls=False):
        self.requests.append({"url": url, "method": method, "headers": dict(headers or {})})
        if not self.responses:
            raise OSError("no network in tests")
        answer = self.responses[0] if len(self.responses) == 1 else self.responses.pop(0)
        if isinstance(answer, Exception):
            raise answer
        return answer

    def run(self, argv, *, timeout, input=None, env=None, cwd=None, max_output=None):
        self.commands.append({"argv": list(argv), "env": env, "cwd": cwd, "timeout": timeout})
        if self.on_run is None:
            raise FileNotFoundError(2, "no command", argv[0])
        return self.on_run(argv)


def reply(body, status=200):
    return Response(status, {}, json.dumps(body).encode("utf-8"))


def billing_line(pct, start, end, plan="SuperGrok", products=None, ts=None):
    config = {"creditUsagePercent": pct,
              "currentPeriod": {"type": "USAGE_PERIOD_TYPE_WEEKLY", "start": start, "end": end},
              "billingPeriodStart": start, "billingPeriodEnd": end}
    if products is not None:
        config["productUsage"] = products
    return {"ts": ts or start, "msg": "billing: fetched credits config",
            "ctx": {"config": config, "subscriptionTier": plan}}


class GrokQuotaTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.grok_home = self.path(".grok")
        self.log = os.path.join(self.grok_home, "logs", "unified.jsonl")
        self.auth = os.path.join(self.grok_home, "auth.json")
        self.user = self.path(".tokei")
        os.makedirs(self.user)
        self.state = os.path.join(self.user, "grok_quota_cache.json")

    # ---- 辅助
    def ctx(self, *responses, env=None, on_run=None):
        return FakeContext({"HOME": self.home, **(env or {})}, responses, on_run)

    def enable_live(self):
        with open(os.path.join(self.user, "config.json"), "w", encoding="utf-8") as handle:
            json.dump({"grok_live_quota_enabled": True}, handle)

    def write_auth(self, token="test-token", expires_at=None):
        os.makedirs(self.grok_home, exist_ok=True)
        entry = {"key": token, "auth_mode": "oidc"}
        if expires_at is not None:
            entry["expires_at"] = expires_at
        with open(self.auth, "w", encoding="utf-8") as handle:
            json.dump({"https://auth.x.ai::id": entry}, handle)

    def week_body(self, pct=33.0, start=WEEK_START, end=WEEK_END, products=None):
        config = {"creditUsagePercent": pct,
                  "currentPeriod": {"type": "USAGE_PERIOD_TYPE_WEEKLY", "start": start, "end": end}}
        if products is not None:
            config["productUsage"] = products
        return {"config": config}

    # ---- 本地日志是默认来源
    def test_local_log_is_preferred_and_live_disabled_by_default(self):
        write_jsonl(self.log, [billing_line(44.0, WEEK_START, WEEK_END, ts="2026-07-19T02:00:00+00:00")])
        self.write_auth()
        ctx = self.ctx(reply(self.week_body(99.0)))
        quota = grok.fetch(ctx)

        self.assertEqual(ctx.requests, [])
        self.assertEqual(ctx.commands, [])
        self.assertEqual(quota["pct"], 44.0)
        self.assertEqual(quota["plan"], "SuperGrok")
        self.assertEqual(quota["source"], "log")
        self.assertEqual(quota["window"], "week")
        self.assertFalse(quota["stale"])
        self.assertIsNotNone(quota["reset"])

    def test_local_log_treats_omitted_zero_percent_as_zero(self):
        start, end = "2026-07-19T08:41:16+00:00", "2026-07-26T08:41:16+00:00"
        write_jsonl(self.log, [{
            "ts": "2026-07-19T09:00:00+00:00", "msg": "billing: fetched credits config",
            "ctx": {"subscriptionTier": "X Premium+", "config": {
                "currentPeriod": {"type": "USAGE_PERIOD_TYPE_WEEKLY", "start": start, "end": end},
                "billingPeriodStart": start, "billingPeriodEnd": end, "isUnifiedBillingUser": True}}}])

        quota = grok.fetch(self.ctx())

        self.assertEqual(quota["pct"], 0.0)
        self.assertEqual(quota["plan"], "X Premium+")
        self.assertEqual(quota["source"], "log")
        self.assertFalse(quota["stale"])
        self.assertIsNotNone(quota["reset"])

    def test_missing_percent_requires_complete_unified_period(self):
        quota = grok.reading_from_config(
            {"currentPeriod": {"start": "2026-07-19T08:41:16+00:00", "end": "2026-07-26T08:41:16+00:00"}}, NOW)
        self.assertIsNone(quota)

    # ---- 实时额度的开关
    def test_live_api_only_when_config_enabled(self):
        self.enable_live()
        self.write_auth()
        write_jsonl(self.log, [billing_line(10.0, WEEK_START, WEEK_END, ts="2026-07-19T01:00:00+00:00")])
        ctx = self.ctx(reply(self.week_body(55.0, products=[{"product": "GrokBuild", "usagePercent": 50.0}])))
        quota = grok.fetch(ctx)

        self.assertEqual(quota["pct"], 55.0)
        self.assertEqual(quota["source"], "live")
        self.assertEqual(quota["products"][0]["name"], "GrokBuild")

    def test_env_zero_forces_offline_even_if_config_enabled(self):
        self.enable_live()
        self.write_auth()
        write_jsonl(self.log, [billing_line(12.0, WEEK_START, WEEK_END, ts="2026-07-19T01:00:00+00:00")])
        ctx = self.ctx(reply(self.week_body(77.0)), env={"TOKEI_GROK_LIVE_QUOTA": "0"})

        self.assertFalse(grok._live_enabled(ctx))
        quota = grok.fetch(ctx)

        self.assertEqual(ctx.requests, [])
        self.assertEqual(quota["source"], "log")
        self.assertEqual(quota["pct"], 12.0)

    def test_normalize_marks_expired_period_stale(self):
        quota = grok.reading_from_config(
            {"creditUsagePercent": 80.0,
             "currentPeriod": {"type": "USAGE_PERIOD_TYPE_WEEKLY", "end": "2020-01-01T00:00:00+00:00"},
             "productUsage": [{"product": "GrokBuild", "usagePercent": 70.0}]},
            1_700_000_000, plan="SuperGrok", source="log", updated=1_700_000_000)
        self.assertTrue(quota["stale"])
        self.assertEqual(quota["pct"], 80.0)
        self.assertEqual(quota["reset"], 1_577_836_800)
        self.assertEqual(quota["products"][0]["pct"], 70.0)

    # ---- 官方 CLI
    def test_official_cli_quota_is_opt_in_cached_and_uses_a_restricted_environment(self):
        self.write_auth()
        executable = os.path.join(self.grok_home, "bin", "grok")
        os.makedirs(os.path.dirname(executable))
        with open(executable, "w", encoding="utf-8") as handle:
            handle.write("synthetic")
        os.chmod(executable, 0o700)

        def cli_output(argv):
            return Completed(0, json.dumps({
                "status": "ok", "plan": "Premium", "period": "weekly",
                "usedPercent": 53.846154, "resetsAt": "2026-07-21T08:24:06Z"}).encode())

        env = {"TOKEI_ZED_API_TOKEN": "synthetic"}
        ctx = self.ctx(env=env, on_run=cli_output)
        # 没开“实时额度”：既不跑命令也不联网
        self.assertEqual(grok.fetch(ctx), {})
        self.assertEqual((ctx.commands, ctx.requests), ([], []))

        self.enable_live()
        quota = grok.fetch(ctx)
        self.assertEqual(quota, grok.fetch(ctx))
        self.assertEqual((quota["source"], quota["pct"], quota["window"]), ("cli", 53.846154, "week"))
        self.assertEqual(len(ctx.commands), 1)
        command = ctx.commands[0]
        self.assertEqual(command["argv"], [executable, "usage", "--json"])
        self.assertNotIn("TOKEI_ZED_API_TOKEN", command["env"])
        self.assertEqual(command["cwd"], self.grok_home)
        self.assertEqual(ctx.requests, [])

    def test_legacy_billing_selects_xai_oauth_and_ignores_other_login_profiles(self):
        self.write_auth(token="official")
        with open(self.auth, encoding="utf-8") as handle:
            supported = json.load(handle)
        other = {"https://sso.example.net::id": {"key": "foreign", "auth_mode": "oidc"}}
        with open(self.auth, "w", encoding="utf-8") as handle:
            json.dump({**other, **supported}, handle)
        self.assertEqual(grok._token(self.grok_home, NOW), ("official", False))
        with open(self.auth, "w", encoding="utf-8") as handle:
            json.dump(other, handle)
        self.assertEqual(grok._token(self.grok_home, NOW), (None, False))

    # ---- 账单接口
    def test_live_fetch_uses_auth_and_writes_cache(self):
        self.enable_live()
        self.write_auth()
        body = self.week_body(33.0, products=[{"product": "GrokBuild", "usagePercent": 30.0},
                                              {"product": "Api", "usagePercent": 3.0},
                                              {"product": "GrokChat"}])
        ctx = self.ctx(reply(body))
        quota = grok.fetch(ctx)

        self.assertEqual(len(ctx.requests), 1)
        request = ctx.requests[0]
        self.assertEqual(request["url"], grok.BILLING_URL)
        self.assertEqual(request["headers"]["Authorization"], "Bearer test-token")
        self.assertEqual(quota["pct"], 33.0)
        self.assertEqual(quota["source"], "live")
        self.assertEqual(quota["window"], "week")
        self.assertIsNotNone(quota["reset"])
        # GrokChat 无 usagePercent 时 pct 为 None（界面会过滤），解析仍保留条目
        self.assertEqual([(p["name"], p["pct"]) for p in quota["products"]],
                         [("GrokBuild", 30.0), ("Api", 3.0), ("GrokChat", None)])
        with open(self.state, encoding="utf-8") as handle:
            cached = json.load(handle)
        self.assertEqual(cached["quota"]["pct"], 33.0)
        self.assertEqual(cached["source"], "live")

    def test_live_fetch_rejects_redirected_response(self):
        # 新采集器从不跟随跳转（令牌不会被带到别的主机）：3xx 当失败，不当读数
        self.enable_live()
        self.write_auth()
        ctx = self.ctx(Response(302, {"Location": "https://example.invalid/billing"},
                                json.dumps({"config": {"creditUsagePercent": 20.0}}).encode()))
        quota = grok.fetch(ctx)

        self.assertEqual(len(ctx.requests), 1)
        self.assertEqual(ctx.requests[0]["url"], grok.BILLING_URL)
        self.assertNotIn("pct", quota)
        with open(self.state, encoding="utf-8") as handle:
            self.assertIn("last_failure_at", json.load(handle))

    def test_normalize_clamps_invalid_percentages(self):
        quota = grok.reading_from_config(
            {"creditUsagePercent": 140,
             "productUsage": [{"product": "GrokBuild", "usagePercent": -3},
                              {"product": "Api", "usagePercent": float("inf")}]}, 1_700_000_000)
        self.assertEqual(quota["pct"], 100.0)
        self.assertEqual(quota["products"][0]["pct"], 0.0)
        self.assertIsNone(quota["products"][1]["pct"])

    def test_live_api_parses_real_shape_product_usage(self):
        """对齐真实接口：creditUsagePercent + productUsage 占用拆分。"""
        self.enable_live()
        self.write_auth()
        body = {"config": {
            "currentPeriod": {"type": "USAGE_PERIOD_TYPE_WEEKLY",
                              "start": "2026-07-14T08:24:06.864825+00:00",
                              "end": "2026-07-21T08:24:06.864825+00:00"},
            "creditUsagePercent": 54.0,
            "productUsage": [{"product": "GrokBuild", "usagePercent": 52.0},
                             {"product": "Api", "usagePercent": 2.0}, {"product": "GrokChat"}],
            "isUnifiedBillingUser": True,
            "billingPeriodStart": "2026-07-14T08:24:06.864825+00:00",
            "billingPeriodEnd": "2026-07-21T08:24:06.864825+00:00"}}
        quota = grok.fetch(self.ctx(reply(body)))

        self.assertEqual(quota["pct"], 54.0)
        self.assertEqual(quota["source"], "live")
        self.assertEqual((quota["products"][0]["name"], quota["products"][0]["pct"]), ("GrokBuild", 52.0))
        self.assertEqual((quota["products"][1]["name"], quota["products"][1]["pct"]), ("Api", 2.0))
        # 分产品是占用占比，总和应接近总已用（允许接口四舍五入）
        used = sum(p["pct"] for p in quota["products"] if p["pct"] is not None)
        self.assertAlmostEqual(used, 54.0, places=5)

    def test_live_api_failure_falls_back_to_local_log(self):
        self.enable_live()
        self.write_auth()
        write_jsonl(self.log, [billing_line(41.0, WEEK_START, WEEK_END, ts="2026-07-19T03:00:00+00:00")])
        quota = grok.fetch(self.ctx(OSError("network down")))

        self.assertEqual(quota["pct"], 41.0)
        self.assertEqual(quota["source"], "log")
        self.assertEqual(quota["plan"], "SuperGrok")

    def test_live_api_skipped_without_auth_token(self):
        self.enable_live()
        write_jsonl(self.log, [billing_line(22.0, WEEK_START, WEEK_END, ts="2026-07-19T03:00:00+00:00")])
        ctx = self.ctx(reply(self.week_body(88.0)))
        quota = grok.fetch(ctx)

        self.assertEqual(ctx.requests, [])
        self.assertEqual(quota["source"], "log")
        self.assertEqual(quota["pct"], 22.0)

    # ---- 令牌过期
    def test_an_expired_login_skips_the_request_and_says_why(self):
        """令牌过期后不再白敲接口，并让界面知道现在不是实时值。"""
        self.enable_live()
        self.write_auth(expires_at="2026-07-19T10:00:00.028992Z")
        write_jsonl(self.log, [billing_line(41.0, WEEK_START, WEEK_END, ts="2026-07-19T03:00:00+00:00")])
        ctx = self.ctx(reply(self.week_body(88.0)))
        quota = grok.fetch(ctx)

        self.assertEqual(ctx.requests, [])
        self.assertEqual(quota["pct"], 41.0)
        self.assertEqual(quota["source"], "log")
        self.assertTrue(quota["auth_expired"])

    def test_an_expired_login_without_any_local_value_still_reports_it(self):
        self.enable_live()
        self.write_auth(expires_at="2026-07-19T10:00:00Z")
        ctx = self.ctx(reply(self.week_body(88.0)))
        quota = grok.fetch(ctx)

        self.assertEqual(ctx.requests, [])
        self.assertEqual(quota, {"auth_expired": True})

    def test_a_token_about_to_expire_counts_as_expired(self):
        self.write_auth(expires_at="2026-07-19T12:00:30Z")
        self.assertEqual(grok._token(self.grok_home, NOW), ("test-token", True))
        self.write_auth(expires_at="2026-07-19T18:00:00Z")
        self.assertEqual(grok._token(self.grok_home, NOW), ("test-token", False))

    def test_a_valid_or_undated_token_still_queries_live(self):
        for expires_at in ("2026-07-19T18:00:00Z", None):
            with self.subTest(expires_at=expires_at):
                if os.path.exists(self.state):
                    os.remove(self.state)
                self.enable_live()
                self.write_auth(expires_at=expires_at)
                ctx = self.ctx(reply(self.week_body(33.0)))
                quota = grok.fetch(ctx)
                self.assertEqual(len(ctx.requests), 1)
                self.assertEqual((quota["pct"], quota["source"]), (33.0, "live"))
                self.assertFalse(quota.get("auth_expired", False))

    # ---- 放进输出
    def test_compute_surfaces_live_quota_fields(self):
        """最终输出的 grok 块要带上 pct/reset/products/source，用量部分（model）原样保留。"""
        self.enable_live()
        self.write_auth()
        body = self.week_body(12.5, products=[{"product": "GrokBuild", "usagePercent": 10.0},
                                              {"product": "Api", "usagePercent": 2.5}])
        quota = grok.fetch(self.ctx(reply(body)))
        result = {"grok": {"ranges": {"today": {}}, "model": "grok-4.5"}}
        grok.place(result, quota)

        block = result["grok"]
        self.assertEqual(block["pct"], 12.5)
        self.assertEqual(block["reset"], common.iso_epoch(WEEK_END))
        self.assertEqual(block["source"], "live")
        self.assertEqual(block["window"], "week")
        self.assertEqual(block["products"][1]["name"], "Api")
        self.assertEqual(block["products"][1]["pct"], 2.5)
        self.assertEqual(block["model"], "grok-4.5")
        self.assertEqual(len(result["quota_identity"]["grok"]), 64)

    # ---- 缓存和退避
    def test_cached_quota_sleeps_when_exhausted_until_reset(self):
        """用量达到 100% 且 reset 还在未来时，即使超过 TTL 也复用缓存，不重新轮询。"""
        common.write_json(self.state, {"fetched_at": NOW - 600, "source": "live", "quota": {
            "pct": 100.0, "reset": NOW + 3600, "plan": "SuperGrok", "window": "week"}})
        recheck = common.EXHAUSTED_RECHECK
        cached = grok._saved(NOW, grok.LIVE_TTL, exhausted_max_age=recheck)
        self.assertIsNotNone(cached)
        self.assertEqual(cached["pct"], 100.0)

        # 本地兜底路径不传 exhausted_max_age，时效不变
        self.assertIsNone(grok._saved(NOW, grok.LIVE_TTL))
        # 耗尽也只是放慢复查，超过复查间隔照样重新查
        self.assertIsNone(grok._saved(NOW + recheck, grok.LIVE_TTL, exhausted_max_age=recheck))
        self.assertIsNone(grok._saved(NOW + 3601, grok.LIVE_TTL, exhausted_max_age=recheck))

    def test_live_fetch_records_failure_backoff_for_300s(self):
        self.enable_live()
        self.write_auth("tok-1")
        ctx = self.ctx(OSError("down"))
        grok.fetch(ctx)
        grok.fetch(ctx)

        self.assertEqual(len(ctx.requests), 1)
        with open(self.state, encoding="utf-8") as handle:
            self.assertIn("last_failure_at", json.load(handle))

    def test_live_cache_skips_when_reset_passed(self):
        self.enable_live()
        self.write_auth("tok-1")
        import hashlib
        identity = hashlib.sha256(b"tok-1").hexdigest()
        common.write_json(self.state, {"fetched_at": NOW - 10, "source": "live", "quota": {
            "pct": 80.0, "reset": NOW - 1, "source": "live", "_identity": identity}})
        body = self.week_body(0.0, start="2026-07-19T12:00:00+00:00", end="2026-07-26T12:00:00+00:00")
        ctx = self.ctx(reply(body))
        quota = grok.fetch(ctx)

        self.assertEqual(len(ctx.requests), 1)
        self.assertEqual(quota["pct"], 0.0)


if __name__ == "__main__":
    unittest.main()
