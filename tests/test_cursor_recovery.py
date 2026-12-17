"""Cursor 明细失败恢复、真实空区分与严格同账号隔离测试。直接测新采集器 collector/quotas/cursor.py。

联网由假的 Context 应答；状态文件（额度缓存、逐日用量表）都放进临时 TOKEI_HOME，
不读真实 ~/.tokei、钥匙串、Cursor 的真实数据库，也不联真实网络。
"""
import json
import os
import sys
import tempfile
import time
import unittest
from datetime import datetime, timedelta
from pathlib import Path
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from collector import sync  # noqa: E402
from collector.core import output  # noqa: E402
from collector.quotas import common, cursor  # noqa: E402
from collector.quotas.context import Context, Response  # noqa: E402

BASE_URL = "https://cursor.com"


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


def _events_page(*events):
    return lambda: {"totalUsageEventsCount": len(events), "usageEventsDisplay": list(events)}


def _noon(days_back=0):
    return (datetime.now().astimezone() - timedelta(days=days_back)).replace(hour=12, minute=0, second=0, microsecond=0)


class FakeContext(Context):
    """时间可调（self.t）；请求按 respond 应答（返回 (状态码, 内容) 或要抛的异常），不碰真实网络。"""

    def __init__(self, now, respond, env=None):
        super().__init__(env=env if env is not None else {})
        self.t = now
        self.respond = respond
        self.requests = []

    def now(self):
        return self.t

    def request(self, url, *, method="GET", headers=None, body=None, timeout=5, max_bytes=1 << 20,
                insecure_loopback_tls=False):
        self.requests.append({"url": url, "method": method, "headers": dict(headers or {})})
        outcome = self.respond(url)
        if isinstance(outcome, BaseException):
            raise outcome
        status, payload = outcome
        return Response(status, {}, json.dumps(payload).encode("utf-8"))


def _api(summary, events, *, user_info=None, on_events=None):
    """Cursor 后台假接口。events 是返回事件页的函数，或要抛的异常（按 HTTP 失败应答）。"""
    def respond(url):
        if url.endswith("/api/usage-summary"):
            return 200, summary
        if url.endswith("/api/auth/me"):
            return 200, user_info or {}
        if "/api/usage?" in url:
            return 200, {}
        if url.endswith("/api/dashboard/get-sand-usage-status"):
            return 200, {"hasNonZeroIncludedLimit": False}
        if url.endswith("/api/dashboard/get-filtered-usage-events"):
            if on_events is not None:
                return on_events()
            if callable(events):
                return 200, events()
            return events, {}   # 不是函数就是 HTTP 失败码
        raise AssertionError(f"unexpected URL: {url}")

    return respond


def _failing(status=502):
    """让明细接口按这个 HTTP 失败码应答。"""
    return status


class CursorQuotaTestCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.state = self.root / ".tokei"
        patcher = mock.patch.dict(os.environ, {"HOME": str(self.root), "TOKEI_HOME": str(self.state),
                                               "TZ": "Asia/Shanghai"}, clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)
        time.tzset()
        self.addCleanup(time.tzset)
        self.clock = time.time()

    # ---- 时间：每次联网前往后走，让 5 分钟的缓存失效；不动时间就是缓存命中
    def step(self, seconds=400):
        self.clock += seconds

    def ctx(self, respond):
        return FakeContext(self.clock, respond, env={"TOKEI_CURSOR_QUOTA": "1"})

    def fetch(self, session, summary, events, *, user_info=None, advance=True, on_events=None):
        if advance:
            self.step()
        ctx = self.ctx(_api(summary, events, user_info=user_info, on_events=on_events))
        return cursor.fetch_quota(ctx, session)

    # ---- 整轮采集：和命令行正式运行一样查额度、再更新逐日用量表
    def collect(self, active, respond, *, advance=True):
        if advance:
            self.step()
        ctx = self.ctx(respond)
        with mock.patch.object(cursor, "session", side_effect=lambda c: active[0]):
            result = output.collect({}, [], quotas=["cursor"], quota_context=ctx, provider_days=True)
        return result

    def days_file(self):
        path = self.state / "provider-days.json"
        return json.loads(path.read_text(encoding="utf-8")) if path.exists() else {}

    def cursor_days(self):
        return self.days_file().get("cursor", {})

    def clear_quota_cache(self):
        (self.state / common.CACHE_FILE).unlink(missing_ok=True)


