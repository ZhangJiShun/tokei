"""Cursor 明细失败恢复、真实空区分与严格同账号隔离测试。"""
import json
import os
import tempfile
import unittest
from datetime import datetime, timedelta
from pathlib import Path
from unittest import mock

from test_codex_limits import USAGE


def _make_session(subject=None, user_id=None, account=None, marker="m-1", cookie="WorkosCursorSessionToken=u%3A%3At"):
    session = {"cookie": cookie, "marker": marker}
    if subject is not None:
        session["subject"] = subject
    if user_id is not None:
        session["user_id"] = user_id
    if account is not None:
        session["account"] = account
    return session


def _summary_payload(auto_pct=15.0, api_pct=10.0):
    return {
        "membershipType": "pro",
        "billingCycleStart": "2026-12-01T00:00:00Z",
        "billingCycleEnd": "2027-01-01T00:00:00Z",
        "individualUsage": {
            "plan": {
                "used": 300,
                "limit": 2000,
                "totalPercentUsed": 15.0,
                "autoPercentUsed": auto_pct,
                "apiPercentUsed": api_pct,
            },
        },
    }


def _event(dt, model="gpt-5.6-sol-medium", inp=120, out=30, cr=0, cw=0, cents=5.0):
    return {
        "timestamp": str(int(dt.timestamp() * 1000)),
        "model": model,
        "tokenUsage": {
            "inputTokens": inp,
            "outputTokens": out,
            "cacheReadTokens": cr,
            "cacheWriteTokens": cw,
            "totalCents": cents,
        },
    }


class CursorUsageRecoveryTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        patches = [
            mock.patch.object(USAGE, "PROVIDER_QUOTA_CACHE", str(self.root / "provider_quota_cache.json")),
            mock.patch.object(USAGE, "_SCAN_CACHE_FILE", str(self.root / "scan_cache.json")),
            mock.patch.object(USAGE, "_DEFAULT_SCAN_CACHE_FILE", str(self.root / "scan_cache.json")),
            mock.patch.object(USAGE, "_LEGACY_SCAN_CACHE_FILE", str(self.root / "absent.json")),
            mock.patch.object(USAGE, "_LEDGER_FILE", str(self.root / "ledger.json")),
        ]
        for patcher in patches:
            patcher.start()
            self.addCleanup(patcher.stop)

    def _mock_cursor_api(self, summary, events_side_effect, *, user_info=None):
        def handler(url, **kwargs):
            if url.endswith("/api/usage-summary"):
                return summary
            if url.endswith("/api/auth/me"):
                return user_info or {}
            if "/api/usage?" in url:
                return {}
            if url.endswith("/api/dashboard/get-sand-usage-status"):
                return {"hasNonZeroIncludedLimit": False}
            if url.endswith("/api/dashboard/get-filtered-usage-events"):
                if callable(events_side_effect):
                    return events_side_effect()
                raise events_side_effect
            raise AssertionError(f"unexpected URL: {url}")

        return mock.patch.object(USAGE, "_provider_json_request", side_effect=handler)

    def test_usage_events_failure_preserves_same_account_usage_and_updates_quota(self):
        session = _make_session(subject="auth0|user-a", user_id="user-a", account="a@example.com", marker="m-a")
        now = datetime.now().astimezone().replace(hour=12, minute=0, second=0, microsecond=0)

        with self._mock_cursor_api(
            _summary_payload(auto_pct=15.0),
            lambda: {"totalUsageEventsCount": 1, "usageEventsDisplay": [_event(now, inp=200, out=50)]},
            user_info={"sub": "auth0|user-a", "email": "a@example.com"},
        ):
            first = USAGE.fetch_cursor_quota(session, force=True)

        self.assertEqual(first["usage"]["ranges"]["today"]["tokens"], 250)

        with self._mock_cursor_api(
            _summary_payload(auto_pct=22.5),
            RuntimeError("HTTP 502"),
            user_info={"sub": "auth0|user-a", "email": "a@example.com"},
        ):
            second = USAGE.fetch_cursor_quota(session, force=True)

        self.assertEqual(second["windows"][0]["used_pct"], 22.5)
        self.assertEqual(second["usage"]["ranges"]["today"]["tokens"], 250)
        self.assertEqual(second["usage"]["ranges"]["all"]["tokens"], 250)

        # 缓存中也不能被空用量覆盖
        cached = USAGE.fetch_cursor_quota(session, force=False)
        self.assertEqual(cached["usage"]["ranges"]["today"]["tokens"], 250)

    def test_true_empty_usage_events_clears_previous_usage(self):
        session = _make_session(subject="auth0|user-a", user_id="user-a", account="a@example.com", marker="m-a")
        now = datetime.now().astimezone().replace(hour=12, minute=0, second=0, microsecond=0)

        with self._mock_cursor_api(
            _summary_payload(),
            lambda: {"totalUsageEventsCount": 1, "usageEventsDisplay": [_event(now, inp=200, out=50)]},
            user_info={"sub": "auth0|user-a", "email": "a@example.com"},
        ):
            first = USAGE.fetch_cursor_quota(session, force=True)
        self.assertEqual(first["usage"]["ranges"]["today"]["tokens"], 250)

        with self._mock_cursor_api(
            _summary_payload(),
            lambda: {"totalUsageEventsCount": 0, "usageEventsDisplay": []},
            user_info={"sub": "auth0|user-a", "email": "a@example.com"},
        ):
            second = USAGE.fetch_cursor_quota(session, force=True)
        self.assertEqual(second["usage"]["ranges"]["today"]["tokens"], 0)
        self.assertEqual(second["usage"]["days"], {})

    def test_recovered_usage_recomputes_ranges_for_current_day(self):
        session = _make_session(subject="auth0|user-a", user_id="user-a", account="a@example.com", marker="m-a")
        yesterday = (datetime.now().astimezone() - timedelta(days=1)).replace(
            hour=12, minute=0, second=0, microsecond=0
        )
        yesterday_key = yesterday.date().isoformat()
        old_usage = USAGE._normalize_cursor_usage_events([_event(yesterday, inp=300, out=40)])
        # 构造缓存：当时算出来的 today 还是昨天的数据
        old_quota = {
            "available": True,
            "plan": "Cursor Pro",
            "account": "a@example.com",
            "windows": [],
            "details": [],
            "source": "cursor-api",
            "updated": int(yesterday.timestamp()),
            "stale": False,
            "usage": dict(old_usage, ranges={**old_usage["ranges"], "today": dict(old_usage["ranges"]["yesterday"])}),
        }
        marker = USAGE._provider_credential_marker("cursor-usage-v1", session["marker"])
        USAGE._save_provider_quota_cache("cursor", marker, old_quota, fetched_at=int(yesterday.timestamp()))

        with self._mock_cursor_api(
            _summary_payload(),
            ValueError("cursor usage pagination was incomplete"),
            user_info={"sub": "auth0|user-a", "email": "a@example.com"},
        ):
            recovered = USAGE.fetch_cursor_quota(session, force=True)

        self.assertIn(yesterday_key, recovered["usage"]["days"])
        self.assertEqual(recovered["usage"]["ranges"]["today"]["tokens"], 0)
        self.assertEqual(recovered["usage"]["ranges"]["yesterday"]["tokens"], 340)
        self.assertEqual(recovered["usage"]["ranges"]["all"]["tokens"], 340)

    def test_strict_same_account_rejects_different_account_and_allows_token_refresh(self):
        session_a1 = _make_session(subject="auth0|user-a", user_id="user-a", account="a@example.com", marker="m-a1")
        session_a2 = _make_session(subject="auth0|user-a", user_id="user-a", account="a@example.com", marker="m-a2")
        session_b = _make_session(subject="auth0|user-b", user_id="user-b", account="b@example.com", marker="m-b")
        now = datetime.now().astimezone().replace(hour=12, minute=0, second=0, microsecond=0)

        with self._mock_cursor_api(
            _summary_payload(),
            lambda: {"totalUsageEventsCount": 1, "usageEventsDisplay": [_event(now, inp=180, out=20)]},
            user_info={"sub": "auth0|user-a", "email": "a@example.com"},
        ):
            USAGE.fetch_cursor_quota(session_a1, force=True)

        # 切换到 B 账号且明细失败：绝不能继承 A 账号的用量
        with self._mock_cursor_api(
            _summary_payload(),
            RuntimeError("HTTP 500"),
            user_info={"sub": "auth0|user-b", "email": "b@example.com"},
        ):
            b_res = USAGE.fetch_cursor_quota(session_b, force=True)
        self.assertEqual(b_res["usage"]["ranges"]["all"]["tokens"], 0)
        self.assertEqual(b_res["usage"]["days"], {})

        # 重新回到 A 账号且 token 刷新（marker 变但同 sub）：应恢复 A 的用量
        with self._mock_cursor_api(
            _summary_payload(),
            lambda: {"totalUsageEventsCount": 1, "usageEventsDisplay": [_event(now, inp=180, out=20)]},
            user_info={"sub": "auth0|user-a", "email": "a@example.com"},
        ):
            USAGE.fetch_cursor_quota(session_a1, force=True)

        with self._mock_cursor_api(
            _summary_payload(),
            RuntimeError("HTTP 503"),
            user_info={"sub": "auth0|user-a", "email": "a@example.com"},
        ):
            a_refreshed = USAGE.fetch_cursor_quota(session_a2, force=True)
        self.assertEqual(a_refreshed["usage"]["ranges"]["all"]["tokens"], 200)

    def test_opaque_sessions_without_subject_never_share_across_markers(self):
        session_a = _make_session(marker="opaque-a")
        session_b = _make_session(marker="opaque-b")
        now = datetime.now().astimezone().replace(hour=12, minute=0, second=0, microsecond=0)

        with self._mock_cursor_api(
            _summary_payload(),
            lambda: {"totalUsageEventsCount": 1, "usageEventsDisplay": [_event(now, inp=90, out=10)]},
        ):
            USAGE.fetch_cursor_quota(session_a, force=True)

        with self._mock_cursor_api(_summary_payload(), RuntimeError("timeout")):
            b_res = USAGE.fetch_cursor_quota(session_b, force=True)
        self.assertEqual(b_res["usage"]["ranges"]["all"]["tokens"], 0)

    def test_compute_preserves_dashboard_days_only_for_same_account_and_clears_on_true_empty(self):
        session_a = _make_session(subject="auth0|user-a", user_id="user-a", account="a@example.com", marker="m-a")
        session_b = _make_session(subject="auth0|user-b", user_id="user-b", account="b@example.com", marker="m-b")
        now = datetime.now().astimezone().replace(hour=12, minute=0, second=0, microsecond=0)
        today_key = now.date().isoformat()
        active_session = [session_a]

        def empty_scan(name, fn, empty, errors):
            return empty()

        with mock.patch.object(USAGE, "_safe_scan", side_effect=empty_scan), \
             mock.patch.object(USAGE, "_provider_quota_enabled", side_effect=lambda name: name == "cursor"), \
             mock.patch.object(USAGE, "_cursor_session", side_effect=lambda: active_session[0]), \
             mock.patch.object(USAGE, "scan_claude_plan", return_value={}), \
             mock.patch.object(USAGE, "scan_qwenwork_quota", return_value={}), \
             mock.patch.object(USAGE, "fetch_kimi_live_limits", return_value=None), \
             mock.patch.object(USAGE, "fetch_codex_reset_cards", return_value={}), \
             mock.patch.dict(USAGE._LEDGER_CACHE, data={"v": 1, "tools": {}}, dirty=False, urgent=False, readonly=False):

            # 1. A 账号首次成功拉到明细
            with self._mock_cursor_api(
                _summary_payload(),
                lambda: {"totalUsageEventsCount": 1, "usageEventsDisplay": [_event(now, inp=300, out=50)]},
                user_info={"sub": "auth0|user-a", "email": "a@example.com"},
            ):
                USAGE.compute(local_only=False)
            cache = USAGE._load_scan_cache()
            self.assertIn(today_key, cache[USAGE._CURSOR_PROVIDER_DAYS_CACHE_KEY])

            # 2. A 账号彻底超时/整次失败（且清掉 PROVIDER_QUOTA_CACHE 模拟兜底过期）：同账号仍保留 scan_cache 天级用量
            Path(USAGE.PROVIDER_QUOTA_CACHE).unlink(missing_ok=True)
            with mock.patch.object(USAGE, "fetch_cursor_quota", side_effect=RuntimeError("offline")):
                USAGE.compute(local_only=False)
            cache = USAGE._load_scan_cache()
            self.assertIn(today_key, cache[USAGE._CURSOR_PROVIDER_DAYS_CACHE_KEY])

            # 3. 切换到 B 账号且失败：必须清掉 A 的旧天级用量，绝不跨账号沿用
            active_session[0] = session_b
            with mock.patch.object(USAGE, "fetch_cursor_quota", side_effect=RuntimeError("offline")):
                USAGE.compute(local_only=False)
            cache = USAGE._load_scan_cache()
            self.assertEqual(cache[USAGE._CURSOR_PROVIDER_DAYS_CACHE_KEY], {})

            # 4. 回到 A 账号，真实返回空事件：必须清空天级用量
            active_session[0] = session_a
            with self._mock_cursor_api(
                _summary_payload(),
                lambda: {"totalUsageEventsCount": 1, "usageEventsDisplay": [_event(now, inp=300, out=50)]},
                user_info={"sub": "auth0|user-a", "email": "a@example.com"},
            ):
                USAGE.compute(local_only=False)
            self.assertIn(today_key, USAGE._load_scan_cache()[USAGE._CURSOR_PROVIDER_DAYS_CACHE_KEY])

            with mock.patch.object(USAGE, "_PROVIDER_QUOTA_TTL", -1), \
                 self._mock_cursor_api(
                     _summary_payload(),
                     lambda: {"totalUsageEventsCount": 0, "usageEventsDisplay": []},
                     user_info={"sub": "auth0|user-a", "email": "a@example.com"},
                 ):
                USAGE.compute(local_only=False)
            self.assertEqual(USAGE._load_scan_cache()[USAGE._CURSOR_PROVIDER_DAYS_CACHE_KEY], {})

    def _compute_env(self, active_session):
        def empty_scan(name, fn, empty, errors):
            return empty()

        return (
            mock.patch.object(USAGE, "_safe_scan", side_effect=empty_scan),
            mock.patch.object(USAGE, "_provider_quota_enabled", side_effect=lambda name: name == "cursor"),
            mock.patch.object(USAGE, "_cursor_session", side_effect=lambda: active_session[0]),
            mock.patch.object(USAGE, "scan_claude_plan", return_value={}),
            mock.patch.object(USAGE, "scan_qwenwork_quota", return_value={}),
            mock.patch.object(USAGE, "fetch_kimi_live_limits", return_value=None),
            mock.patch.object(USAGE, "fetch_codex_reset_cards", return_value={}),
            mock.patch.dict(USAGE._LEDGER_CACHE, data={"v": 1, "tools": {}}, dirty=False, urgent=False, readonly=False),
        )

    def test_compute_isolates_account_switch_during_paginated_requests(self):
        session_a = _make_session(subject="auth0|user-a", user_id="user-a", account="a@example.com", marker="m-a")
        session_b = _make_session(subject="auth0|user-b", user_id="user-b", account="b@example.com", marker="m-b")
        now = datetime.now().astimezone().replace(hour=12, minute=0, second=0, microsecond=0)
        today_key = now.date().isoformat()
        active_session = [session_a]
        page_calls = [0]

        def paginated_handler(url, **kwargs):
            if url.endswith("/api/usage-summary"):
                return _summary_payload(auto_pct=44.0)
            if url.endswith("/api/auth/me"):
                return {"sub": "auth0|user-a", "email": "a@example.com"}
            if "/api/usage?" in url:
                return {}
            if url.endswith("/api/dashboard/get-sand-usage-status"):
                return {"hasNonZeroIncludedLimit": False}
            if url.endswith("/api/dashboard/get-filtered-usage-events"):
                page_calls[0] += 1
                if page_calls[0] == 1:
                    # 分页中途 Cursor 账号从 A 切到 B
                    active_session[0] = session_b
                    return {"totalUsageEventsCount": 1, "usageEventsDisplay": [_event(now, inp=400, out=100)]}
                return {"totalUsageEventsCount": 1, "usageEventsDisplay": []}
            raise AssertionError(f"unexpected URL: {url}")

        with mock.patch.object(USAGE, "_CURSOR_USAGE_PAGE_SIZE", 1), \
             mock.patch.object(USAGE, "_provider_json_request", side_effect=paginated_handler):
            import contextlib
            with contextlib.ExitStack() as stack:
                for p in self._compute_env(active_session):
                    stack.enter_context(p)
                result = USAGE.compute(local_only=False)

        self.assertEqual(page_calls[0], 2)
        self.assertEqual(result["cursor"], {})
        cache = USAGE._load_scan_cache()
        self.assertEqual(cache.get(USAGE._CURSOR_PROVIDER_DAYS_CACHE_KEY, {}), {})
        self.assertNotIn(today_key, cache.get(USAGE._CURSOR_PROVIDER_DAYS_CACHE_KEY, {}))
        self.assertNotIn("cursor", result.get("quota_identity", {}))
        snapshot = USAGE._sync_safe_usage_payload(result)
        self.assertNotIn("cursor", snapshot)
        self.assertNotIn("a@example.com", json.dumps(snapshot))

    def test_compute_isolates_empty_and_failure_paths_on_account_switch(self):
        session_a = _make_session(subject="auth0|user-a", user_id="user-a", account="a@example.com", marker="m-a")
        session_b = _make_session(subject="auth0|user-b", user_id="user-b", account="b@example.com", marker="m-b")
        now = datetime.now().astimezone().replace(hour=12, minute=0, second=0, microsecond=0)
        today_key = now.date().isoformat()

        import contextlib

        # 1. 成功空路径在分页/请求期间从 A 切到 B：不可展示 A 的配额，不可写入 B 的明细
        active_session = [session_a]

        def empty_switch_handler(url, **kwargs):
            if url.endswith("/api/usage-summary"):
                return _summary_payload(auto_pct=33.0)
            if url.endswith("/api/auth/me"):
                return {"sub": "auth0|user-a", "email": "a@example.com"}
            if "/api/usage?" in url:
                return {}
            if url.endswith("/api/dashboard/get-sand-usage-status"):
                return {"hasNonZeroIncludedLimit": False}
            if url.endswith("/api/dashboard/get-filtered-usage-events"):
                active_session[0] = session_b
                return {"totalUsageEventsCount": 0, "usageEventsDisplay": []}
            raise AssertionError(f"unexpected URL: {url}")

        with mock.patch.object(USAGE, "_provider_json_request", side_effect=empty_switch_handler):
            with contextlib.ExitStack() as stack:
                for p in self._compute_env(active_session):
                    stack.enter_context(p)
                empty_res = USAGE.compute(local_only=False)

        self.assertEqual(empty_res["cursor"], {})
        self.assertEqual(USAGE._load_scan_cache().get(USAGE._CURSOR_PROVIDER_DAYS_CACHE_KEY, {}), {})

        # 2. 先给 A 写入缓存，再模拟 A 请求中途切到 B 且失败（含 fallback 存在与过期两种情况）
        Path(USAGE.PROVIDER_QUOTA_CACHE).unlink(missing_ok=True)
        active_session = [session_a]
        with self._mock_cursor_api(
            _summary_payload(),
            lambda: {"totalUsageEventsCount": 1, "usageEventsDisplay": [_event(now, inp=300, out=50)]},
            user_info={"sub": "auth0|user-a", "email": "a@example.com"},
        ):
            with contextlib.ExitStack() as stack:
                for p in self._compute_env(active_session):
                    stack.enter_context(p)
                USAGE.compute(local_only=False)
        self.assertIn(today_key, USAGE._load_scan_cache()[USAGE._CURSOR_PROVIDER_DAYS_CACHE_KEY])

        # 2a. 有 stale fallback 时请求切号并报错：绝不可返回/展示 A 的 fallback，且必须清掉 A 的天级缓存
        def failing_switch_handler(url, **kwargs):
            active_session[0] = session_b
            raise RuntimeError("HTTP 502")

        with mock.patch.object(USAGE, "_PROVIDER_QUOTA_TTL", -1), \
             mock.patch.object(USAGE, "_provider_json_request", side_effect=failing_switch_handler):
            with contextlib.ExitStack() as stack:
                for p in self._compute_env(active_session):
                    stack.enter_context(p)
                fallback_res = USAGE.compute(local_only=False)

        self.assertEqual(fallback_res["cursor"], {})
        self.assertEqual(USAGE._load_scan_cache().get(USAGE._CURSOR_PROVIDER_DAYS_CACHE_KEY, {}), {})

        # 2b. 无 fallback 时请求切号并失败：同样必须清空旧天级缓存
        active_session = [session_a]
        with mock.patch.object(USAGE, "_PROVIDER_QUOTA_TTL", -1), \
             self._mock_cursor_api(
                 _summary_payload(),
                 lambda: {"totalUsageEventsCount": 1, "usageEventsDisplay": [_event(now, inp=300, out=50)]},
                 user_info={"sub": "auth0|user-a", "email": "a@example.com"},
             ):
            with contextlib.ExitStack() as stack:
                for p in self._compute_env(active_session):
                    stack.enter_context(p)
                USAGE.compute(local_only=False)
        Path(USAGE.PROVIDER_QUOTA_CACHE).unlink(missing_ok=True)
        with mock.patch.object(USAGE, "_provider_json_request", side_effect=failing_switch_handler):
            with contextlib.ExitStack() as stack:
                for p in self._compute_env(active_session):
                    stack.enter_context(p)
                fail_res = USAGE.compute(local_only=False)

        self.assertEqual(fail_res["cursor"], {})
        self.assertEqual(USAGE._load_scan_cache().get(USAGE._CURSOR_PROVIDER_DAYS_CACHE_KEY, {}), {})

    def test_cache_hit_binds_request_identity_without_leaking_markers(self):
        session_a = _make_session(subject="auth0|user-a", user_id="user-a", account="a@example.com", marker="m-a")
        session_b = _make_session(subject="auth0|user-b", user_id="user-b", account="b@example.com", marker="m-b")
        now = datetime.now().astimezone().replace(hour=12, minute=0, second=0, microsecond=0)
        today_key = now.date().isoformat()
        active_session = [session_a]

        import contextlib
        with self._mock_cursor_api(
            _summary_payload(),
            lambda: {"totalUsageEventsCount": 1, "usageEventsDisplay": [_event(now, inp=150, out=50)]},
            user_info={"sub": "auth0|user-a", "email": "a@example.com"},
        ):
            with contextlib.ExitStack() as stack:
                for p in self._compute_env(active_session):
                    stack.enter_context(p)
                first_res = USAGE.compute(local_only=False)

        # 同账号命中缓存时，输出与同步快照不得泄露内部身份标记
        self.assertNotIn("cursor", first_res.get("quota_identity", {}))
        for secret_key in ("_identity", "_account_key", "sub_marker", "marker"):
            self.assertNotIn(secret_key, first_res["cursor"])
        snapshot = USAGE._sync_safe_usage_payload(first_res)
        self.assertNotIn("cursor", snapshot)
        self.assertNotIn("a@example.com", json.dumps(snapshot))

        # 缓存命中瞬间账号切到 B：不可展示旧号 A，也不可把 A 的天级用量标成 B
        orig_cached = USAGE._cached_provider_quota

        def switch_on_cache_hit(provider, marker, max_age, **kwargs):
            val = orig_cached(provider, marker, max_age, **kwargs)
            if provider == "cursor" and val:
                active_session[0] = session_b
            return val

        with mock.patch.object(USAGE, "_cached_provider_quota", side_effect=switch_on_cache_hit), \
             mock.patch.object(USAGE, "_provider_json_request", side_effect=AssertionError("命中缓存不应发请求")):
            with contextlib.ExitStack() as stack:
                for p in self._compute_env(active_session):
                    stack.enter_context(p)
                hit_res = USAGE.compute(local_only=False)

        self.assertEqual(hit_res["cursor"], {})
        cache = USAGE._load_scan_cache()
        self.assertNotIn(today_key, cache.get(USAGE._CURSOR_PROVIDER_DAYS_CACHE_KEY, {}))

    def test_non_email_placeholder_matches_same_subject_and_rejects_real_conflicts(self):
        session_email = _make_session(subject="auth0|user-a", user_id="user-a", account="a@example.com", marker="m-a1")
        session_placeholder = _make_session(subject="auth0|user-a", user_id="user-a", account="auth0|user-a", marker="m-a2")
        session_other_email = _make_session(subject="auth0|user-a", user_id="user-a", account="other@example.com", marker="m-a3")
        session_other_sub = _make_session(subject="auth0|user-b", user_id="user-b", account="auth0|user-b", marker="m-b")
        session_unknown = _make_session(subject=None, user_id=None, account=None, marker="opaque-x")
        now = datetime.now().astimezone().replace(hour=12, minute=0, second=0, microsecond=0)

        with self._mock_cursor_api(
            _summary_payload(),
            lambda: {"totalUsageEventsCount": 1, "usageEventsDisplay": [_event(now, inp=200, out=50)]},
            user_info={"sub": "auth0|user-a", "email": "a@example.com"},
        ):
            USAGE.fetch_cursor_quota(session_email, force=True)

        # 同稳定主体下，session.account 是非邮箱占位符（JWT 未含 email），且 /api/auth/me 不可用时，仍应命中同号恢复
        with self._mock_cursor_api(
            _summary_payload(),
            RuntimeError("HTTP 503"),
            user_info=None,
        ):
            resumed = USAGE.fetch_cursor_quota(session_placeholder, force=True)
        self.assertEqual(resumed["usage"]["ranges"]["all"]["tokens"], 250)

        # 真实邮箱冲突即使 sub 相同也必须拒绝
        with self._mock_cursor_api(
            _summary_payload(),
            RuntimeError("HTTP 503"),
            user_info=None,
        ):
            conflict_email = USAGE.fetch_cursor_quota(session_other_email, force=True)
        self.assertEqual(conflict_email["usage"]["ranges"]["all"]["tokens"], 0)

        # 不同稳定主体或身份不明绝不跨号继承
        for other in (session_other_sub, session_unknown):
            with self._mock_cursor_api(_summary_payload(), RuntimeError("HTTP 503"), user_info=None):
                res = USAGE.fetch_cursor_quota(other, force=True)
            self.assertEqual(res["usage"]["ranges"]["all"]["tokens"], 0)


if __name__ == "__main__":
    unittest.main()
