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