class CursorUsageRecoveryTests(CursorQuotaTestCase):
    def test_usage_events_failure_preserves_same_account_usage_and_updates_quota(self):
        session = _make_session(subject="auth0|user-a", user_id="user-a", account="a@example.com", marker="m-a")
        info = {"sub": "auth0|user-a", "email": "a@example.com"}

        first = self.fetch(session, _summary_payload(auto_pct=15.0), _events_page(_event(_noon(), inp=200, out=50)),
                           user_info=info)
        self.assertEqual(first["usage"]["ranges"]["today"]["tokens"], 250)

        second = self.fetch(session, _summary_payload(auto_pct=22.5), _failing(502), user_info=info)
        self.assertEqual(second["windows"][0]["used_pct"], 22.5)
        self.assertEqual(second["usage"]["ranges"]["today"]["tokens"], 250)
        self.assertEqual(second["usage"]["ranges"]["all"]["tokens"], 250)

        # 缓存中也不能被空用量覆盖：时间没动，直接读缓存
        cached = self.fetch(session, _summary_payload(), _failing(502), user_info=info, advance=False)
        self.assertEqual(cached["usage"]["ranges"]["today"]["tokens"], 250)

    def test_true_empty_usage_events_clears_previous_usage(self):
        session = _make_session(subject="auth0|user-a", user_id="user-a", account="a@example.com", marker="m-a")
        info = {"sub": "auth0|user-a", "email": "a@example.com"}

        first = self.fetch(session, _summary_payload(), _events_page(_event(_noon(), inp=200, out=50)),
                           user_info=info)
        self.assertEqual(first["usage"]["ranges"]["today"]["tokens"], 250)

        second = self.fetch(session, _summary_payload(), _events_page(), user_info=info)
        self.assertEqual(second["usage"]["ranges"]["today"]["tokens"], 0)
        self.assertEqual(second["usage"]["days"], {})

    def test_recovered_usage_recomputes_ranges_for_current_day(self):
        session = _make_session(subject="auth0|user-a", user_id="user-a", account="a@example.com", marker="m-a")
        yesterday = _noon(1)
        yesterday_key = yesterday.date().isoformat()
        old_usage = cursor.usage_from_events(self.ctx(lambda url: (404, {})), [_event(yesterday, inp=300, out=40)])
        # 构造缓存：当时算出来的 today 还是昨天的数据，且只存了范围没存逐日
        old_quota = {
            "available": True, "plan": "Cursor Pro", "account": "a@example.com", "windows": [], "details": [],
            "source": "cursor-api", "updated": int(yesterday.timestamp()), "stale": False,
            "usage": {"ranges": {**old_usage["ranges"], "today": dict(old_usage["ranges"]["yesterday"])},
                      "days": old_usage["days"]},
        }
        marker = common.marker("cursor-usage-v1", session["marker"])
        common.save_quota("cursor", marker, old_quota, int(yesterday.timestamp()))
        self.assertIn(yesterday_key, old_quota["usage"]["days"])

        # 明细分页不完整（报的总数比拿到的多）：沿用同一账号上次的逐日，并按今天重算范围
        def incomplete():
            return {"totalUsageEventsCount": 5, "usageEventsDisplay": [_event(yesterday)]}

        recovered = self.fetch(session, _summary_payload(), incomplete,
                               user_info={"sub": "auth0|user-a", "email": "a@example.com"})
        self.assertIn(yesterday_key, recovered["usage"]["days"])
        self.assertEqual(recovered["usage"]["ranges"]["today"]["tokens"], 0)
        self.assertEqual(recovered["usage"]["ranges"]["yesterday"]["tokens"], 340)
        self.assertEqual(recovered["usage"]["ranges"]["all"]["tokens"], 340)

    def test_strict_same_account_rejects_different_account_and_allows_token_refresh(self):
        session_a1 = _make_session(subject="auth0|user-a", user_id="user-a", account="a@example.com", marker="m-a1")
        session_a2 = _make_session(subject="auth0|user-a", user_id="user-a", account="a@example.com", marker="m-a2")
        session_b = _make_session(subject="auth0|user-b", user_id="user-b", account="b@example.com", marker="m-b")
        info_a = {"sub": "auth0|user-a", "email": "a@example.com"}
        info_b = {"sub": "auth0|user-b", "email": "b@example.com"}
        page = _events_page(_event(_noon(), inp=180, out=20))

        self.fetch(session_a1, _summary_payload(), page, user_info=info_a)

        # 切换到 B 账号且明细失败：绝不能继承 A 账号的用量
        b_res = self.fetch(session_b, _summary_payload(), _failing(500), user_info=info_b)
        self.assertEqual(b_res["usage"]["ranges"]["all"]["tokens"], 0)
        self.assertEqual(b_res["usage"]["days"], {})

        # 重新回到 A 账号，再换 token（凭据指纹变了但 sub 相同）且明细失败：应恢复 A 的用量
        self.fetch(session_a1, _summary_payload(), page, user_info=info_a)
        a_refreshed = self.fetch(session_a2, _summary_payload(), _failing(503), user_info=info_a)
        self.assertEqual(a_refreshed["usage"]["ranges"]["all"]["tokens"], 200)

    def test_opaque_sessions_without_subject_never_share_across_markers(self):
        session_a = _make_session(marker="opaque-a")
        session_b = _make_session(marker="opaque-b")

        self.fetch(session_a, _summary_payload(), _events_page(_event(_noon(), inp=90, out=10)))
        b_res = self.fetch(session_b, _summary_payload(), _failing(504))
        self.assertEqual(b_res["usage"]["ranges"]["all"]["tokens"], 0)


