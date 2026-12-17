"""千问办公额度（collector/quotas/qwenwork.py）：本机 MCP 适配器的配置、应答解析、缓存与降级。"""
import json, os, stat, sys, tempfile, unittest
import unittest.mock as mock
import pathlib
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from collector.quotas import qwenwork
from collector.quotas.context import Context, Response

NOW = 1765760400.0  # 钉死的当前时刻
TOKEN_A = "a" * 64


class OfflineContext(Context):
    """时间固定，请求先记录再交给 handler 应答；没给 handler 就当作不该联网。"""

    def __init__(self, env, handler=None):
        super().__init__(env=env)
        self.handler = handler
        self.requests = []

    def now(self):
        return NOW

    def request(self, url, *, method="GET", headers=None, body=None, timeout=5, max_bytes=1 << 20,
                insecure_loopback_tls=False):
        self.requests.append(dict(url=url, method=method, headers=dict(headers or {}), body=body))
        if self.handler is None:
            raise AssertionError("不该发请求: " + url)
        return self.handler(url)
def envelope(data):
    """MCP 的 structuredContent 应答外壳。"""
    return {"jsonrpc": "2.0", "id": 1,
            "result": {"structuredContent": {"ok": True, "key": "qwenwork.usage", "data": data}}}


def live_account():
    """真实账号的返回形态：planCredits 只是 segments[0] 的别名，不能重复累加。"""
    plan_segment = {"id": "plan", "kind": "plan_credits", "total": 0, "used": 0, "remaining": 2100,
                    "percentageUsed": 0, "unit": "credits", "renewsAt": None, "planExpiration": None}
    alias = {"total": 0, "used": 0, "remaining": 2100, "percentage": 0, "unit": "credits"}
    return {"available": True, "aggregateRemainingPercent": None, "isQuotaExceeded": False,
            "expiresAt": None, "planExpiration": None, "segments": [plan_segment],
            "planCredits": alias, "addOnCredits": None, "sharedResourcePackage": None,
            "sharedAddOnCredits": None, "isTeamPlan": False}


