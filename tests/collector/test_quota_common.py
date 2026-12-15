"""额度公共件：真实 Context 的请求（只连本机回环地址）、JSON 请求的报错口径、数字换算、缓存读写。"""

import http.server
import json
import os
import threading
import unittest

from collector.quotas import common
from collector.quotas.context import Context
from rewrite_support import CollectorTestCase


class _Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        routes = {
            "/ok": (200, {}, b'{"a": 1}'),
            "/redirect": (302, {"Location": "/ok"}, b""),
            "/denied": (401, {}, b'{"error": "no"}'),
            "/big": (200, {}, b'"' + b"x" * 100 + b'"'),
            "/text": (200, {}, b"not json"),
        }
        status, headers, body = routes.get(self.path, (404, {}, b""))
        self.send_response(status)
        for key, value in headers.items():
            self.send_header(key, value)
        self.send_header("X-Seen-Auth", self.headers.get("Authorization", ""))
        self.end_headers()
        self.wfile.write(body)


class RealRequestTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = http.server.HTTPServer(("127.0.0.1", 0), _Handler)
        cls.base = f"http://127.0.0.1:{cls.server.server_address[1]}"
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()

    def test_request_does_not_follow_redirects_and_returns_errors(self):
        ctx = Context()
        self.assertEqual(ctx.request(self.base + "/redirect").status, 302)
        denied = ctx.request(self.base + "/denied", headers={"Authorization": "x"})
        self.assertEqual((denied.status, denied.body, denied.headers.get("X-Seen-Auth")),
                         (401, b'{"error": "no"}', "x"))
        self.assertEqual(len(ctx.request(self.base + "/big", max_bytes=10).body), 11)

    def test_json_request_errors(self):
        ctx = Context()
        self.assertEqual(common.json_request(ctx, self.base + "/ok"), {"a": 1})
        with self.assertRaisesRegex(RuntimeError, r"^HTTP 401$"):
            common.json_request(ctx, self.base + "/denied")
        with self.assertRaisesRegex(RuntimeError, r"^HTTP 302$"):
            common.json_request(ctx, self.base + "/redirect")
        self.assertEqual(common.json_request(ctx, self.base + "/denied", with_status=True),
                         (401, {"error": "no"}))
        with self.assertRaisesRegex(ValueError, "too large"):
            common.json_request(ctx, self.base + "/big", max_bytes=10)
        with self.assertRaisesRegex(ValueError, "not valid JSON"):
            common.json_request(ctx, self.base + "/text")


class RealRunTest(unittest.TestCase):
    def test_max_output_caps_what_is_read(self):
        done = Context().run(["/bin/sh", "-c", "head -c 100000 /dev/zero; echo oops >&2"], timeout=10,
                             max_output=10)
        self.assertEqual((done.returncode, len(done.stdout), done.stderr), (0, 11, b""))

    def test_request_cannot_follow_redirects(self):
        # 守卫：别再加“跟随跳转”的开关，跟随跳转会把 Authorization 带到别的主机
        import inspect
        self.assertNotIn("redirects", inspect.signature(Context.request).parameters)


class NumbersTest(unittest.TestCase):
    def test_conversions(self):
        self.assertIsNone(common.number(True))
        self.assertIsNone(common.number(float("nan")))
        self.assertEqual(common.number(" 12.5 "), 12.5)
        self.assertEqual(common.integer("3.0"), 3)
        self.assertIsNone(common.integer(3.5))
        self.assertEqual(common.percent(140), 100.0)
        self.assertEqual(common.percent(-1), 0.0)
        self.assertEqual(common.epoch(1_765_760_400_000), 1_765_760_400)
        self.assertIsNone(common.epoch(0))
        self.assertEqual(common.epoch("2025-12-15T01:00:00Z"), 1_765_760_400)
        self.assertEqual(common.money(1234.5), "$1,234.50")
        self.assertEqual(common.money("2", "cny"), "2.00 cny")


class CacheTest(CollectorTestCase):
    def test_round_trip_and_marker_isolation(self):
        quota = {"available": True, "windows": []}
        common.save_quota("zed", "m1", quota, 1000)
        path = common.state_path(common.CACHE_FILE)
        self.assertEqual(os.stat(path).st_mode & 0o777, 0o600)
        self.assertEqual(common.cached_quota("zed", "m1", 300, 1200), quota)
        self.assertIsNone(common.cached_quota("zed", "m2", 300, 1200))
        self.assertIsNone(common.cached_quota("zed", "m1", 300, 1400))
        self.assertEqual(common.cached_quota("zed", "m1", 3600, 1400, stale=True),
                         dict(quota, stale=True, source="cache"))
        self.assertEqual(common.latest_cached_quota("zed", None, 99999), quota)
        common.save_quota("zed", "m1", {"available": False}, 1000)
        self.assertEqual(common.cached_quota("zed", "m1", 300, 1200), quota)   # 不可用的结果不存

    def test_attempts_keep_saved_quota(self):
        common.save_quota("zai", "m", {"available": True}, 1000)
        common.save_attempt("zai", "m", 1100, "empty")
        self.assertEqual(common.recent_attempt("zai", "m", 300, 1200), "empty")
        self.assertIsNone(common.recent_attempt("zai", "m", 50, 1200))
        self.assertEqual(common.cached_quota("zai", "m", 300, 1200), {"available": True})
        with open(common.state_path(common.CACHE_FILE), encoding="utf-8") as handle:
            self.assertEqual(json.load(handle)["version"], 1)


if __name__ == "__main__":
    unittest.main()