class CursorCollectTests(CursorQuotaTestCase):
    """整轮采集（查额度 + 更新逐日用量表）下的账号隔离。"""

    def setUp(self):
        super().setUp()
        self.session_a = _make_session(subject="auth0|user-a", user_id="user-a", account="a@example.com", marker="m-a")
        self.session_b = _make_session(subject="auth0|user-b", user_id="user-b", account="b@example.com", marker="m-b")
        self.info_a = {"sub": "auth0|user-a", "email": "a@example.com"}
        self.now = _noon()
        self.today_key = self.now.date().isoformat()

    def api_a(self, events, **kwargs):
        return _api(_summary_payload(), events, user_info=self.info_a, **kwargs)

    def test_compute_preserves_dashboard_days_only_for_same_account_and_clears_on_true_empty(self):
        active = [self.session_a]
        with_events = _events_page(_event(self.now, inp=300, out=50))

        # 1. A 账号首次成功拉到明细
        self.collect(active, self.api_a(with_events))
        self.assertIn(self.today_key, self.cursor_days())

        # 2. A 账号整次失败（且清掉额度缓存模拟兜底过期）：同账号仍保留逐日用量
        self.clear_quota_cache()
        failed = self.collect(active, lambda url: RuntimeError("offline"))
        self.assertIn("cursor_quota", failed["errors"])
        self.assertIn(self.today_key, self.cursor_days())

        # 3. 切换到 B 账号且失败：必须清掉 A 的旧逐日用量，绝不跨账号沿用
        active[0] = self.session_b
        self.collect(active, lambda url: RuntimeError("offline"))
        self.assertEqual(self.cursor_days(), {})

        # 4. 回到 A 账号拉到明细；然后真实返回空事件：必须清空逐日用量
        active[0] = self.session_a
        self.collect(active, self.api_a(with_events))
        self.assertIn(self.today_key, self.cursor_days())

        self.collect(active, self.api_a(_events_page()))
        self.assertEqual(self.cursor_days(), {})

    def test_compute_isolates_account_switch_during_paginated_requests(self):
        active = [self.session_a]
        page_calls = [0]

        def paged_events():
            page_calls[0] += 1
            if page_calls[0] == 1:
                active[0] = self.session_b   # 分页中途 Cursor 账号从 A 切到 B
                return 200, {"totalUsageEventsCount": 1, "usageEventsDisplay": [_event(self.now, inp=400, out=100)]}
            return 200, {"totalUsageEventsCount": 1, "usageEventsDisplay": []}

        respond = _api(_summary_payload(auto_pct=44.0), None, user_info=self.info_a, on_events=paged_events)
        with mock.patch.object(cursor, "PAGE_SIZE", 1):
            result = self.collect(active, respond)

        self.assertEqual(page_calls[0], 2)
        self.assertEqual(result["cursor"], {})
        self.assertEqual(self.cursor_days(), {})
        self.assertNotIn(self.today_key, self.cursor_days())
        self.assertNotIn("cursor", result["quota_identity"])
        snapshot = sync.safe_payload(result)
        self.assertNotIn("cursor", snapshot)
        self.assertNotIn("a@example.com", json.dumps(snapshot))

    def test_compute_isolates_empty_and_failure_paths_on_account_switch(self):
        # 1. 成功空路径在请求期间从 A 切到 B：不可展示 A 的配额，不可写入 B 的明细
        active = [self.session_a]

        def empty_then_switch():
            active[0] = self.session_b
            return 200, {"totalUsageEventsCount": 0, "usageEventsDisplay": []}

        empty_res = self.collect(active, _api(_summary_payload(auto_pct=33.0), None, user_info=self.info_a,
                                              on_events=empty_then_switch))
        self.assertEqual(empty_res["cursor"], {})
        self.assertEqual(self.cursor_days(), {})

        # 2. 先给 A 写入缓存和逐日，再模拟 A 请求中途切到 B 且失败（有兜底缓存 / 无兜底缓存两种）
        self.clear_quota_cache()
        active[0] = self.session_a
        self.collect(active, self.api_a(_events_page(_event(self.now, inp=300, out=50))))
        self.assertIn(self.today_key, self.cursor_days())

        def failing_switch(url):
            active[0] = self.session_b
            return RuntimeError("HTTP 502")

        # 2a. 缓存已过 5 分钟但仍在兜底期：请求切号并报错，绝不可返回/展示 A 的兜底，且必须清掉 A 的逐日
        fallback_res = self.collect(active, failing_switch)
        self.assertEqual(fallback_res["cursor"], {})
        self.assertEqual(self.cursor_days(), {})

        # 2b. 无兜底缓存时请求切号并失败：同样必须清空旧逐日
        active[0] = self.session_a
        self.collect(active, self.api_a(_events_page(_event(self.now, inp=300, out=50))))
        self.assertIn(self.today_key, self.cursor_days())
        self.clear_quota_cache()
        fail_res = self.collect(active, failing_switch)
        self.assertEqual(fail_res["cursor"], {})
        self.assertIn("cursor_quota", fail_res["errors"])
        self.assertEqual(self.cursor_days(), {})

    def test_cache_hit_binds_request_identity_without_leaking_markers(self):
        active = [self.session_a]
        first_res = self.collect(active, self.api_a(_events_page(_event(self.now, inp=150, out=50))))

        # 同账号输出与同步快照不得泄露内部身份标记
        self.assertNotIn("cursor", first_res["quota_identity"])
        for secret_key in ("_identity", "_account_key", "sub_marker", "marker"):
            self.assertNotIn(secret_key, first_res["cursor"])
        self.assertTrue(first_res["cursor"]["available"])
        snapshot = sync.safe_payload(first_res)
        self.assertNotIn("cursor", snapshot)
        self.assertNotIn("a@example.com", json.dumps(snapshot))

        # 缓存命中瞬间账号切到 B：不可展示旧号 A，也不可把 A 的逐日用量标成 B
        original = common.cached_quota

        def switch_on_cache_hit(provider, marker_value, max_age, now, **kwargs):
            value = original(provider, marker_value, max_age, now, **kwargs)
            if provider == "cursor" and value:
                active[0] = self.session_b
            return value

        def no_requests(url):
            raise AssertionError("命中缓存不应发请求")

        with mock.patch.object(common, "cached_quota", side_effect=switch_on_cache_hit):
            hit_res = self.collect(active, no_requests, advance=False)

        self.assertEqual(hit_res["cursor"], {})
        self.assertNotIn(self.today_key, self.cursor_days())