class AdapterQuotaTests(unittest.TestCase):
    def setUp(self) -> None:
        self.scratch = tempfile.TemporaryDirectory(prefix="qwenwork-q-")
        self.addCleanup(self.scratch.cleanup)
        self.root = pathlib.Path(self.scratch.name)
        self.state_dir = self.root / ".tokei"
        env = mock.patch.dict(os.environ, {"HOME": str(self.root), "TOKEI_HOME": str(self.state_dir)})
        env.start()
        self.addCleanup(env.stop)
        self.env = {}
        self.cache_path = self.state_dir / "qwenwork_quota_cache.json"

    def context(self, handler=None):
        return OfflineContext(dict(self.env), handler)

    def install(self, root=None, *, enabled=True, url="http://127.0.0.1:54365"):
        base = root or self.root
        self.config_path = base / ".qwenworkcn" / "mcp-adaptor.config"
        self.status_path = base / ".qwenworkcn" / ".status.json"
        self.config_path.parent.mkdir(parents=True, exist_ok=True)
        self.state_dir.mkdir(parents=True, exist_ok=True)
        (self.state_dir / "config.json").write_text(json.dumps({"qwenwork_quota_enabled": enabled}), encoding="utf-8")
        self.config_path.write_text(json.dumps({"url": url, "token": TOKEN_A}), encoding="utf-8")
        self.config_path.chmod(0o600)
        self.status_path.write_text("{}", encoding="utf-8")
        self.status_path.chmod(0o600)
        return TOKEN_A
    @property
    def app_home(self):
        return str(self.root / ".qwenworkcn")

    def prime_cache(self, data=None):
        with mock.patch.object(qwenwork, "_call", return_value=envelope(data or live_account())):
            qwenwork.fetch(self.context())
    def age_cache(self, seconds=400):
        saved = json.loads(self.cache_path.read_text(encoding="utf-8"))
        saved["fetched_at"] = NOW - seconds
        self.cache_path.write_text(json.dumps(saved), encoding="utf-8")
        self.cache_path.chmod(0o600)
    def test_off_by_default_so_the_local_adapter_is_never_contacted(self):
        self.install(enabled=False)
        with mock.patch.object(qwenwork, "_call") as rpc:
            self.assertEqual(qwenwork.fetch(self.context()), {})
        rpc.assert_not_called()
    def test_env_variable_overrides_the_saved_switch_both_ways(self):
        self.install(enabled=True)
        self.env["TOKEI_QWENWORK_QUOTA"] = "0"
        self.assertFalse(qwenwork._enabled(self.context()))
        (self.state_dir / "config.json").write_text(json.dumps({"qwenwork_quota_enabled": False}), encoding="utf-8")
        self.env["TOKEI_QWENWORK_QUOTA"] = "1"
        self.assertTrue(qwenwork._enabled(self.context()))

    def test_config_must_be_private_regular_file_with_exact_loopback_url(self):
        token = self.install()
        parsed = qwenwork.read_config(self.app_home)
        self.assertEqual((parsed["port"], parsed["token"]), (54365, token))
        self.assertNotIn(token, parsed["marker"])

        cfg = self.config_path
        cfg.chmod(0o644)
        self.assertIsNone(qwenwork.read_config(self.app_home))
        cfg.chmod(0o600)
        cfg.write_text(json.dumps({"url": "http://localhost:54365", "token": token}), encoding="utf-8")
        cfg.chmod(0o600)
        self.assertIsNone(qwenwork.read_config(self.app_home))

        cfg.unlink()
        real = self.root / "capability.json"
        real.write_text(json.dumps({"url": "http://127.0.0.1:54365", "token": token}), encoding="utf-8")
        real.chmod(0o600)
        cfg.symlink_to(real)
        self.assertIsNone(qwenwork.read_config(self.app_home))

    def test_symlinked_config_is_refused_even_without_o_nofollow(self):
        self.install()
        cfg = self.config_path
        moved = self.root / "target.json"
        cfg.replace(moved)
        cfg.symlink_to(moved)
        with mock.patch.object(qwenwork.os, "O_NOFOLLOW", 0, create=True), \
                mock.patch.object(qwenwork.os, "open", wraps=os.open) as opener:
            self.assertIsNone(qwenwork.read_config(self.app_home))
        opener.assert_not_called()

    def test_config_swapped_between_stat_and_open_is_refused(self):
        self.install()
        cfg = self.config_path
        swap = self.root / "replacement.json"
        swap.write_bytes(cfg.read_bytes())
        swap.chmod(0o600)
        genuine_open = os.open

        def swap_then_open(filename, flags):
            swap.replace(cfg)
            return genuine_open(filename, flags)

        with mock.patch.object(qwenwork.os, "open", side_effect=swap_then_open):
            self.assertIsNone(qwenwork.read_config(self.app_home))

    def test_live_shape_is_read_without_counting_the_alias_twice(self):
        got = qwenwork.normalize(live_account(), 1_786_650_000)
        self.assertTrue(got["available"])
        self.assertEqual((got["remaining"], len(got["segments"])), (2100, 1))
        self.assertIsNone(got["remaining_pct"])
        self.assertEqual(got["segments"][0]["remaining"], 2100)
        self.assertIsNone(got["segments"][0]["percentage_used"])
        self.assertEqual((got["exceeded"], got["stale"]), (False, False))

    def test_alias_fallback_keeps_shared_package_apart(self):
        got = qwenwork.normalize({
            "isTeamPlan": True, "aggregateRemainingPercent": "72.5", "available": True,
            "planCredits": {"remaining": "100", "total": 500, "percentage": 80, "unit": "credits"},
            "addOnCredits": {"remaining": 40, "total": 100, "percentage": 60, "unit": "credits"},
            "sharedResourcePackage": {"cap": 10000, "used": 2500, "remaining": 7500,
                                      "percentage": 25, "unit": "requests"},
        }, NOW)
        self.assertEqual([got["remaining"], got["remaining_pct"]], [100 + 40, 72.5])
        self.assertEqual((got["shared"]["remaining"], got["shared"]["unit"]), (7500, "requests"))
        self.assertTrue(got["is_team"])
    def test_shared_add_on_alias_stays_out_of_the_personal_balance(self):
        got = qwenwork.normalize({
            "planCredits": {"unit": "credits", "remaining": 100, "total": 500},
            "available": 1 == 1,
            "sharedAddOnCredits": {"remaining": 700, "total": 1000, "percentage": 30, "unit": "credits"},
        }, NOW)
        self.assertEqual((got["remaining"], len(got["segments"])), (100, 1))
        self.assertEqual(got["shared"]["remaining"], 700)

    def test_nonsense_numbers_are_dropped_and_percentages_clamped(self):
        broken = {"id": "plan", "kind": "plan_credits", "unit": "credits",
                  "remaining": float("nan"), "total": -3, "percentageUsed": -20}
        got = qwenwork.normalize({"available": True, "aggregateRemainingPercent": 140, "segments": [broken]}, NOW)
        self.assertEqual(got["remaining_pct"], 100)
        self.assertIsNone(got["remaining"])
        self.assertEqual(got["segments"][0]["total"], 0)
        self.assertIsNone(got["segments"][0]["percentage_used"])

    def test_only_credit_unit_segments_feed_the_personal_balance(self):
        got = qwenwork.normalize({"available": True, "segments": [
            {"id": "plan", "kind": "plan_credits", "remaining": 100, "unit": "credits"},
            {"id": "requests", "kind": "plan_credits", "remaining": 7500, "unit": "requests"},
        ]}, NOW)
        self.assertEqual((got["remaining"], len(got["segments"])), (100, 2))

    def test_both_mcp_envelope_styles_are_unwrapped(self):
        data = live_account()
        self.assertEqual(qwenwork.resource(envelope(data))["segments"][0]["remaining"], 2100)
        as_text = {"result": {"content": [{"type": "text", "text": json.dumps(
            {"ok": True, "key": "qwenwork.usage", "data": data})}]}}
        self.assertEqual(qwenwork.resource(as_text)["planCredits"]["remaining"], 2100)
        other_key = envelope(data)
        other_key["result"]["structuredContent"]["key"] = "qwenwork.account"
        self.assertIsNone(qwenwork.resource(other_key))

    def test_rpc_sends_one_fixed_query_and_reads_event_stream(self):
        token = "b" * 63 + "c"
        body = ("event: message\ndata: " + json.dumps(envelope(live_account())) + "\n\n").encode("utf-8")
        ctx = self.context(lambda url: Response(200, {"Content-Type": "text/event-stream"}, body))

        reply = qwenwork._call(ctx, {"port": 54365, "token": token})

        self.assertEqual(reply["result"]["structuredContent"]["key"], "qwenwork.usage")
        self.assertEqual(len(ctx.requests), 1)
        sent = ctx.requests[0]
        self.assertEqual((sent["method"], sent["url"]), ("POST", "http://127.0.0.1:54365/"))
        wire = json.loads(sent["body"])
        self.assertEqual(wire["method"], "tools/call")
        self.assertEqual(wire["params"], {"name": "qw_query", "arguments": {"key": "qwenwork.usage"}})
        self.assertEqual(sent["headers"]["x-api-key"], token)

    def test_fetch_caches_privately_without_the_token_and_reuses_it(self):
        token = self.install()
        with mock.patch.object(qwenwork, "_call", return_value=envelope(live_account())) as rpc:
            first = qwenwork.fetch(self.context())
        self.assertEqual((first["remaining"], rpc.call_count), (2100, 1))

        self.assertNotIn(token, self.cache_path.read_text(encoding="utf-8"))
        self.assertEqual(stat.S_IMODE(self.cache_path.stat().st_mode), 0o600)

        with mock.patch.object(qwenwork, "_call") as rpc:
            again = qwenwork.fetch(self.context())
        rpc.assert_not_called()
        self.assertEqual([again["remaining"], again["source"], again["stale"]], [2100, "mcp", False])

    def test_failed_refresh_falls_back_to_a_recent_matching_cache_as_stale(self):
        self.install()
        self.prime_cache()
        self.age_cache(400)
        with mock.patch.object(qwenwork, "_call", return_value=None) as rpc:
            served = qwenwork.fetch(self.context())
        self.assertEqual(rpc.call_count, 2)
        self.assertEqual([served["remaining"], served["source"], served["stale"]], [2100, "cache", True])

    def test_new_status_generation_invalidates_even_a_fresh_cache(self):
        self.install()
        self.prime_cache()
        self.status_path.write_text('{"generation":2}', encoding="utf-8")
        self.status_path.chmod(0o600)
        newer = live_account()
        newer["segments"][0]["remaining"] = newer["planCredits"]["remaining"] = 500
        with mock.patch.object(qwenwork, "_call", return_value=envelope(newer)) as rpc:
            got = qwenwork.fetch(self.context())
        self.assertEqual((rpc.call_count, got["remaining"]), (1, 500))

    def test_account_reported_unavailable_wipes_the_old_reading(self):
        self.install()
        self.prime_cache()
        self.age_cache(400)
        with mock.patch.object(qwenwork, "_call", return_value=envelope({"available": False})) as rpc:
            self.assertEqual(qwenwork.fetch(self.context()), {})
        self.assertEqual(rpc.call_count, 1)
        self.assertFalse(self.cache_path.exists())
if __name__ == '__main__':
    raise SystemExit(unittest.main())
