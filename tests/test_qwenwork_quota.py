"""千问办公额度（新采集器 collector/quotas/qwenwork.py）：本机 MCP 适配器配置、回答解析、缓存与降级。"""
import json
import os
import stat
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from collector.quotas import qwenwork
from collector.quotas.context import Context, Response

NOW = 1765760400.0   # 固定时刻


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
        self.requests.append({"url": url, "method": method, "headers": dict(headers or {}), "body": body})
        if self.handler is None:
            raise AssertionError("不该发请求: " + url)
        return self.handler(url)


class QwenWorkQuotaTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="qwenwork-quota-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.state_dir = self.root / ".tokei"
        patcher = mock.patch.dict(os.environ, {"HOME": str(self.root), "TOKEI_HOME": str(self.state_dir)})
        patcher.start()
        self.addCleanup(patcher.stop)
        self.env = {}
        self.cache_path = self.state_dir / "qwenwork_quota_cache.json"

    def ctx(self, handler=None):
        return FakeContext(dict(self.env), handler)

    def configure(self, root=None, *, enabled=True, url="http://127.0.0.1:54365"):
        root = root or self.root
        self.config_path = root / ".qwenworkcn" / "mcp-adaptor.config"
        self.status_path = root / ".qwenworkcn" / ".status.json"
        self.config_path.parent.mkdir(parents=True, exist_ok=True)
        self.state_dir.mkdir(parents=True, exist_ok=True)
        (self.state_dir / "config.json").write_text(
            json.dumps({"qwenwork_quota_enabled": enabled}), encoding="utf-8")
        token = "a" * 64
        self.config_path.write_text(json.dumps({"url": url, "token": token}), encoding="utf-8")
        self.config_path.chmod(0o600)
        self.status_path.write_text("{}", encoding="utf-8")
        self.status_path.chmod(0o600)
        return token

    @property
    def home(self):
        return str(self.root / ".qwenworkcn")

    @staticmethod
    def usage_payload(data):
        return {
            "jsonrpc": "2.0",
            "id": 1,
            "result": {
                "structuredContent": {
                    "ok": True,
                    "key": "qwenwork.usage",
                    "data": data,
                }
            },
        }

    @staticmethod
    def real_shape():
        return {
            "available": True,
            "aggregateRemainingPercent": None,
            "isQuotaExceeded": False,
            "expiresAt": None,
            "planExpiration": None,
            "segments": [{
                "id": "plan",
                "kind": "plan_credits",
                "total": 0,
                "used": 0,
                "remaining": 2100,
                "percentageUsed": 0,
                "unit": "credits",
                "renewsAt": None,
                "planExpiration": None,
            }],
            # These aliases mirror the segment and must not be added again.
            "planCredits": {
                "total": 0,
                "used": 0,
                "remaining": 2100,
                "percentage": 0,
                "unit": "credits",
            },
            "addOnCredits": None,
            "sharedResourcePackage": None,
            "sharedAddOnCredits": None,
            "isTeamPlan": False,
        }

    def test_disabled_by_default_never_calls_local_adapter(self):
        self.configure(enabled=False)
        with mock.patch.object(qwenwork, "_call") as rpc:
            self.assertEqual(qwenwork.fetch(self.ctx()), {})
            rpc.assert_not_called()

    def test_environment_can_force_enable_or_disable(self):
        self.configure(enabled=True)
        self.env["TOKEI_QWENWORK_QUOTA"] = "0"
        self.assertFalse(qwenwork._enabled(self.ctx()))
        (self.state_dir / "config.json").write_text(
            json.dumps({"qwenwork_quota_enabled": False}), encoding="utf-8")
        self.env["TOKEI_QWENWORK_QUOTA"] = "1"
        self.assertTrue(qwenwork._enabled(self.ctx()))

    def test_config_requires_private_regular_file_and_strict_loopback_url(self):
        token = self.configure()
        config = qwenwork.read_config(self.home)
        self.assertEqual(config["port"], 54365)
        self.assertEqual(config["token"], token)
        self.assertNotIn(token, config["marker"])

        path = self.config_path
        path.chmod(0o644)
        self.assertIsNone(qwenwork.read_config(self.home))
        path.chmod(0o600)
        path.write_text(json.dumps({
            "url": "http://localhost:54365", "token": token,
        }), encoding="utf-8")
        path.chmod(0o600)
        self.assertIsNone(qwenwork.read_config(self.home))

        path.unlink()
        target = self.root / "capability.json"
        target.write_text(json.dumps({
            "url": "http://127.0.0.1:54365", "token": token,
        }), encoding="utf-8")
        target.chmod(0o600)
        path.symlink_to(target)
        self.assertIsNone(qwenwork.read_config(self.home))

    def test_config_rejects_symlinks_without_o_nofollow(self):
        self.configure()
        path = self.config_path
        target = self.root / "target.json"
        path.replace(target)
        path.symlink_to(target)
        with mock.patch.object(qwenwork.os, "O_NOFOLLOW", 0, create=True), \
                mock.patch.object(qwenwork.os, "open", wraps=os.open) as opened:
            self.assertIsNone(qwenwork.read_config(self.home))
            opened.assert_not_called()

    def test_config_rejects_file_replaced_between_stat_and_open(self):
        self.configure()
        path = self.config_path
        replacement = self.root / "replacement.json"
        replacement.write_bytes(path.read_bytes())
        replacement.chmod(0o600)
        real_open = os.open

        def replace_before_open(filename, flags):
            replacement.replace(path)
            return real_open(filename, flags)

        with mock.patch.object(qwenwork.os, "open", side_effect=replace_before_open):
            self.assertIsNone(qwenwork.read_config(self.home))

    def test_normalizes_real_shape_without_double_counting_alias(self):
        quota = qwenwork.normalize(self.real_shape(), 1_786_650_000)
        self.assertTrue(quota["available"])
        self.assertEqual(quota["remaining"], 2100)
        self.assertIsNone(quota["remaining_pct"])
        self.assertEqual(len(quota["segments"]), 1)
        self.assertEqual(quota["segments"][0]["remaining"], 2100)
        self.assertIsNone(quota["segments"][0]["percentage_used"])
        self.assertFalse(quota["exceeded"])
        self.assertFalse(quota["stale"])

    def test_alias_fallback_and_shared_package_stay_separate(self):
        quota = qwenwork.normalize({
            "available": True,
            "aggregateRemainingPercent": "72.5",
            "planCredits": {
                "remaining": "100", "total": 500, "percentage": 80, "unit": "credits",
            },
            "addOnCredits": {
                "remaining": 40, "total": 100, "percentage": 60, "unit": "credits",
            },
            "sharedResourcePackage": {
                "cap": 10000, "used": 2500, "remaining": 7500,
                "percentage": 25, "unit": "requests",
            },
            "isTeamPlan": True,
        }, NOW)
        self.assertEqual(quota["remaining"], 140)
        self.assertEqual(quota["remaining_pct"], 72.5)
        self.assertEqual(quota["shared"]["remaining"], 7500)
        self.assertEqual(quota["shared"]["unit"], "requests")
        self.assertTrue(quota["is_team"])

    def test_shared_add_on_alias_is_not_added_to_personal_balance(self):
        quota = qwenwork.normalize({
            "available": True,
            "planCredits": {"remaining": 100, "total": 500, "unit": "credits"},
            "sharedAddOnCredits": {
                "remaining": 700, "total": 1000, "percentage": 30, "unit": "credits",
            },
        }, NOW)
        self.assertEqual(quota["remaining"], 100)
        self.assertEqual(len(quota["segments"]), 1)
        self.assertEqual(quota["shared"]["remaining"], 700)

    def test_invalid_numbers_are_dropped_and_percentages_clamped(self):
        quota = qwenwork.normalize({
            "available": True,
            "aggregateRemainingPercent": 140,
            "segments": [{
                "id": "plan", "kind": "plan_credits", "unit": "credits",
                "remaining": float("nan"), "total": -3, "percentageUsed": -20,
            }],
        }, NOW)
        self.assertEqual(quota["remaining_pct"], 100)
        self.assertIsNone(quota["remaining"])
        self.assertEqual(quota["segments"][0]["total"], 0)
        self.assertIsNone(quota["segments"][0]["percentage_used"])

    def test_non_credit_segments_are_not_added_to_personal_balance(self):
        quota = qwenwork.normalize({
            "available": True,
            "segments": [
                {"id": "plan", "kind": "plan_credits", "remaining": 100,
                 "unit": "credits"},
                {"id": "requests", "kind": "plan_credits", "remaining": 7500,
                 "unit": "requests"},
            ],
        }, NOW)
        self.assertEqual(quota["remaining"], 100)
        self.assertEqual(len(quota["segments"]), 2)

    def test_extracts_structured_and_text_mcp_envelopes(self):
        data = self.real_shape()
        self.assertEqual(
            qwenwork.resource(self.usage_payload(data))["segments"][0]["remaining"],
            2100,
        )
        text_payload = {
            "result": {"content": [{
                "type": "text",
                "text": json.dumps({"ok": True, "key": "qwenwork.usage", "data": data}),
            }]}
        }
        self.assertEqual(
            qwenwork.resource(text_payload)["planCredits"]["remaining"], 2100)
        wrong_key = self.usage_payload(data)
        wrong_key["result"]["structuredContent"]["key"] = "qwenwork.account"
        self.assertIsNone(qwenwork.resource(wrong_key))

    def test_rpc_posts_only_fixed_read_resource_and_parses_sse(self):
        token = "b" * 64
        payload = self.usage_payload(self.real_shape())
        body = ("event: message\ndata: " + json.dumps(payload) + "\n\n").encode("utf-8")
        ctx = self.ctx(lambda url: Response(200, {"Content-Type": "text/event-stream"}, body))

        result = qwenwork._call(ctx, {"port": 54365, "token": token})

        self.assertEqual(result["result"]["structuredContent"]["key"], "qwenwork.usage")
        self.assertEqual(len(ctx.requests), 1)
        request = ctx.requests[0]
        self.assertEqual(request["method"], "POST")
        self.assertEqual(request["url"], "http://127.0.0.1:54365/")
        request_json = json.loads(request["body"])
        self.assertEqual(request_json["method"], "tools/call")
        self.assertEqual(request_json["params"], {
            "name": "qw_query", "arguments": {"key": "qwenwork.usage"},
        })
        self.assertEqual(request["headers"]["x-api-key"], token)

    def test_scan_writes_private_token_free_cache_and_reuses_it(self):
        token = self.configure()
        payload = self.usage_payload(self.real_shape())
        with mock.patch.object(qwenwork, "_call", return_value=payload) as rpc:
            quota = qwenwork.fetch(self.ctx())
            self.assertEqual(quota["remaining"], 2100)
            self.assertEqual(rpc.call_count, 1)

        cache_text = self.cache_path.read_text(encoding="utf-8")
        self.assertNotIn(token, cache_text)
        self.assertEqual(stat.S_IMODE(self.cache_path.stat().st_mode), 0o600)

        with mock.patch.object(qwenwork, "_call") as rpc:
            cached = qwenwork.fetch(self.ctx())
            rpc.assert_not_called()
        self.assertEqual(cached["remaining"], 2100)
        self.assertEqual(cached["source"], "mcp")
        self.assertFalse(cached["stale"])

    def test_failed_refresh_uses_matching_short_fallback_as_stale(self):
        self.configure()
        payload = self.usage_payload(self.real_shape())
        with mock.patch.object(qwenwork, "_call", return_value=payload):
            qwenwork.fetch(self.ctx())

        cached = json.loads(self.cache_path.read_text(encoding="utf-8"))
        cached["fetched_at"] = NOW - 400
        self.cache_path.write_text(json.dumps(cached), encoding="utf-8")
        self.cache_path.chmod(0o600)

        with mock.patch.object(qwenwork, "_call", return_value=None) as rpc:
            fallback = qwenwork.fetch(self.ctx())
        self.assertEqual(rpc.call_count, 2)
        self.assertEqual(fallback["remaining"], 2100)
        self.assertEqual(fallback["source"], "cache")
        self.assertTrue(fallback["stale"])

    def test_status_generation_change_invalidates_fresh_cache(self):
        self.configure()
        with mock.patch.object(qwenwork, "_call", return_value=self.usage_payload(self.real_shape())):
            qwenwork.fetch(self.ctx())

        self.status_path.write_text('{"generation":2}', encoding="utf-8")
        self.status_path.chmod(0o600)
        changed = self.real_shape()
        changed["segments"][0]["remaining"] = 500
        changed["planCredits"]["remaining"] = 500
        with mock.patch.object(qwenwork, "_call", return_value=self.usage_payload(changed)) as rpc:
            quota = qwenwork.fetch(self.ctx())
        self.assertEqual(rpc.call_count, 1)
        self.assertEqual(quota["remaining"], 500)

    def test_unavailable_account_clears_previous_quota(self):
        self.configure()
        with mock.patch.object(qwenwork, "_call", return_value=self.usage_payload(self.real_shape())):
            qwenwork.fetch(self.ctx())

        cached = json.loads(self.cache_path.read_text(encoding="utf-8"))
        cached["fetched_at"] = NOW - 400
        self.cache_path.write_text(json.dumps(cached), encoding="utf-8")
        self.cache_path.chmod(0o600)
        unavailable = self.usage_payload({"available": False})
        with mock.patch.object(qwenwork, "_call", return_value=unavailable) as rpc:
            self.assertEqual(qwenwork.fetch(self.ctx()), {})
        self.assertEqual(rpc.call_count, 1)
        self.assertFalse(self.cache_path.exists())


if __name__ == "__main__":
    unittest.main()
