"""Codex 重置卡：只认可用且本套餐能用的卡、缓存与退避、登录令牌变化、账号切换。

照新采集器 collector/quotas/codex.py（cards_from_payload / fetch_reset_cards）；联网用 FakeCtx。
"""

import base64
import json
import os
import unittest
import urllib.error

import codex_support as cs
from codex_support import FakeCtx, TOKEN_AUTH
from collector.quotas import codex as quota
from test_codex_limits import QuotaTestCase

NOW = 1_785_000_000
URL = "rate-limit-reset-credits"


def payload():
    return {"credits": [
        {"id": "private-id", "status": "available", "is_supported_by_plan": True,
         "expires_at": "2026-08-01T00:00:00Z", "profile_user_id": "private-user"},
        {"id": "used-card", "status": "redeemed", "is_supported_by_plan": True,
         "expires_at": "2026-08-02T00:00:00Z"}],
        "available_count": 1}


class ResetCardsTests(QuotaTestCase):
    def setUp(self):
        super().setUp()
        self.codex_file("auth.json", TOKEN_AUTH)
        self.cred_ = self.cred()

    def cache_text(self):
        with open(self.state(quota.CARDS_CACHE), encoding="utf-8") as handle:
            return handle.read()

    def fetch(self, ctx, now=NOW):
        ctx.now_value = now
        return quota.fetch_reset_cards(ctx, self.cred_, now)

    def test_normalizes_only_available_expirations(self):
        cards = quota.cards_from_payload(payload(), NOW)
        self.assertEqual(cards["count"], 1)
        self.assertEqual(len(cards["expires"]), 1)
        self.assertEqual(set(cards), {"count", "expires", "updated"})

    def test_preserves_cards_with_the_same_expiration(self):
        credit = payload()["credits"][0]
        cards = quota.cards_from_payload({"credits": [credit, dict(credit)]}, NOW)
        self.assertEqual(cards["count"], 2)
        self.assertEqual(cards["expires"], [cards["expires"][0]] * 2)

    def test_restart_reads_persistent_cache_without_another_request(self):
        ctx = FakeCtx()
        ctx.route(URL, payload())
        first = self.fetch(ctx)
        second = self.fetch(FakeCtx(), NOW + 60)   # 另一个进程：没有应答，只能读缓存
        self.assertEqual(first, second)
        self.assertEqual(len(ctx.calls), 1)
        self.assertLessEqual(self.read_state(quota.CARDS_CACHE)["next_attempt_at"], NOW + quota.CARDS_INTERVAL)
        self.assertNotIn("private-id", self.cache_text())
        self.assertNotIn("private-user", self.cache_text())

    def test_empty_result_uses_success_refresh_interval(self):
        ctx = FakeCtx()
        ctx.route(URL, {"credits": [], "available_count": 0})
        first = self.fetch(ctx)
        second = self.fetch(ctx, NOW + 3600)
        self.assertEqual((first["count"], second["count"], len(ctx.calls)), (0, 0, 1))
        self.assertEqual(self.read_state(quota.CARDS_CACHE)["next_attempt_at"], NOW + quota.CARDS_INTERVAL)

    def test_legacy_daily_deadline_is_clamped_after_upgrade(self):
        cards = quota.cards_from_payload(payload(), NOW)
        self.write_state(quota.CARDS_CACHE, {"account_key": self.cred_["account"], "auth_key": self.cred_["auth"],
                                             "fetched_at": NOW, "cards": cards, "next_attempt_at": NOW + 24 * 3600})
        newer = payload()
        newer["credits"].append({"status": "available", "is_supported_by_plan": True,
                                 "expires_at": "2026-08-03T00:00:00Z"})
        ctx = FakeCtx()
        ctx.route(URL, newer)
        result = self.fetch(ctx, NOW + quota.CARDS_INTERVAL + 1)
        self.assertEqual((result["count"], len(ctx.calls)), (2, 1))

    def test_nearest_expiry_refreshes_before_the_regular_interval(self):
        soon = payload()
        soon["credits"] = [{"status": "available", "is_supported_by_plan": True,
                            "expires_at": "2026-07-25T00:10:00Z"}]
        ctx = FakeCtx()
        ctx.route(URL, soon)
        cards = self.fetch(ctx, 1_784_937_000)       # 2026-07-24T23:50:00Z，离到期 600 秒
        self.assertEqual(cards["count"], 1)
        self.assertEqual(self.read_state(quota.CARDS_CACHE)["next_attempt_at"], cards["expires"][0] + 60)

    def test_failure_uses_cache_and_backs_off(self):
        cards = quota.cards_from_payload(payload(), NOW)
        self.write_state(quota.CARDS_CACHE, {"account_key": self.cred_["account"], "auth_key": self.cred_["auth"],
                                             "cards": cards, "next_attempt_at": NOW})
        ctx = FakeCtx()
        first, second = self.fetch(ctx), self.fetch(ctx, NOW + 60)
        self.assertEqual((first, second, len(ctx.calls)), (cards, cards, 1))
        self.assertEqual(self.read_state(quota.CARDS_CACHE)["next_attempt_at"], NOW + quota.CARDS_INTERVAL)

    def test_expired_cached_card_is_hidden_during_failure(self):
        self.write_state(quota.CARDS_CACHE, {"account_key": self.cred_["account"], "auth_key": self.cred_["auth"],
                                             "cards": {"count": 1, "expires": [NOW - 1], "updated": NOW - 100},
                                             "next_attempt_at": NOW})
        self.assertEqual(self.fetch(FakeCtx()), {"count": 0, "expires": [], "updated": NOW - 100})

    def test_account_switch_does_not_show_previous_cards(self):
        self.write_state(quota.CARDS_CACHE, {"account_key": "another-account",
                                             "cards": {"count": 1, "expires": [NOW + 5000], "updated": NOW - 100},
                                             "next_attempt_at": NOW + 5000})
        ctx = FakeCtx()
        self.assertEqual(self.fetch(ctx), {})
        self.assertEqual(len(ctx.calls), 1)

    def test_missing_auth_does_not_request(self):
        ctx = FakeCtx()
        cards = quota.fetch_reset_cards(ctx, quota.credentials({"OPENAI_API_KEY": "api-key-only"}), NOW)
        self.assertEqual((cards, ctx.calls), ({}, []))

    def test_unauthorized_is_hidden_and_backed_off(self):
        ctx = FakeCtx()
        ctx.route(URL, {}, status=401)
        self.assertEqual(self.fetch(ctx), {})
        state = self.read_state(quota.CARDS_CACHE)
        self.assertEqual(state["last_error"], "auth")
        self.assertEqual(state["next_attempt_at"], NOW + quota.CARDS_INTERVAL)

    def test_changed_token_retries_immediately_after_auth_failure(self):
        self.write_state(quota.CARDS_CACHE, {"account_key": self.cred_["account"], "auth_key": self.cred_["auth"],
                                             "last_error": "auth", "next_attempt_at": NOW + quota.CARDS_INTERVAL})
        refreshed = {"tokens": {"access_token": "refreshed-token", "account_id": "test-account"}}
        self.codex_file("auth.json", refreshed)
        self.cred_ = quota.credentials(refreshed)
        ctx = FakeCtx()
        ctx.route(URL, payload())
        cards = self.fetch(ctx, NOW + 60)
        self.assertEqual((cards["count"], len(ctx.calls)), (1, 1))

    def test_account_id_falls_back_to_jwt_claim(self):
        claims = {"sub": "user-subject", "https://api.openai.com/auth": {"chatgpt_account_id": "jwt-account"}}
        encoded = base64.urlsafe_b64encode(json.dumps(claims).encode()).decode().rstrip("=")
        cred = quota.credentials({"tokens": {"access_token": f"header.{encoded}.signature"}})
        self.assertEqual(cred["account_id"], "jwt-account")
        self.assertTrue(cred["account"])

    def test_rejects_cross_origin_redirect(self):
        """跳转不会被跟随，3xx 当作失败退避。"""
        ctx = FakeCtx()
        ctx.route(URL, payload(), status=302)
        self.assertEqual(self.fetch(ctx), {})
        self.assertEqual(self.read_state(quota.CARDS_CACHE)["next_attempt_at"], NOW + quota.CARDS_INTERVAL)

    def test_retry_after_expiry_respects_6h_backoff_despite_prior_success(self):
        retry_at = NOW + quota.CARDS_INTERVAL + 1
        ctx = FakeCtx()
        ctx.script(URL, payload(), urllib.error.URLError("temporary failure"), payload())
        first = self.fetch(ctx)
        failed = self.fetch(ctx, retry_at)
        backed_off = self.fetch(ctx, retry_at + 30)
        recovered = self.fetch(ctx, retry_at + quota.CARDS_INTERVAL + 1)
        self.assertEqual([first["count"], failed["count"], backed_off["count"], recovered["count"]], [1, 1, 1, 1])
        self.assertEqual(len(ctx.calls), 3)


if __name__ == "__main__":
    unittest.main()
