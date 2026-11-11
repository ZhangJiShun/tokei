"""Synthetic quota identities only; no native credential loader or real requests."""
import json
import tempfile
import unittest
import urllib.error
from pathlib import Path
from unittest import mock

from test_codex_limits import USAGE as U, _Response


class ReviewProviderSecurityTests(unittest.TestCase):
    def test_cursor_failure_does_not_block_native_grok_bot(self):
        errors = {}
        with mock.patch.object(U, "_provider_quota_enabled", side_effect=lambda p: p in {"cursor", "grok_bot"}), \
             mock.patch.object(U, "_cursor_session", return_value={"marker": "synthetic"}), \
             mock.patch.object(U, "fetch_cursor_quota", side_effect=OSError("mock offline")), \
             mock.patch.object(U, "fetch_grok_bot_quota", return_value={"available": True}) as grok:
            result = U.scan_provider_quotas(errors)
        self.assertEqual(result["grok_bot"], {"available": True})
        grok.assert_called_once_with()
        self.assertEqual(set(errors), {"cursor_quota"})

    def test_grok_bot_failure_does_not_discard_cursor_success(self):
        errors = {}
        with mock.patch.object(U, "_provider_quota_enabled", side_effect=lambda p: p in {"cursor", "grok_bot"}), \
             mock.patch.object(U, "_cursor_session", return_value={"marker": "synthetic"}), \
             mock.patch.object(U, "fetch_cursor_quota", return_value={"available": True}), \
             mock.patch.object(U, "fetch_grok_bot_quota", side_effect=OSError("mock offline")):
            result = U.scan_provider_quotas(errors)
        self.assertEqual(result["cursor"], {"available": True})
        self.assertEqual(set(errors), {"grok_bot_quota"})

    def test_codex_fresh_cache_requires_current_identity(self):
        now = U.datetime.now().timestamp()
        auth = {"tokens": {"access_token": "synthetic-token", "account_id": "B"}}
        key = U._codex_auth_context(auth)["account_key"]
        for cached_key in ("A", None, key):
            with self.subTest(cached_key=cached_key), tempfile.TemporaryDirectory() as tmp:
                cache = Path(tmp, "quota.json")
                cache.write_text(json.dumps({"account_key": cached_key, "fetched_at": now,
                                             "limits": {"primary": {"used_percent": 73}},
                                             "plan": "pro"}))
                with mock.patch.dict(U.os.environ, {"TOKEI_CODEX_LIVE_QUOTA": "1"}), \
                     mock.patch.object(U, "_codex_is_custom_provider", return_value=False), \
                     mock.patch.object(U, "CODEX_QUOTA_CACHE", str(cache)), \
                     mock.patch.object(U, "CODEX_AUTH", str(Path(tmp, "auth.json"))), \
                     mock.patch.object(U, "_load_json", wraps=U._load_json) as load, \
                     mock.patch("urllib.request.urlopen", side_effect=OSError("mock offline")) as request:
                    Path(U.CODEX_AUTH).write_text(json.dumps(auth))
                    result = U.fetch_codex_live_limits()
                    self.assertTrue(any(call.args[0] == U.CODEX_AUTH for call in load.call_args_list))
                    if cached_key == key:
                        self.assertEqual(result[0]["primary"]["used_percent"], 73)
                        request.assert_not_called()
                    else:
                        self.assertIsNone(result)
                        request.assert_called_once()

    def test_codex_logout_does_not_return_fresh_cache(self):
        with mock.patch.dict(U.os.environ, {"TOKEI_CODEX_LIVE_QUOTA": "1"}), \
             mock.patch.object(U, "_codex_is_custom_provider", return_value=False), \
             mock.patch.object(U, "_load_json", return_value={}), \
             mock.patch.object(U, "_cached_codex_live_limits", return_value=({"primary": {}}, "pro", 1)) as cache, \
             mock.patch("urllib.request.urlopen") as request:
            self.assertIsNone(U.fetch_codex_live_limits())
            cache.assert_not_called()
            request.assert_not_called()

    def test_grok_log_does_not_destroy_live_ttl(self):
        now = U.datetime.now().timestamp()
        log = {"pct": 11, "source": "log", "reset": int(now + 3600), "stale": False}
        payload = {"config": {"creditUsagePercent": 42,
                              "currentPeriod": {"end": U.datetime.fromtimestamp(now + 3600).astimezone().isoformat()}}}
        with tempfile.TemporaryDirectory() as tmp, \
             mock.patch.object(U, "GROK_QUOTA_CACHE", str(Path(tmp, "quota.json"))), \
             mock.patch.object(U, "_scan_grok_billing_from_log", return_value=log), \
             mock.patch.object(U, "_grok_live_quota_enabled", return_value=True), \
             mock.patch.object(U, "_grok_auth_state", return_value=("synthetic-token", False)), \
             mock.patch("urllib.request.urlopen", return_value=_Response(payload, U._GROK_LIVE_BILLING_URL)) as request:
            first = U.scan_grok_quota()
            second = U.scan_grok_quota()
            self.assertEqual((first["pct"], second["pct"]), (42, 42))
            self.assertEqual((first["source"], second["source"]), ("live", "live"))
            request.assert_called_once()

    def test_grok_offline_still_saves_log(self):
        log = {"pct": 11, "source": "log", "stale": False}
        with mock.patch.object(U, "_scan_grok_billing_from_log", return_value=log), \
             mock.patch.object(U, "_grok_live_quota_enabled", return_value=False), \
             mock.patch.object(U, "_save_grok_quota_cache") as save:
            self.assertEqual(U.scan_grok_quota(), log)
            save.assert_called_once_with(log)

    def test_provider_http_error_does_not_repeat_secret_url_or_body(self):
        error = urllib.error.HTTPError("https://synthetic.invalid/?token=synthetic-secret", 429,
                                       "synthetic-secret", {}, None)
        opener = mock.Mock()
        opener.open.side_effect = error
        with mock.patch("urllib.request.build_opener", return_value=opener):
            with self.assertRaisesRegex(RuntimeError, "^HTTP 429$"):
                U._provider_json_request("https://synthetic.invalid", headers={"Authorization": "synthetic-secret"})

    def test_sync_filters_credentials_but_keeps_project_metadata(self):
        payload = {"cursor": {"account": "synthetic-account"},
                   "minimax": {"quota": {"account": "synthetic-account"}, "ranges": {}},
                   "codex": {"account": {"email": "synthetic-account", "until": 1}, "ranges": {}},
                   "_ledger": {"tools": {"claude": {"days": {"2026-01-01": {
                       "projects": ["synthetic-project"], "sessions": ["synthetic-session"]}}}}}}
        snapshot = U._sync_safe_usage_payload(payload)
        self.assertNotIn("synthetic-account", json.dumps(snapshot))
        self.assertIn("synthetic-project", json.dumps(snapshot))
        self.assertIn("synthetic-session", json.dumps(snapshot))
        self.assertIn("quota", payload["minimax"])
        self.assertIn("ranges", snapshot["codex"])
        self.assertIn("account", payload["codex"])
