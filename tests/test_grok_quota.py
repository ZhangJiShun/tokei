"""Grok（Grok Build CLI）额度：直接测 collector/quotas/grok.py。

联网和跑命令都换成假实现（collector.quotas.context.Context 的子类），时间钉在 2026-07-19 12:00 UTC；
所有路径都落在临时 HOME，不碰真实的 ~/.grok 和 ~/.tokei，也不联网。
"""
import hashlib, json, os, sys, unittest
from datetime import timezone, datetime
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "collector"))

from collector.quotas import common, grok  # noqa: E402
from collector.quotas.context import Completed, Context, Response  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402

NOW = datetime(2026, 7, 19, 12, 0, tzinfo=timezone.utc).timestamp()
PERIOD_OPEN, PERIOD_CLOSE = "2026-07-14T08:24:06+00:00", "2026-07-21T08:24:06+00:00"
MORNING = "2026-07-19T03:00:00+00:00"
def dump_lines(path, records):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as out:
        out.write("".join(json.dumps(r) + "\n" for r in records))


class ScriptedContext(Context):
    """钉死时钟；请求依次取预设应答（是异常就抛），命令交给 on_run 回答，每次调用都记录下来。"""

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
        nxt = self.responses[0] if len(self.responses) == 1 else self.responses.pop(0)
        if isinstance(nxt, Exception):
            raise nxt
        return nxt

    def run(self, argv, *, timeout, input=None, env=None, cwd=None, max_output=None):
        self.commands.append({"argv": list(argv), "env": env, "cwd": cwd, "timeout": timeout})
        if self.on_run is None:
            raise FileNotFoundError(2, "no command", argv[0])
        return self.on_run(argv)

def ok_json(body, status=200):
    return Response(status, {}, json.dumps(body).encode("utf-8"))
def billing_entry(pct, begin, finish, plan="SuperGrok", products=None, ts=None):
    cfg = {"creditUsagePercent": pct, "billingPeriodStart": begin, "billingPeriodEnd": finish,
           "currentPeriod": {"type": "USAGE_PERIOD_TYPE_WEEKLY", "start": begin, "end": finish}}
    if products is not None:
        cfg["productUsage"] = products
    return {"ts": ts or begin, "msg": "billing: fetched credits config",
            "ctx": {"config": cfg, "subscriptionTier": plan}}

