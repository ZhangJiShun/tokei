"""额度读数和账号绑定：直接测新采集器 collector/quotas/grok.py 与 collector/sync.py。

联网换成假的 Context（只记下请求、不真联网），时间固定；状态文件都放进临时 HOME，不读真实 ~/.grok、~/.tokei。
"""
import hashlib
import json
import os
import sys
import unittest
from datetime import datetime, timezone

_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(_HERE))
sys.path.insert(0, os.path.join(_HERE, "collector"))

from collector import sync  # noqa: E402
from collector.quotas import grok  # noqa: E402
from collector.quotas.context import Context  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402

NOW = datetime(2026, 7, 19, 12, 0, tzinfo=timezone.utc).timestamp()
RESET = int(NOW + 3 * 86400)


class OfflineContext(Context):
    """固定时钟；任何联网都记下并按“断网”失败，也不会跑命令。"""

    def __init__(self, env):
        super().__init__(env=env)
        self.requests = []

    def now(self):
        return NOW

    def request(self, url, **kwargs):
        self.requests.append(url)
        raise OSError("synthetic offline")

    def run(self, argv, **kwargs):
        raise FileNotFoundError(2, "no command", argv[0])


def fingerprint(token):
    return hashlib.sha256(token.encode("utf-8")).hexdigest()


class GrokIdentityTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.user = self.path(".tokei")
        os.makedirs(self.user)
        with open(os.path.join(self.user, "config.json"), "w", encoding="utf-8") as handle:
            json.dump({"grok_live_quota_enabled": True}, handle)
        self.cache = os.path.join(self.user, "grok_quota_cache.json")

    def login(self, token):
        if token is None:
            return
        os.makedirs(self.path(".grok"), exist_ok=True)
        with open(self.path(".grok", "auth.json"), "w", encoding="utf-8") as handle:
            json.dump({"https://auth.x.ai::id": {"key": token, "auth_mode": "oidc"}}, handle)

    def save_reading(self, **extra):
        quota = {"pct": 42.0, "reset": RESET, "window": "week", "plan": "SuperGrok", "products": [],
                 "source": "live", "updated": int(NOW) - 30, "stale": False, **extra}
        with open(self.cache, "w", encoding="utf-8") as handle:
            json.dump({"fetched_at": NOW - 30, "source": "live", "quota": quota}, handle)

    def fetch(self):
        ctx = OfflineContext({"HOME": self.home})
        return grok.fetch(ctx), ctx

    def test_grok_cache_checks_identity_before_ttl(self):
        self.save_reading(_identity=fingerprint("synthetic-A"))
        for token, same_account in [("synthetic-A", True), ("synthetic-B", False), (None, False)]:
            with self.subTest(token=token):
                self.login(token)
                if token is None and os.path.exists(self.path(".grok", "auth.json")):
                    os.remove(self.path(".grok", "auth.json"))
                result, ctx = self.fetch()
                if same_account:
                    # 同一个账号：5 分钟内的实时读数直接用，不联网
                    self.assertEqual((result["pct"], result["source"], result["stale"]), (42.0, "live", False))
                    self.assertEqual(result["_identity"], fingerprint("synthetic-A"))
                    self.assertEqual(ctx.requests, [])
                else:
                    # 换了账号或没登录：不能把别人的实时读数当新的，也不带账号指纹
                    self.assertNotIn("_identity", result)
                    self.assertTrue(result.get("stale"))
                    self.assertNotEqual(result.get("source"), "live")
                    self.assertEqual(len(ctx.requests), 0 if token is None else 1)

    def test_unidentified_legacy_cache_is_rejected(self):
        self.save_reading()   # 老版本写的读数没有账号指纹
        self.login("synthetic-B")
        result, ctx = self.fetch()
        self.assertEqual(len(ctx.requests), 1, "没有指纹的旧读数不算这个账号的，要重新去问")
        self.assertTrue(result["stale"])
        self.assertEqual(result["source"], "cache")
        self.assertNotIn("_identity", result)

    def test_unbound_fallback_never_carries_an_alert_identity(self):
        self.save_reading(_identity=fingerprint("synthetic-A"))
        self.login("synthetic-B")
        result, _ctx = self.fetch()
        self.assertNotIn("_identity", result)
        self.assertTrue(result["stale"])
        # 兜底只是这一次的显示；存着的原读数仍绑着原来的账号
        with open(self.cache, encoding="utf-8") as handle:
            kept = json.load(handle)["quota"]
        self.assertEqual(kept["_identity"], fingerprint("synthetic-A"))

    def test_sync_snapshot_strips_local_identity_markers(self):
        source = {"quota_identity": {"claude": "synthetic-A"}, "claude": {"ranges": {}}, "codex": {}}
        result = sync.safe_payload(source)
        self.assertNotIn("quota_identity", result)
        self.assertIn("quota_identity", source)


if __name__ == "__main__":
    unittest.main()