class CursorIdentityTests(CursorQuotaTestCase):
    def test_non_email_placeholder_matches_same_subject_and_rejects_real_conflicts(self):
        session_email = _make_session(subject="auth0|user-a", user_id="user-a", account="a@example.com", marker="m-a1")
        session_placeholder = _make_session(subject="auth0|user-a", user_id="user-a", account="auth0|user-a",
                                            marker="m-a2")
        session_other_email = _make_session(subject="auth0|user-a", user_id="user-a", account="other@example.com",
                                            marker="m-a3")
        session_other_sub = _make_session(subject="auth0|user-b", user_id="user-b", account="auth0|user-b",
                                          marker="m-b")
        session_unknown = _make_session(subject=None, user_id=None, account=None, marker="opaque-x")

        self.fetch(session_email, _summary_payload(), _events_page(_event(_noon(), inp=200, out=50)),
                   user_info={"sub": "auth0|user-a", "email": "a@example.com"})

        # 同稳定主体下，session.account 是非邮箱占位符（令牌里没邮箱），且 /api/auth/me 给空时，仍应命中同号恢复
        resumed = self.fetch(session_placeholder, _summary_payload(), _failing(503))
        self.assertEqual(resumed["usage"]["ranges"]["all"]["tokens"], 250)
        self.assertEqual(resumed["account"], "a@example.com")   # 邮箱也沿用上次存的

        # 真实邮箱冲突即使 sub 相同也必须拒绝
        conflict_email = self.fetch(session_other_email, _summary_payload(), _failing(503))
        self.assertEqual(conflict_email["usage"]["ranges"]["all"]["tokens"], 0)

        # 不同稳定主体或身份不明绝不跨号继承
        for other in (session_other_sub, session_unknown):
            res = self.fetch(other, _summary_payload(), _failing(503))
            self.assertEqual(res["usage"]["ranges"]["all"]["tokens"], 0)


if __name__ == "__main__":
    unittest.main()
