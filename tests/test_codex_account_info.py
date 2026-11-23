import atexit
import base64
import importlib.util
import json
import os
import shutil
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[1] / "usage.30s.py"

_SANDBOX_HOME = tempfile.mkdtemp(prefix="tokei-test-home-")
os.environ["HOME"] = _SANDBOX_HOME
os.environ["USERPROFILE"] = _SANDBOX_HOME
os.environ.setdefault("TOKEI_AUTO_PRICING", "0")
atexit.register(shutil.rmtree, _SANDBOX_HOME, True)

SPEC = importlib.util.spec_from_file_location("tokei_usage_codex_account", SCRIPT)
USAGE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(USAGE)


def _jwt(claims):
    def b64(data):
        return base64.urlsafe_b64encode(json.dumps(data).encode()).decode().rstrip("=")
    return f"{b64({'alg': 'none'})}.{b64(claims)}.sig"


class CodexAccountInfoTests(unittest.TestCase):
    def test_reads_email_and_subscription_end(self):
        auth = {"tokens": {"id_token": _jwt({
            "email": "me@example.com",
            "https://api.openai.com/auth": {
                "chatgpt_subscription_active_until": "2026-11-05T05:11:28+00:00"},
        })}}
        with mock.patch.object(USAGE, "_codex_is_custom_provider", return_value=False):
            info = USAGE._codex_account_info(auth)
        self.assertEqual(info["email"], "me@example.com")
        self.assertEqual(info["subscription_until"], 1793855488)

    def test_missing_or_garbled_token_gives_none(self):
        with mock.patch.object(USAGE, "_codex_is_custom_provider", return_value=False):
            self.assertIsNone(USAGE._codex_account_info({}))
            self.assertIsNone(USAGE._codex_account_info({"tokens": {"id_token": "x"}}))
            self.assertIsNone(USAGE._codex_account_info("not a dict"))

    def test_custom_provider_hides_official_account(self):
        auth = {"tokens": {"id_token": _jwt({"email": "me@example.com"})}}
        with mock.patch.object(USAGE, "_codex_is_custom_provider", return_value=True):
            self.assertIsNone(USAGE._codex_account_info(auth))

    def test_email_without_subscription_still_reported(self):
        auth = {"tokens": {"id_token": _jwt({"email": "a@b.co"})}}
        with mock.patch.object(USAGE, "_codex_is_custom_provider", return_value=False):
            info = USAGE._codex_account_info(auth)
        self.assertEqual(info, {"email": "a@b.co", "subscription_until": None})


if __name__ == "__main__":
    unittest.main()


class CodexSubscriptionLookupTests(unittest.TestCase):
    AUTH = {"tokens": {"access_token": "tok-123", "account_id": "acc-1"}}

    def setUp(self):
        self.cache = Path(_SANDBOX_HOME) / "sub_cache.json"
        if self.cache.exists():
            self.cache.unlink()
        patcher = mock.patch.object(USAGE, "_CODEX_SUBSCRIPTION_CACHE", str(self.cache))
        patcher.start()
        self.addCleanup(patcher.stop)
        self.addCleanup(os.environ.pop, "TOKEI_CODEX_SUBSCRIPTION_LOOKUP", None)

    def _response(self, payload):
        res = mock.MagicMock()
        res.__enter__.return_value = res
        res.geturl.return_value = "https://chatgpt.com/backend-api/accounts/check/v4-2023-04-27"
        res.read.return_value = json.dumps(payload).encode()
        return res

    def test_payload_picks_matching_then_default_account(self):
        payload = {"accounts": {
            "acc-1": {"entitlement": {"expires_at": "2026-12-05T11:11:28+00:00"}},
            "default": {"entitlement": {"expires_at": "2027-01-01T00:00:00+00:00"}}}}
        self.assertEqual(USAGE._codex_subscription_from_payload(payload, "acc-1"), 1796469088)
        self.assertEqual(USAGE._codex_subscription_from_payload(payload, "other"),
                         USAGE._iso_to_epoch("2027-01-01T00:00:00+00:00"))
        self.assertIsNone(USAGE._codex_subscription_from_payload({}, "x"))

    def test_lookup_caches_future_date_and_skips_network(self):
        payload = {"accounts": {"default": {"entitlement": {"expires_at": "2099-01-01T00:00:00+00:00"}}}}
        with mock.patch("urllib.request.urlopen", return_value=self._response(payload)) as op:
            first = USAGE._codex_subscription_lookup(self.AUTH)
            second = USAGE._codex_subscription_lookup(self.AUTH)
        self.assertEqual(first, USAGE._iso_to_epoch("2099-01-01T00:00:00+00:00"))
        self.assertEqual(second, first)
        self.assertEqual(op.call_count, 1)

    def test_failure_backs_off_for_thirty_minutes(self):
        with mock.patch("urllib.request.urlopen", side_effect=OSError("down")) as op:
            self.assertIsNone(USAGE._codex_subscription_lookup(self.AUTH))
            self.assertIsNone(USAGE._codex_subscription_lookup(self.AUTH))
        self.assertEqual(op.call_count, 1)

    def test_switch_off_never_touches_network(self):
        os.environ["TOKEI_CODEX_SUBSCRIPTION_LOOKUP"] = "0"
        with mock.patch("urllib.request.urlopen") as op:
            self.assertIsNone(USAGE._codex_subscription_lookup(self.AUTH))
        op.assert_not_called()

    def test_account_info_uses_lookup_only_when_token_date_is_past(self):
        past = {"tokens": {"access_token": "t", "id_token": _jwt({
            "email": "me@example.com",
            "https://api.openai.com/auth": {"chatgpt_subscription_active_until": "2020-01-01T00:00:00+00:00"}})}}
        future = {"tokens": {"access_token": "t", "id_token": _jwt({
            "email": "me@example.com",
            "https://api.openai.com/auth": {"chatgpt_subscription_active_until": "2099-01-01T00:00:00+00:00"}})}}
        with mock.patch.object(USAGE, "_codex_is_custom_provider", return_value=False), \
                mock.patch.object(USAGE, "_codex_subscription_lookup", return_value=4102444800) as lk:
            self.assertEqual(USAGE._codex_account_info(past)["subscription_until"], 4102444800)
            self.assertEqual(lk.call_count, 1)
            USAGE._codex_account_info(future)
            self.assertEqual(lk.call_count, 1)

    def test_local_only_never_touches_network(self):
        past = {"tokens": {"access_token": "t", "id_token": _jwt({
            "email": "me@example.com",
            "https://api.openai.com/auth": {"chatgpt_subscription_active_until": "2020-01-01T00:00:00+00:00"}})}}
        with mock.patch.object(USAGE, "_codex_is_custom_provider", return_value=False), \
                mock.patch("urllib.request.urlopen") as op:
            info = USAGE._codex_account_info(past, local_only=True)
        op.assert_not_called()
        self.assertEqual(info["email"], "me@example.com")
