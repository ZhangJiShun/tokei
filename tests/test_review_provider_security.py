"""Synthetic quota identities only; no native credential loader or real requests.

直接测新采集器的 collector/quotas（运行器、Cursor/Grok Bot、Codex、Grok、公共请求）和 collector/sync.py。
联网换成假的 Context：只记下请求、不真联网；状态文件都放进临时 HOME。
"""
import json
import os
import sys
import unittest
import urllib.error
from datetime import datetime, timezone
from unittest import mock

_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(_HERE))
sys.path.insert(0, os.path.join(_HERE, "collector"))

from collector import quotas, sync  # noqa: E402
from collector.quotas import codex, common, cursor, grok, grok_bot  # noqa: E402
from collector.quotas.context import Context, Response  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402

NOW = datetime(2026, 7, 19, 12, 0, tzinfo=timezone.utc).timestamp()
WEEK_START, WEEK_END = "2026-07-14T08:24:06+00:00", "2026-07-21T08:24:06+00:00"


class FakeContext(Context):
    """固定时钟；请求按 answer 应答（默认断网），并记下 URL；不跑命令。"""

    def __init__(self, env, answer=None):
        super().__init__(env=env)
        self.answer = answer
        self.requests = []

    def now(self):
        return NOW

    def request(self, url, **kwargs):
        self.requests.append(url)
        if self.answer is None:
            raise OSError("mock offline")
        return self.answer(url)

    def run(self, argv, **kwargs):
        raise FileNotFoundError(2, "no command", argv[0])


def json_response(payload, status=200):
    return Response(status, {}, json.dumps(payload).encode("utf-8"))


class BundleIsolationTests(CollectorTestCase):
    """Cursor 和 Grok Bot 一起查，其中一个出错不能拖垮另一个。"""

    def run_pair(self, cursor_effect, bot_effect):
        ctx = FakeContext({"HOME": self.home})
        session = {"marker": "synthetic"}
        with mock.patch.object(common, "provider_enabled", side_effect=lambda _c, p: p in {"cursor", "grok_bot"}), \
             mock.patch.object(cursor, "session", return_value=session), \
             mock.patch.object(cursor, "fetch_quota", **cursor_effect), \
             mock.patch.object(grok_bot, "native_quota", **bot_effect) as native:
            values, errors = quotas.run(["cursor", "grok_bot"], ctx, timeout=5)
        return values, errors, native

    def test_cursor_failure_does_not_block_native_grok_bot(self):
        values, errors, native = self.run_pair({"side_effect": OSError("mock offline")},
                                               {"return_value": {"available": True}})
        self.assertEqual(values["grok_bot"], {"available": True})
        native.assert_called_once()
        self.assertEqual(set(errors), {"cursor_quota"})

    def test_grok_bot_failure_does_not_discard_cursor_success(self):
        values, errors, _native = self.run_pair({"return_value": {"available": True}},
                                                {"side_effect": OSError("mock offline")})
        self.assertEqual(values["cursor"], {"available": True})
        self.assertEqual(set(errors), {"grok_bot_quota"})


class CodexCacheIdentityTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.user = self.path(".tokei")
        os.makedirs(self.user)
        os.makedirs(self.path(".codex"))
        self.cache = os.path.join(self.user, codex.LIVE_CACHE)
        self.auth = {"tokens": {"access_token": "synthetic-token", "account_id": "B"}}

    def write_cache(self, account_key):
        limits = {"primary": {"used_percent": 73, "window_minutes": 300, "resets_at": int(NOW) + 3600}}
        with open(self.cache, "w", encoding="utf-8") as handle:
            json.dump({"account_key": account_key, "fetched_at": NOW - 10, "limits": limits, "plan": "pro"}, handle)

    def fetch(self):
        ctx = FakeContext({"HOME": self.home})
        value = codex.fetch(ctx)
        return value, [url for url in ctx.requests if url.endswith("/wham/usage")]

    def test_codex_fresh_cache_requires_current_identity(self):
        with open(self.path(".codex", "auth.json"), "w", encoding="utf-8") as handle:
            json.dump(self.auth, handle)
        key = codex.credentials(self.auth)["account"]
        for cached_key in ("A", None, key):
            with self.subTest(cached_key=cached_key):
                self.write_cache(cached_key)
                value, usage_requests = self.fetch()
                if cached_key == key:
                    self.assertEqual(value["p5"], 73)
                    self.assertEqual(value["identity"], key)
                    self.assertEqual(usage_requests, [])
                else:
                    # 别的账号（或没记账号）的缓存不能当这个账号的读数，要重新去问
                    self.assertIsNone(value["p5"])
                    self.assertIsNone(value["identity"])
                    self.assertEqual(len(usage_requests), 1)

    def test_codex_logout_does_not_return_fresh_cache(self):
        self.write_cache(codex.credentials(self.auth)["account"])
        value, usage_requests = self.fetch()
        self.assertIsNone(value["p5"])
        self.assertIsNone(value["identity"])
        self.assertEqual(usage_requests, [])


class GrokTtlTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.user = self.path(".tokei")
        os.makedirs(self.user)
        os.makedirs(self.path(".grok", "logs"))
        self.cache = os.path.join(self.user, "grok_quota_cache.json")

    def enable_live(self, on=True):
        with open(os.path.join(self.user, "config.json"), "w", encoding="utf-8") as handle:
            json.dump({"grok_live_quota_enabled": on}, handle)

    def write_log(self, pct):
        config = {"creditUsagePercent": pct,
                  "currentPeriod": {"type": "GROK_WEEKLY", "start": WEEK_START, "end": WEEK_END}}
        line = {"ts": "2026-07-19T11:00:00+00:00", "msg": grok.LOG_MESSAGE,
                "ctx": {"config": config, "subscriptionTier": "SuperGrok"}}
        with open(self.path(".grok", "logs", "unified.jsonl"), "w", encoding="utf-8") as handle:
            handle.write(json.dumps(line) + "\n")

    def test_grok_log_does_not_destroy_live_ttl(self):
        self.enable_live()
        self.write_log(11)
        with open(self.path(".grok", "auth.json"), "w", encoding="utf-8") as handle:
            json.dump({"https://auth.x.ai::id": {"key": "synthetic-token"}}, handle)
        body = {"config": {"creditUsagePercent": 42,
                           "currentPeriod": {"start": WEEK_START, "end": WEEK_END}}}
        ctx = FakeContext({"HOME": self.home}, lambda url: json_response(body))
        first, second = grok.fetch(ctx), grok.fetch(ctx)
        self.assertEqual((first["pct"], second["pct"]), (42, 42))
        self.assertEqual((first["source"], second["source"]), ("live", "live"))
        self.assertEqual(ctx.requests, [grok.BILLING_URL], "第二次应直接用存下的实时读数，不再联网")

    def test_grok_offline_still_saves_log(self):
        self.enable_live(False)
        self.write_log(11)
        ctx = FakeContext({"HOME": self.home})
        result = grok.fetch(ctx)
        self.assertEqual((result["pct"], result["source"]), (11.0, "log"))
        self.assertEqual(ctx.requests, [])
        with open(self.cache, encoding="utf-8") as handle:
            saved = json.load(handle)
        self.assertEqual((saved["quota"]["pct"], saved["quota"]["source"]), (11.0, "log"))


class ProviderRequestSecurityTests(unittest.TestCase):
    def test_provider_http_error_does_not_repeat_secret_url_or_body(self):
        error = urllib.error.HTTPError("https://synthetic.invalid/?token=synthetic-secret", 429,
                                       "synthetic-secret", {}, None)
        opener = mock.Mock()
        opener.open.side_effect = error
        with mock.patch("urllib.request.build_opener", return_value=opener):
            with self.assertRaisesRegex(RuntimeError, "^HTTP 429$"):
                common.json_request(Context(env={}), "https://synthetic.invalid",
                                    headers={"Authorization": "synthetic-secret"})

    def test_sync_filters_credentials_but_keeps_project_metadata(self):
        payload = {"cursor": {"account": "synthetic-account"},
                   "minimax": {"quota": {"account": "synthetic-account"}, "ranges": {}},
                   "codex": {"account": {"email": "synthetic-account", "until": 1}, "ranges": {}},
                   "_ledger": {"tools": {"claude": {"days": {"2026-01-01": {
                       "projects": ["synthetic-project"], "sessions": ["synthetic-session"]}}}}}}
        snapshot = sync.safe_payload(payload)
        self.assertNotIn("synthetic-account", json.dumps(snapshot))
        self.assertIn("synthetic-project", json.dumps(snapshot))
        self.assertIn("synthetic-session", json.dumps(snapshot))
        self.assertIn("quota", payload["minimax"])
        self.assertIn("ranges", snapshot["codex"])
        self.assertIn("account", payload["codex"])


if __name__ == "__main__":
    unittest.main()
