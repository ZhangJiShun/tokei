"""Codex 账号信息：登录令牌里的邮箱和订阅到期日；到期日缺失或过时时向账户接口问一次，查不到就退避。"""
import base64
import json
import unittest
from unittest import mock

from codex_support import FakeCtx, QuotaTestCase
from collector.quotas import codex as quota

CHECK_URL = "accounts/check"


def _jwt(claims):
    def b64(data):
        return base64.urlsafe_b64encode(json.dumps(data).encode()).decode().rstrip("=")
    return f"{b64({'alg': 'none'})}.{b64(claims)}.sig"


def _token(email="me@example.com", until=None):
    claims = {"email": email}
    if until:
        claims["https://api.openai.com/auth"] = {"chatgpt_subscription_active_until": until}
    return {"tokens": {"access_token": "t", "account_id": "acc-1", "id_token": _jwt(claims)}}


class CodexAccountInfoTests(QuotaTestCase):
    def info(self, auth, third_party=False, local_only=False, ctx=None):
        if auth is not None:
            self.codex_file("auth.json", auth)
        return quota.account_info(ctx or FakeCtx(), third_party, local_only)

    def test_reads_email_and_subscription_end(self):
        info = self.info(_token(until="2026-11-05T05:11:28+00:00"))
        self.assertEqual(info["email"], "me@example.com")
        self.assertEqual(info["subscription_until"], 1793855488)

    def test_missing_or_garbled_token_gives_none(self):
        self.assertIsNone(self.info(None))   # 没有 auth.json
        self.assertIsNone(self.info({}))
        self.assertIsNone(self.info({"tokens": {"id_token": "x"}}))
        self.assertIsNone(self.info("not a dict"))

    def test_custom_provider_hides_official_account(self):
        self.assertIsNone(self.info(_token(), third_party=True))

    def test_email_without_subscription_still_reported(self):
        auth = {"tokens": {"id_token": _jwt({"email": "a@b.co"})}}
        self.assertEqual(self.info(auth), {"email": "a@b.co", "subscription_until": None})


class CodexSubscriptionLookupTests(QuotaTestCase):
    AUTH = {"tokens": {"access_token": "tok-123", "account_id": "acc-1"}}
    PAYLOAD = {"accounts": {"default": {"entitlement": {"expires_at": "2099-01-01T00:00:00+00:00"}}}}
    FUTURE = 4070908800   # 2099-01-01

    def asked(self, ctx):
        return [url for url, _headers in ctx.calls if CHECK_URL in url]

    def test_payload_picks_matching_then_default_account(self):
        payload = {"accounts": {
            "acc-1": {"entitlement": {"expires_at": "2026-12-05T11:11:28+00:00"}},
            "default": {"entitlement": {"expires_at": "2027-01-01T00:00:00+00:00"}}}}
        self.assertEqual(quota.subscription_from_payload(payload, "acc-1"), 1796469088)
        self.assertEqual(quota.subscription_from_payload(payload, "other"), 1798761600)
        self.assertIsNone(quota.subscription_from_payload({}, "x"))

    def test_lookup_caches_future_date_and_skips_network(self):
        ctx = FakeCtx()
        ctx.route(CHECK_URL, self.PAYLOAD)
        first = quota.lookup_subscription(ctx, self.AUTH, False)
        second = quota.lookup_subscription(ctx, self.AUTH, False)
        self.assertEqual(first, self.FUTURE)
        self.assertEqual(second, first)
        self.assertEqual(len(self.asked(ctx)), 1)

    def test_failure_backs_off_for_thirty_minutes(self):
        ctx = FakeCtx()     # 没有路由：联网失败
        self.assertIsNone(quota.lookup_subscription(ctx, self.AUTH, False))
        self.assertIsNone(quota.lookup_subscription(ctx, self.AUTH, False))
        self.assertEqual(len(self.asked(ctx)), 1)
        ctx.now_value += quota.SUBSCRIPTION_RETRY + 1
        quota.lookup_subscription(ctx, self.AUTH, False)
        self.assertEqual(len(self.asked(ctx)), 2)

    def test_switch_off_never_touches_network(self):
        ctx = FakeCtx(env={"TOKEI_CODEX_SUBSCRIPTION_LOOKUP": "0"})
        ctx.route(CHECK_URL, self.PAYLOAD)
        self.assertIsNone(quota.lookup_subscription(ctx, self.AUTH, False))
        self.assertEqual(ctx.calls, [])

    def test_account_info_uses_lookup_only_when_token_date_is_past(self):
        ctx = FakeCtx()
        with mock.patch.object(quota, "lookup_subscription", return_value=4102444800) as lookup:
            self.assertEqual(self.info(_token(until="2020-01-01T00:00:00+00:00"), ctx)["subscription_until"],
                             4102444800)
            self.assertEqual(lookup.call_count, 1)
            self.info(_token(until="2099-01-01T00:00:00+00:00"), ctx)
            self.assertEqual(lookup.call_count, 1)

    def test_local_only_never_touches_network(self):
        ctx = FakeCtx()
        ctx.route(CHECK_URL, self.PAYLOAD)
        info = self.info(_token(until="2020-01-01T00:00:00+00:00"), ctx, local_only=True)
        self.assertEqual(self.asked(ctx), [])
        self.assertEqual(info["email"], "me@example.com")

    def info(self, auth, ctx, local_only=False):
        self.codex_file("auth.json", auth)
        return quota.account_info(ctx, False, local_only)


if __name__ == "__main__":
    unittest.main()