class GrokLimitTests(CollectorTestCase):
    def setUp(self) -> None:
        super().setUp()
        self.grok_home = self.path(".grok")
        self.log = os.path.join(self.grok_home, "logs", "unified.jsonl")
        self.auth = os.path.join(self.grok_home, "auth.json")
        self.tokei_dir = self.path(".tokei")
        os.makedirs(self.tokei_dir)
        self.state = os.path.join(self.tokei_dir, "grok_quota_cache.json")

    # ---- 工具方法
    def context(self, *answers, env=None, on_run=None):
        return ScriptedContext({"HOME": self.home, **(env or {})}, answers, on_run)

    def turn_on_live(self):
        with open(os.path.join(self.tokei_dir, "config.json"), "w", encoding="utf-8") as out:
            json.dump({"grok_live_quota_enabled": True}, out)

    def login(self, token="test-token", expires_at=None):
        os.makedirs(self.grok_home, exist_ok=True)
        profile = {"key": token, "auth_mode": "oidc"}
        if expires_at is not None:
            profile["expires_at"] = expires_at
        with open(self.auth, "w", encoding="utf-8") as out:
            json.dump({"https://auth.x.ai::id": profile}, out)

    def weekly(self, pct=33.0, begin=PERIOD_OPEN, finish=PERIOD_CLOSE, products=None):
        cfg = {"creditUsagePercent": pct,
               "currentPeriod": {"type": "USAGE_PERIOD_TYPE_WEEKLY", "start": begin, "end": finish}}
        if products:
            cfg["productUsage"] = products
        return {"config": cfg}
    # ---- 本地日志是默认来源
    def test_default_reads_local_log_and_never_goes_live(self):
        dump_lines(self.log, [billing_entry(44.0, PERIOD_OPEN, PERIOD_CLOSE, ts="2026-07-19T02:00:00+00:00")])
        self.login()
        ctx = self.context(ok_json(self.weekly(99.0)))
        got = grok.fetch(ctx)

        self.assertEqual((ctx.requests, ctx.commands), ([], []))
        self.assertEqual([got["pct"], got["plan"], got["source"], got["window"]], [44.0, "SuperGrok", "log", "week"])
        self.assertFalse(got["stale"])
        self.assertIsNotNone(got["reset"])

    def test_omitted_percent_in_the_log_means_zero(self):
        begin, finish = "2026-07-19T08:41:16+00:00", "2026-07-26T08:41:16+00:00"
        cfg = {"currentPeriod": {"type": "USAGE_PERIOD_TYPE_WEEKLY", "start": begin, "end": finish},
               "billingPeriodStart": begin, "billingPeriodEnd": finish, "isUnifiedBillingUser": True}
        dump_lines(self.log, [{"ts": "2026-07-19T09:00:00+00:00", "msg": "billing: fetched credits config",
                               "ctx": {"subscriptionTier": "X Premium+", "config": cfg}}])

        got = grok.fetch(self.context())

        self.assertEqual([got["pct"], got["plan"], got["source"]], [0.0, "X Premium+", "log"])
        self.assertFalse(got["stale"])
        self.assertIsNotNone(got["reset"])

    def test_percent_may_only_be_omitted_with_a_full_unified_period(self):
        partial = {"currentPeriod": {"start": "2026-07-19T08:41:16+00:00", "end": "2026-07-26T08:41:16+00:00"}}
        self.assertIsNone(grok.reading_from_config(partial, NOW))

    # ---- 实时额度开关
    def test_live_endpoint_is_used_only_when_enabled_in_config(self):
        self.turn_on_live()
        self.login()
        dump_lines(self.log, [billing_entry(10.0, PERIOD_OPEN, PERIOD_CLOSE, ts="2026-07-19T01:00:00+00:00")])
        feed = [{"product": "GrokBuild", "usagePercent": 50.0}]
        got = grok.fetch(self.context(ok_json(self.weekly(55.0, products=feed))))

        self.assertEqual([got["pct"], got["source"]], [55.0, "live"])
        self.assertEqual(got["products"][0]["name"], "GrokBuild")

    def test_env_zero_overrides_an_enabled_config(self):
        self.turn_on_live()
        self.login()
        dump_lines(self.log, [billing_entry(12.0, PERIOD_OPEN, PERIOD_CLOSE, ts="2026-07-19T01:00:00+00:00")])
        ctx = self.context(ok_json(self.weekly(77.0)), env={"TOKEI_GROK_LIVE_QUOTA": "0"})

        self.assertFalse(grok._live_enabled(ctx))
        got = grok.fetch(ctx)
        self.assertEqual(ctx.requests, [])
        self.assertEqual([got["source"], got["pct"]], ["log", 12.0])

    def test_a_lapsed_billing_period_is_flagged_stale(self):
        cfg = {"creditUsagePercent": 80.0,
               "currentPeriod": {"type": "USAGE_PERIOD_TYPE_WEEKLY", "end": "2020-01-01T00:00:00+00:00"},
               "productUsage": [{"product": "GrokBuild", "usagePercent": 70.0}]}
        got = grok.reading_from_config(cfg, 1_700_000_000, plan="SuperGrok", source="log", updated=1_700_000_000)
        self.assertTrue(got["stale"])
        self.assertEqual([got["pct"], got["reset"], got["products"][0]["pct"]], [80.0, 1_577_836_800, 70.0])

    # ---- 官方命令行
    def test_cli_quota_is_opt_in_cached_and_runs_in_a_stripped_environment(self):
        self.login()
        binary = os.path.join(self.grok_home, "bin", "grok")
        os.makedirs(os.path.dirname(binary))
        with open(binary, "w", encoding="utf-8") as out:
            out.write("synthetic")
        os.chmod(binary, 0o700)

        def fake_cli(argv):
            return Completed(0, json.dumps({"status": "ok", "plan": "Premium", "period": "weekly",
                                            "usedPercent": 53.846154,
                                            "resetsAt": "2026-07-21T08:24:06Z"}).encode())

        ctx = self.context(env={"TOKEI_ZED_API_TOKEN": "synthetic"}, on_run=fake_cli)
        # 没开"实时额度"：不跑命令，也不联网
        self.assertEqual(grok.fetch(ctx), {})
        self.assertEqual((ctx.commands, ctx.requests), ([], []))

        self.turn_on_live()
        got = grok.fetch(ctx)
        self.assertEqual(got, grok.fetch(ctx))
        self.assertEqual([got["source"], got["pct"], got["window"]], ["cli", 53.846154, "week"])
        self.assertEqual(len(ctx.commands), 1)
        call = ctx.commands[0]
        self.assertEqual(call["argv"], [binary, "usage", "--json"])
        self.assertNotIn("TOKEI_ZED_API_TOKEN", call["env"])
        self.assertEqual(call["cwd"], self.grok_home)
        self.assertEqual(ctx.requests, [])
    def test_only_the_xai_oauth_profile_supplies_the_token(self):
        self.login(token="official")
        with open(self.auth, encoding="utf-8") as src:
            genuine = json.load(src)
        stranger = {"https://sso.example.net::id": {"key": "foreign", "auth_mode": "oidc"}}
        with open(self.auth, "w", encoding="utf-8") as out:
            json.dump({**stranger, **genuine}, out)
        self.assertEqual(grok._token(self.grok_home, NOW), ("official", False))
        with open(self.auth, "w", encoding="utf-8") as out:
            json.dump(stranger, out)
        self.assertEqual(grok._token(self.grok_home, NOW), (None, False))

    # ---- 账单接口
    def test_live_fetch_authenticates_and_persists_the_result(self):
        self.turn_on_live()
        self.login()
        payload = self.weekly(33.0, products=[{"product": "GrokBuild", "usagePercent": 30.0},
                                              {"product": "Api", "usagePercent": 3.0},
                                              {"product": "GrokChat"}])
        ctx = self.context(ok_json(payload))
        got = grok.fetch(ctx)

        self.assertEqual(len(ctx.requests), 1)
        sent = ctx.requests[0]
        self.assertEqual((sent["url"], sent["headers"]["Authorization"]), (grok.BILLING_URL, "Bearer test-token"))
        self.assertEqual([got["pct"], got["source"], got["window"]], [33.0, "live", "week"])
        self.assertIsNotNone(got["reset"])
        # GrokChat 没给 usagePercent 时 pct 为 None（界面会过滤），但条目要保留
        self.assertEqual([(p["name"], p["pct"]) for p in got["products"]],
                         [("GrokBuild", 30.0), ("Api", 3.0), ("GrokChat", None)])
        with open(self.state, encoding="utf-8") as src:
            saved = json.load(src)
        self.assertEqual([saved["quota"]["pct"], saved["source"]], [33.0, "live"])

    def test_a_redirect_counts_as_failure_not_as_a_reading(self):
        # 新采集器从不跟随跳转（令牌不会被带去别的主机）：3xx 视为失败
        self.turn_on_live()
        self.login()
        bounce = Response(302, {"Location": "https://example.invalid/billing"},
                          json.dumps({"config": {"creditUsagePercent": 20.0}}).encode())
        ctx = self.context(bounce)
        got = grok.fetch(ctx)

        self.assertEqual([r["url"] for r in ctx.requests], [grok.BILLING_URL])
        self.assertNotIn("pct", got)
        with open(self.state, encoding="utf-8") as src:
            self.assertIn("last_failure_at", json.load(src))

    def test_out_of_range_percentages_are_clamped_or_dropped(self):
        cfg = {"creditUsagePercent": 140,
               "productUsage": [{"product": "GrokBuild", "usagePercent": -3},
                                {"product": "Api", "usagePercent": float("inf")}]}
        got = grok.reading_from_config(cfg, 1_700_000_000)
        self.assertEqual([got["pct"], got["products"][0]["pct"]], [100.0, 0.0])
        self.assertIsNone(got["products"][1]["pct"])

    def test_live_response_in_its_real_shape_yields_the_product_split(self):
        """贴近真实接口：creditUsagePercent 加 productUsage 的占用拆分。"""
        self.turn_on_live()
        self.login()
        opened, closed = "2026-07-14T08:24:06.864825+00:00", "2026-07-21T08:24:06.864825+00:00"
        payload = {"config": {
            "currentPeriod": {"type": "USAGE_PERIOD_TYPE_WEEKLY", "start": opened, "end": closed},
            "creditUsagePercent": 54.0,
            "productUsage": [{"product": "GrokBuild", "usagePercent": 52.0},
                             {"product": "Api", "usagePercent": 2.0}, {"product": "GrokChat"}],
            "isUnifiedBillingUser": True, "billingPeriodStart": opened, "billingPeriodEnd": closed}}
        got = grok.fetch(self.context(ok_json(payload)))

        self.assertEqual([got["pct"], got["source"]], [54.0, "live"])
        pairs = [(p["name"], p["pct"]) for p in got["products"][:2]]
        self.assertEqual(pairs, [("GrokBuild", 52.0), ("Api", 2.0)])
        # 分产品占比之和应当接近总已用（接口会四舍五入）
        self.assertAlmostEqual(sum(p["pct"] for p in got["products"] if p["pct"] is not None), 54.0, places=5)

    def test_live_failure_falls_back_to_the_local_log(self):
        self.turn_on_live()
        self.login()
        dump_lines(self.log, [billing_entry(41.0, PERIOD_OPEN, PERIOD_CLOSE, ts=MORNING)])
        got = grok.fetch(self.context(OSError("network down")))
        self.assertEqual([got["pct"], got["source"], got["plan"]], [41.0, "log", "SuperGrok"])

    def test_no_login_token_means_no_live_request(self):
        self.turn_on_live()
        dump_lines(self.log, [billing_entry(22.0, PERIOD_OPEN, PERIOD_CLOSE, ts=MORNING)])
        ctx = self.context(ok_json(self.weekly(88.0)))
        got = grok.fetch(ctx)
        self.assertEqual(ctx.requests, [])
        self.assertEqual([got["source"], got["pct"]], ["log", 22.0])
    # ---- 令牌过期
    def test_an_expired_login_skips_the_request_and_tells_the_ui(self):
        """令牌过期后不再白敲接口，并让界面知道当前不是实时值。"""
        self.turn_on_live()
        self.login(expires_at="2026-07-19T10:00:00.028992Z")
        dump_lines(self.log, [billing_entry(41.0, PERIOD_OPEN, PERIOD_CLOSE, ts=MORNING)])
        ctx = self.context(ok_json(self.weekly(88.0)))
        got = grok.fetch(ctx)

        self.assertEqual(ctx.requests, [])
        self.assertEqual([got["pct"], got["source"]], [41.0, "log"])
        self.assertTrue(got["auth_expired"])
    def test_an_expired_login_with_no_local_reading_still_says_so(self):
        self.turn_on_live()
        self.login(expires_at="2026-07-19T10:00:00Z")
        ctx = self.context(ok_json(self.weekly(88.0)))
        got = grok.fetch(ctx)

        self.assertEqual(ctx.requests, [])
        self.assertEqual(got, {"auth_expired": True})
    def test_a_token_seconds_from_expiry_is_treated_as_expired(self):
        self.login(expires_at="2026-07-19T12:00:30Z")
        self.assertEqual(grok._token(self.grok_home, NOW), ("test-token", True))
        self.login(expires_at="2026-07-19T18:00:00Z")
        self.assertEqual(grok._token(self.grok_home, NOW), ("test-token", False))
    def test_valid_or_undated_tokens_do_query_live(self):
        for deadline in ("2026-07-19T18:00:00Z", None):
            with self.subTest(expires_at=deadline):
                if os.path.exists(self.state):
                    os.remove(self.state)
                self.turn_on_live()
                self.login(expires_at=deadline)
                ctx = self.context(ok_json(self.weekly(33.0)))
                got = grok.fetch(ctx)
                self.assertEqual(len(ctx.requests), 1)
                self.assertEqual([got["pct"], got["source"]], [33.0, "live"])
                self.assertFalse(got.get("auth_expired", False))

    # ---- 并入输出
    def test_place_merges_the_quota_into_the_grok_block(self):
        """最终输出里的 grok 块要带上 pct/reset/products/source，用量部分（model）保持原样。"""
        self.turn_on_live()
        self.login()
        feed = [{"product": "GrokBuild", "usagePercent": 10.0}, {"product": "Api", "usagePercent": 2.5}]
        got = grok.fetch(self.context(ok_json(self.weekly(12.5, products=feed))))
        out = {"grok": {"ranges": {"today": {}}, "model": "grok-4.5"}}
        grok.place(out, got)

        block = out["grok"]
        self.assertEqual([block["pct"], block["reset"]], [12.5, common.iso_epoch(PERIOD_CLOSE)])
        self.assertEqual([block["source"], block["window"]], ["live", "week"])
        self.assertEqual((block["products"][1]["name"], block["products"][1]["pct"]), ("Api", 2.5))
        self.assertEqual(block["model"], "grok-4.5")
        self.assertEqual(len(out["quota_identity"]["grok"]), 64)

    # ---- 缓存与退避
    def test_exhausted_cache_is_reused_until_its_reset(self):
        """用量到 100% 且重置还在未来时，哪怕超过 TTL 也沿用缓存，不再轮询。"""
        common.write_json(self.state, {"fetched_at": NOW - 600, "source": "live", "quota": {
            "pct": 100.0, "reset": NOW + 3600, "plan": "SuperGrok", "window": "week"}})
        slow = common.EXHAUSTED_RECHECK
        hit = grok._saved(NOW, grok.LIVE_TTL, exhausted_max_age=slow)
        self.assertIsNotNone(hit)
        self.assertEqual(hit["pct"], 100.0)

        # 本地兜底路径不传 exhausted_max_age，时效不变
        self.assertIsNone(grok._saved(NOW, grok.LIVE_TTL))
        # 耗尽后只是放慢复查：过了复查间隔照样重新查
        self.assertIsNone(grok._saved(NOW + slow, grok.LIVE_TTL, exhausted_max_age=slow))
        self.assertIsNone(grok._saved(NOW + 3601, grok.LIVE_TTL, exhausted_max_age=slow))

    def test_a_failed_live_call_backs_off_instead_of_retrying_at_once(self):
        self.turn_on_live()
        self.login("tok-1")
        ctx = self.context(OSError("down"))
        grok.fetch(ctx)
        grok.fetch(ctx)

        self.assertEqual(len(ctx.requests), 1)
        with open(self.state, encoding="utf-8") as src:
            self.assertIn("last_failure_at", json.load(src))

    def test_cache_whose_reset_has_passed_is_not_served(self):
        self.turn_on_live()
        self.login("tok-1")
        who = hashlib.sha256(b"tok-1").hexdigest()
        common.write_json(self.state, {"fetched_at": NOW - 10, "source": "live", "quota": {
            "pct": 80.0, "reset": NOW - 1, "source": "live", "_identity": who}})
        fresh = self.weekly(0.0, begin="2026-07-19T12:00:00+00:00", finish="2026-07-26T12:00:00+00:00")
        ctx = self.context(ok_json(fresh))
        got = grok.fetch(ctx)

        self.assertEqual(len(ctx.requests), 1)
        self.assertEqual(got["pct"], 0.0)
if __name__ == '__main__':
    raise SystemExit(unittest.main())
