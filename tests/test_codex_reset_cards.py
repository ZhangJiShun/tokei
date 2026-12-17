"""Codex 重置卡：只认可用且本套餐能用的卡、缓存与退避、登录令牌变化、账号切换。

照新采集器 collector/quotas/codex.py（cards_from_payload / fetch_reset_cards）；联网用 FakeCtx。
"""

import base64
import json
import os
import unittest
import urllib.error

import codex_support as cs
from codex_support import FakeCtx, QuotaTestCase, TOKEN_AUTH
from collector.quotas import codex as quota

NOW = 1_785_000_000
URL = "rate-limit-reset-credits"


def payload():
    return {"credits": [
        {"id": "private-id", "status": "available", "is_supported_by_plan": True,
         "expires_at": "2026-08-01T00:00:00Z", "profile_user_id": "private-user"},
        {"id": "used-card", "status": "redeemed", "is_supported_by_plan": True,
         "expires_at": "2026-08-02T00:00:00Z"}],
        "available_count": 1}


class ResetCreditCardTests(QuotaTestCase):
    def setUp(self) -> None:
        QuotaTestCase.setUp(self)
        self.codex_file("auth.json", TOKEN_AUTH)
        self.cred_ = self.cred()  # 之后换令牌的用例会重新赋值

    def cache_text(self):
        with open(self.state(quota.CARDS_CACHE), encoding="utf-8") as handle:
            return handle.read()

    def fetch(self, ctx, now=NOW):
        ctx.now_value = now
        return quota.fetch_reset_cards(ctx, self.cred_, now)

    def test_only_available_cards_keep_their_expiry(self):
        cards = quota.cards_from_payload(payload(), NOW)
        self.assertEqual((cards["count"], len(cards["expires"])), (1, 1))
        self.assertEqual(sorted(cards), ["count", "expires", "updated"])

    def test_cards_sharing_an_expiry_are_all_counted(self):
        credit = payload()["credits"][0]
        cards = quota.cards_from_payload({"credits": [credit, dict(credit)]}, NOW)
        self.assertEqual(cards["count"], len(cards["expires"]))
        self.assertEqual(len(set(cards["expires"])), 1)
        self.assertEqual(len(cards["expires"]), 2)

    def test_second_process_reuses_the_disk_cache(self):
        ctx = FakeCtx()
        ctx.route(URL, payload())
        first = self.fetch(ctx)
        second = self.fetch(FakeCtx(), NOW + 60)   # 另一个进程：没有应答，只能读缓存
        self.assertEqual(second, first)
        self.assertEqual(len(ctx.calls), 1)
        self.assertLessEqual(self.read_state(quota.CARDS_CACHE)["next_attempt_at"], NOW + quota.CARDS_INTERVAL)
        self.assertNotIn("private-id", self.cache_text())
        self.assertNotIn("private-user", self.cache_text())

    def test_zero_cards_still_wait_a_full_interval(self):
        ctx = FakeCtx()
        ctx.route(URL, {"credits": [], "available_count": 0})
        first = self.fetch(ctx)
        second = self.fetch(ctx, NOW + 3600)
        self.assertEqual((first["count"], second["count"], len(ctx.calls)), (0, 0, 1))
        self.assertEqual(self.read_state(quota.CARDS_CACHE)["next_attempt_at"], NOW + quota.CARDS_INTERVAL)

    def test_old_daily_deadline_is_shortened_after_upgrade(self):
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

    def test_failed_fetch_serves_cache_then_backs_off(self):
        cards = quota.cards_from_payload(payload(), NOW)
        self.write_state(quota.CARDS_CACHE, {"account_key": self.cred_["account"], "auth_key": self.cred_["auth"],
                                             "cards": cards, "next_attempt_at": NOW})
        ctx = FakeCtx()
        results = [self.fetch(ctx), self.fetch(ctx, NOW + 60)]
        self.assertEqual((results, len(ctx.calls)), ([cards, cards], 1))
        self.assertEqual(self.read_state(quota.CARDS_CACHE)["next_attempt_at"], NOW + quota.CARDS_INTERVAL)

    def test_lapsed_cached_card_disappears_when_fetch_fails(self):
        self.write_state(quota.CARDS_CACHE, {"account_key": self.cred_["account"], "auth_key": self.cred_["auth"],
                                             "cards": {"count": 1, "expires": [NOW - 1], "updated": NOW - 100},
                                             "next_attempt_at": NOW})
        self.assertEqual(self.fetch(FakeCtx()), {"count": 0, "expires": [], "updated": NOW - 100})

    def test_other_accounts_cached_cards_are_not_shown(self):
        self.write_state(quota.CARDS_CACHE, {"account_key": "another-account",
                                             "cards": {"count": 1, "expires": [NOW + 5000], "updated": NOW - 100},
                                             "next_attempt_at": NOW + 5000})
        ctx = FakeCtx()
        self.assertEqual(self.fetch(ctx), {})
        self.assertEqual(len(ctx.calls), 1)

    def test_no_login_means_no_request(self):
        ctx = FakeCtx()
        cards = quota.fetch_reset_cards(ctx, quota.credentials({"OPENAI_API_KEY": "api-key-only"}), NOW)
        self.assertEqual((cards, ctx.calls), ({}, []))

    def test_401_hides_cards_and_backs_off(self):
        ctx = FakeCtx()
        ctx.route(URL, {}, status=401)
        self.assertEqual(self.fetch(ctx), {})
        state = self.read_state(quota.CARDS_CACHE)
        self.assertEqual((state["last_error"], state["next_attempt_at"]), ("auth", NOW + quota.CARDS_INTERVAL))

    def test_new_token_retries_right_after_an_auth_failure(self):
        self.write_state(quota.CARDS_CACHE, {"account_key": self.cred_["account"], "auth_key": self.cred_["auth"],
                                             "last_error": "auth", "next_attempt_at": NOW + quota.CARDS_INTERVAL})
        refreshed = {"tokens": {"access_token": "refreshed-token", "account_id": "test-account"}}
        self.codex_file("auth.json", refreshed)
        self.cred_ = quota.credentials(refreshed)
        ctx = FakeCtx()
        ctx.route(URL, payload())
        cards = self.fetch(ctx, NOW + 60)
        self.assertEqual((cards["count"], len(ctx.calls)), (1, 1))

    def test_account_id_comes_from_the_jwt_when_absent(self):
        claims = {"sub": "user-subject", "https://api.openai.com/auth": {"chatgpt_account_id": "jwt-account"}}
        encoded = base64.urlsafe_b64encode(json.dumps(claims).encode()).decode().rstrip("=")
        cred = quota.credentials({"tokens": {"access_token": f"header.{encoded}.signature"}})
        self.assertEqual(cred["account_id"], "jwt-account")
        self.assertTrue(cred["account"])

    def test_redirects_are_not_followed(self):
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


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
