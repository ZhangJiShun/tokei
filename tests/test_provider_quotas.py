"""各家额度来源：开关、缓存、凭据、归一化。直接测新采集器的 collector/quotas。

时间固定、联网和跑命令都由假的 Context 应答；状态文件、凭据库都放进临时 HOME，
不读真实的 ~/.tokei，不碰钥匙串，不联真实网络（回环地址上的本地小服务除外）。
"""
import base64
import json
import os
import sqlite3
import sys
import tempfile
import threading
import time
import unittest
from contextlib import closing
from datetime import datetime, timedelta
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from collector import quotas, sync  # noqa: E402
from collector.core.timeutil import Ranges  # noqa: E402
from collector.quotas import (antigravity, antigravity_probe, common, cursor, opencode_go, sub2api,  # noqa: E402
                              zai, zed)
from collector.quotas.context import Completed, Context, Response  # noqa: E402

NOW = 1_800_000_000


def _jwt(payload):
    def encode(value):
        raw = json.dumps(value, separators=(",", ":")).encode("utf-8")
        return base64.urlsafe_b64encode(raw).decode("ascii").rstrip("=")

    return f"{encode({'alg': 'none'})}.{encode(payload)}.signature"


class FakeContext(Context):
    """时间固定（self.t）；请求和命令都记下来，按 respond / run_result 应答，不碰真实网络和进程。"""

    def __init__(self, now=NOW, env=None):
        super().__init__(env=env)
        self.t = now
        self.requests = []
        self.commands = []
        self.respond = lambda request: (404, {})
        self.run_result = lambda argv: Completed(1, b"")
        self.antigravity_system = FakeSystem()

    def now(self):
        return self.t

    def request(self, url, *, method="GET", headers=None, body=None, timeout=5, max_bytes=1 << 20,
                insecure_loopback_tls=False):
        record = {"url": url, "method": method, "headers": dict(headers or {}), "timeout": timeout,
                  "body": json.loads(body) if body else None, "insecure": insecure_loopback_tls}
        self.requests.append(record)
        outcome = self.respond(record)
        if isinstance(outcome, BaseException):
            raise outcome
        status, payload = outcome
        data = payload if isinstance(payload, bytes) else json.dumps(payload).encode("utf-8")
        return Response(status, {}, data)

    def run(self, argv, *, timeout, input=None, env=None, cwd=None, max_output=None):
        self.commands.append({"argv": list(argv), "input": input, "env": env})
        outcome = self.run_result(list(argv))
        if isinstance(outcome, BaseException):
            raise outcome
        return outcome


class FakeSystem:
    """Antigravity 的进程查询换成假的：谁都不活着，起进程和杀进程直接报错（这些测试不该走到那里）。"""

    def pid_alive(self, pid):
        return False

    def group_alive(self, pgid):
        return False

    def process_group(self, pid):
        raise ProcessLookupError(3, "No such process")

    def realpath(self, path):
        return path

    def kill_group(self, pgid, proc=None):
        raise AssertionError("tests must not kill a process group")

    def spawn(self, *args, **kwargs):
        raise AssertionError("tests must not start agy")


class QuotaTestCase(unittest.TestCase):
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
        self.cache_file = self.state / "provider_quota_cache.json"

    def config(self, **values):
        self.state.mkdir(parents=True, exist_ok=True)
        (self.state / "config.json").write_text(json.dumps(values), encoding="utf-8")


class ProviderSwitchTests(QuotaTestCase):
    def test_provider_queries_are_opt_in_except_local_antigravity(self):
        ctx = Context()
        self.config()
        for name in ("cursor", "grok_bot", "zed", "sub2api", "zai", "opencode_go"):
            self.assertFalse(common.provider_enabled(ctx, name), name)
        self.assertTrue(common.provider_enabled(ctx, "antigravity"))

        self.config(cursor_quota_enabled=True)
        self.assertTrue(common.provider_enabled(ctx, "cursor"))
        with mock.patch.dict(os.environ, {"TOKEI_CURSOR_QUOTA": "0"}):
            self.assertFalse(common.provider_enabled(ctx, "cursor"))

    def test_opencode_go_credentials_require_opt_in(self):
        ctx = FakeContext()
        with mock.patch.dict(os.environ, {"OPENCODE_GO_API_KEY": "fixture-key"}):
            self.config(opencode_go_quota_enabled="false")
            self.assertEqual(opencode_go.fetch(ctx), {})
            self.config(opencode_go_quota_enabled=True)
        self.assertEqual(opencode_go.fetch(ctx)["status"], "missing_key")
        with mock.patch.dict(os.environ, {"OPENCODE_GO_API_KEY": "fixture-key\r\nInvalid header"}):
            self.assertEqual(opencode_go.fetch(ctx)["status"], "invalid_key")
        self.assertEqual(ctx.requests, [])
        self.assertEqual(ctx.commands, [])

    def test_opencode_go_quota_only_runs_when_the_caller_asks_for_it(self):
        # 旧脚本靠 scan_provider_quotas(opencode_go_quota=…) 区分“真联网刷新”和“只读本机”；
        # 新采集器改成由调用方决定查哪些来源，来源模块本身不再有这个参数。
        from collector import shell
        meters = {"usage": {"rolling": {"percent": 5, "resetsAt": "2027-01-15T10:00:00Z"}}}
        ctx = FakeContext()
        ctx.respond = lambda request: (200, meters)
        with mock.patch.dict(os.environ, {"TOKEI_OPENCODE_GO_QUOTA": "1", "OPENCODE_GO_API_KEY": "fixture-key"}), \
                mock.patch.object(opencode_go, "_curl", return_value=None):
            values, errors = quotas.run([], ctx)
            self.assertEqual((values, errors, ctx.requests), ({}, {}, []))
            values, errors = quotas.run(["opencode_go"], ctx)
            self.assertEqual(errors, {})
            self.assertTrue(values["opencode_go"]["available"])
            self.assertEqual(len(ctx.requests), 1)
            result = {}
            quotas.place(result, "opencode_go", values["opencode_go"])
            self.assertEqual(result, {"opencode": {"quota": values["opencode_go"]}})
            # `--local-only` 的整轮采集只查本机已有的读数，不问 OpenCode Go
            local = shell.build({}, local_only=True, cache_dir=str(self.root / "cache"), env=dict(os.environ))
        self.assertEqual(len(ctx.requests), 1)
        self.assertEqual(local["opencode"]["quota"], {})


class OpenCodeGoTests(QuotaTestCase):
    def database(self, rows, name="opencode.db", folder=None):
        folder = folder or self.root / "data" / "opencode"
        folder.mkdir(parents=True, exist_ok=True)
        path = folder / name
        with closing(sqlite3.connect(path)) as db:
            db.execute("CREATE TABLE credential (id TEXT, integration_id TEXT, value TEXT, "
                       "active INTEGER, time_created INTEGER, time_updated INTEGER)")
            db.executemany("INSERT INTO credential VALUES (?, ?, ?, ?, ?, ?)", rows)
            db.commit()
        return path

    def test_opencode_go_reuses_running_service_for_the_active_official_workspace(self):
        password, workspace = "local-service-fixture", "workspace-fixture"
        info = {"version": "2.4.3", "pid": 1234}
        reset_ms = (NOW + 3600) * 1000
        meters = {name: {"percent": used, "resetsAt": reset_ms}
                  for name, used in (("rolling", 0), ("weekly", 31.5), ("monthly", 100))}
        paths = ("/api/info", "/api/experimental/usage/limits")
        ctx = FakeContext()

        def respond(request):
            if request["url"].endswith(paths[0]):
                return 200, info
            return 200, {"data": {"workspace": {"id": workspace}, "go": meters,
                                  "budgets": [{"name": "budget-fixture"}]}}

        ctx.respond = respond
        expected_auth = "Basic " + base64.b64encode(f"opencode:{password}".encode()).decode()

        def calls():
            return [(request["url"].split("127.0.0.1:48080")[1], request["headers"]["Authorization"])
                    for request in ctx.requests]

        with mock.patch.dict(os.environ, {
                "TOKEI_OPENCODE_GO_QUOTA": "1", "XDG_DATA_HOME": str(self.root / "data"),
                "XDG_STATE_HOME": str(self.root / "state"),
                "TOKEI_OPENCODE_GO_API_KEY": "retired-fixture", "TOKEI_OPENCODE_GO_REQUIRES_OVERRIDE": "1"}):
            registration = self.root / "state" / "opencode" / "service.json"
            registration.parent.mkdir(parents=True)
            service = {**info, "id": "service-fixture", "password": password, "url": "http://localhost:48080"}

            def write_registration():
                registration.write_text(json.dumps(service), encoding="utf-8")
                registration.chmod(0o600)

            credential = {"type": "oauth", "access": "oauth-fixture",
                          "metadata": {"orgID": workspace, "server": "https://opencode.ai/console"}}
            self.database([("account-fixture", "opencode", json.dumps(credential), 1, 1, 1)])
            db_path = self.root / "data" / "opencode" / "opencode.db"
            write_registration()

            quota = opencode_go.fetch(ctx)
            self.assertTrue(quota["available"])
            self.assertEqual([w["id"] for w in quota["windows"]],
                             ["opencode-go-5h", "opencode-go-weekly", "opencode-go-monthly"])
            self.assertEqual([w["used_pct"] for w in quota["windows"]], [0, 31.5, 100])
            self.assertEqual([w["reset"] for w in quota["windows"]], [NOW + 3600] * 3)
            self.assertEqual(opencode_go.fetch(ctx), quota)
            self.assertEqual(calls(), [(path, expected_auth) for path in paths])
            cache = self.cache_file.read_text(encoding="utf-8")
            for private in (password, expected_auth, workspace, "oauth-fixture", "budget-fixture"):
                self.assertNotIn(private, cache)

            def set_credential(value):
                with closing(sqlite3.connect(db_path)) as db:
                    db.execute("UPDATE credential SET value = ?", (json.dumps(value),))
                    db.commit()

            credential["metadata"]["server"] = "https://other.example/console"
            set_credential(credential)
            self.assertEqual(opencode_go.fetch(ctx)["status"], "missing_key")
            self.assertEqual(len(ctx.requests), 2)

            credential["metadata"] = {"orgID": "other-workspace", "server": "https://opencode.ai/console"}
            set_credential(credential)
            self.assertEqual(opencode_go.fetch(ctx)["status"], "unavailable")
            self.assertEqual(len(ctx.requests), 4)
            service.update(id="stale-service", pid=4321)
            write_registration()
            self.assertEqual(opencode_go.fetch(ctx)["status"], "unavailable")
            self.assertEqual(calls()[4:], [(paths[0], expected_auth)])

            service["url"] = "http://other.example:8080"
            write_registration()
            self.assertEqual(opencode_go.fetch(ctx)["status"], "missing_key")
            self.assertEqual(len(ctx.requests), 5)
        # 已退役的环境变量里的 Key 不会被拿去查官方接口
        self.assertFalse([r for r in ctx.requests if "opencode.ai" in r["url"]])
        self.assertEqual(ctx.commands, [])

    def test_opencode_go_uses_the_active_local_go_key_or_opencode_environment(self):
        data = self.root / "custom"
        data.mkdir()
        env = {"TOKEI_OPENCODE_DATA_DIR": str(data)}
        with mock.patch.dict(os.environ, env):
            auth = data / "auth.json"
            v1 = {"opencode": {"type": "api", "key": "other-provider"}}
            auth.write_text(json.dumps(v1), encoding="utf-8")
            self.assertFalse(opencode_go.api_key(os.environ))
            v1["opencode-go"] = {"type": "api", "key": "legacy-fixture"}
            auth.write_text(json.dumps(v1), encoding="utf-8")
            self.assertEqual(opencode_go.api_key(os.environ), "legacy-fixture")

            db = self.database([
                ("one", "opencode-go", '{"type":"key","key":"active-fixture"}', 1, 1, 1),
                ("two", "opencode-go", '{"type":"key","key":"inactive-fixture"}', 0, 2, 2),
                ("three", "opencode", '{"type":"key","key":"unrelated-fixture"}', 1, 3, 3)],
                name="custom-opencode.db", folder=data)
            original_db = db.read_bytes()
            with mock.patch.dict(os.environ, {"OPENCODE_DB": db.name}):
                self.assertEqual(opencode_go.api_key(os.environ), "active-fixture")
                self.assertEqual(db.read_bytes(), original_db)
                with closing(sqlite3.connect(db)) as connection, connection:
                    connection.execute("DELETE FROM credential WHERE integration_id = 'opencode-go'")
                # 新版凭据表说了算：表里删掉的 Key 不会从旧的 auth.json 里捡回来
                self.assertFalse(opencode_go.api_key(os.environ))
                with mock.patch.dict(os.environ, {"OPENCODE_GO_API_KEY": "opencode-fixture"}):
                    self.assertEqual(opencode_go.api_key(os.environ), "opencode-fixture")

    def test_opencode_go_uses_official_used_percent_and_reset(self):
        payload = {"usage": {
            "monthly": {"percent": 0, "resetsAt": "2026-12-01T00:00:00.000Z"},
            "rolling": {"percent": 30, "resetsAt": "2026-11-21T23:00:00+08:00"},
            "weekly": {"percent": 100, "status": "rate-limited", "resetsAt": "2026-11-23T00:00:00Z"},
            "unknown": {"percent": 10, "resetsAt": "2026-12-01T00:00:00Z"},
        }}
        quota = opencode_go.normalize(payload, 123)
        self.assertTrue(quota["available"])
        self.assertEqual(quota["updated"], 123)
        self.assertEqual([w["id"] for w in quota["windows"]],
                         ["opencode-go-5h", "opencode-go-weekly", "opencode-go-monthly"])
        self.assertEqual([w["used_pct"] for w in quota["windows"]], [30, 100, 0])
        self.assertEqual([w["window_minutes"] for w in quota["windows"]], [300, 10080, None])
        self.assertEqual(quota["windows"][0]["reset"],
                         int(datetime(2026, 11, 21, 15, tzinfo=__import__("datetime").timezone.utc).timestamp()))
        for invalid in [None, False, "30", -1, 101]:
            payload["usage"]["rolling"]["percent"] = invalid
            self.assertEqual(len(opencode_go.normalize(payload, 123)["windows"]), 2)
        payload["usage"]["weekly"]["resetsAt"] = "not a timestamp"
        self.assertEqual(len(opencode_go.normalize(payload, 123)["windows"]), 1)
        self.assertFalse(opencode_go.normalize({"usage": []}, 123)["available"])

    def test_opencode_go_locked_database_does_not_read_older_credentials(self):
        ctx = FakeContext()
        env = {"TOKEI_OPENCODE_GO_QUOTA": "1", "OPENCODE_API_KEY": "different-fixture",
               "XDG_DATA_HOME": str(self.root / "data")}
        with mock.patch.dict(os.environ, env):
            db = self.database([("1", "opencode-go", '{"type":"key","key":"legacy-fixture"}', 1, 1, 1)])
            with closing(sqlite3.connect(db)) as writer:
                writer.execute("BEGIN EXCLUSIVE")
                self.assertEqual(opencode_go.fetch(ctx)["status"], "unavailable")
        self.assertEqual(ctx.requests, [])
        self.assertEqual(ctx.commands, [])

    def test_opencode_go_caches_by_key_and_handles_rejections_without_leaking_credentials(self):
        now = int(datetime(2026, 11, 21, 14, tzinfo=__import__("datetime").timezone.utc).timestamp())
        meters = {"usage": {"rolling": {"percent": 37, "resetsAt": "2026-11-21T14:02:00Z"}}}
        ctx = FakeContext(now)
        with mock.patch.dict(os.environ, {"TOKEI_OPENCODE_GO_QUOTA": "1",
                                          "OPENCODE_GO_API_KEY": "private-fixture-a"}), \
                mock.patch.object(opencode_go, "request_usage", return_value=(200, meters)) as request:
            # 早期版本的指纹下存过一条“没订阅”：新版不认它，照常去查
            legacy = common.marker("opencode_go", "private-fixture-a")
            common.save_quota("opencode_go", legacy, {"available": False, "status": "no_subscription"}, now,
                              cache_unavailable=True)
            quota = opencode_go.fetch(ctx)
            self.assertEqual(quota["windows"][0]["used_pct"], 37)
            request.assert_called_once_with(ctx, "private-fixture-a")
            self.assertEqual(opencode_go.fetch(ctx), quota)
            self.assertEqual(request.call_count, 1)

            # 窗口已重置：即使还在正常有效期内也要重新查
            ctx.t += 120
            request.side_effect = TimeoutError("opaque-error-body private-fixture-a")
            stale = opencode_go.fetch(ctx)
            self.assertTrue(stale["stale"])
            self.assertEqual(opencode_go.fetch(ctx), stale)
            self.assertEqual(request.call_count, 2)

            os.environ["OPENCODE_GO_API_KEY"] = "private-fixture-b"
            self.assertEqual(opencode_go.fetch(ctx)["status"], "unavailable")
            request.side_effect = None
            for code, payload, status in [
                (403, {"cloudflare_error": True, "error_code": 1010}, "unavailable"),
                (403, {"type": "error", "error": {"type": "ForbiddenError"}}, "unavailable"),
                (401, {"type": "error", "error": {"type": "AuthError"}}, "invalid_key"),
                (403, {"type": "error", "error": {
                    "type": "EntitlementError", "message": "opaque-error-body"}}, "no_subscription"),
            ]:
                ctx.t += 360
                request.return_value = (code, payload)
                self.assertEqual(opencode_go.fetch(ctx)["status"], status)
                before = request.call_count
                self.assertEqual(opencode_go.fetch(ctx)["status"], status)
                self.assertEqual(request.call_count, before)
        cache = self.cache_file.read_text(encoding="utf-8")
        self.assertNotIn("private-fixture", cache)
        self.assertNotIn("opaque-error-body", cache)

    def test_opencode_go_curl_passes_only_network_settings_and_pipes_the_key(self):
        key = "private-fixture"
        network = {"HTTPS_PROXY": "http://proxy.fixture:8080", "NO_PROXY": "localhost",
                   "CURL_CA_BUNDLE": "ca.fixture"}
        ctx = FakeContext(env={
            **network, "OPENCODE_API_KEY": key, "TOKEI_OPENCODE_GO_API_KEY": key,
            "TOKEI_ZED_ACCESS_TOKEN": "zed-fixture", "UNRELATED_TOOL_TOKEN": "other-fixture",
            "SSLKEYLOGFILE": "keylog.fixture", "LD_PRELOAD": "loader.fixture",
            "DYLD_INSERT_LIBRARIES": "loader.fixture", "PATH": "path.fixture"})
        ctx.run_result = lambda argv: Completed(0, b'{"error_code":1010}\n403')
        with mock.patch.object(opencode_go, "_curl", return_value="/usr/bin/curl"):
            self.assertEqual(opencode_go.request_usage(ctx, key), (403, {"error_code": 1010}))
        call, = ctx.commands
        argv = call["argv"]
        self.assertEqual(argv[:2], ["/usr/bin/curl", "-q"])
        self.assertEqual(argv[-2:], ["--url", "https://opencode.ai/inference/go/v1/usage"])
        self.assertNotIn(key, " ".join(argv))
        self.assertNotIn("--location", argv)
        self.assertEqual(argv[argv.index("--header") + 1], "@-")
        self.assertEqual(call["input"], b"Authorization: Bearer private-fixture\n")
        self.assertEqual(call["env"], network)
        self.assertEqual(ctx.requests, [])

    def test_opencode_go_without_curl_sends_the_key_in_a_header_to_the_official_address(self):
        # 旧脚本在 Windows 上要从系统目录找 curl.exe；新采集器只支持 macOS，没有 curl 时的等价路径是直接发请求。
        ctx = FakeContext()
        ctx.respond = lambda request: (200, {})
        with mock.patch.object(opencode_go, "_curl", return_value=None):
            self.assertEqual(opencode_go.request_usage(ctx, "fixture"), (200, {}))
        request, = ctx.requests
        self.assertEqual(request["url"], "https://opencode.ai/inference/go/v1/usage")
        self.assertEqual(request["headers"]["Authorization"], "Bearer fixture")
        self.assertEqual(ctx.commands, [])


class HttpAndCacheTests(QuotaTestCase):
    def serve(self, handler):
        server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(thread.join)
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return server

    def test_provider_http_does_not_follow_redirects_with_credentials(self):
        leaked = []

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                if self.path == "/start":
                    self.send_response(302)
                    self.send_header("Location", "/leak")
                    self.end_headers()
                    self.wfile.write(b"{}")
                    return
                leaked.append(self.headers.get("Authorization"))
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b"{}")

            def log_message(self, _format, *_args):
                pass

        server = self.serve(Handler)
        url = f"http://127.0.0.1:{server.server_port}/start"
        with self.assertRaises(RuntimeError):
            common.json_request(Context(), url, headers={"Authorization": "Bearer secret"})
        self.assertEqual(common.json_request(Context(), url, headers={"Authorization": "Bearer secret"},
                                             with_status=True), (302, {}))
        self.assertEqual(leaked, [])

    def test_antigravity_csrf_bypasses_environment_and_system_proxies(self):
        import urllib.request
        token = "fixture-only-csrf"

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):
                self.rfile.read(int(self.headers.get("Content-Length", "0")))
                self.server.records.append(dict(self.headers))
                body = json.dumps({"source": self.server.label}).encode()
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *_args):
                pass

        servers = []
        for label in ("proxy", "target"):
            server = self.serve(Handler)
            server.label, server.records = label, []
            servers.append(server)
        proxy, target = servers
        proxy_url = f"http://127.0.0.1:{proxy.server_port}"
        endpoint = ("http", target.server_port, token, True)
        for source in ("environment", "system"):
            with self.subTest(source=source):
                proxy.records.clear()
                target.records.clear()
                environment = {"http_proxy": proxy_url} if source == "environment" else {}
                discovery = (mock.patch("urllib.request.getproxies", return_value={"http": proxy_url})
                             if source == "system" else mock.patch(
                                 "urllib.request.getproxies", wraps=urllib.request.getproxies))
                # 环境变量和系统代理里都没有给本机地址开例外，请求也不能走代理
                with mock.patch.dict(os.environ, environment, clear=True), discovery, \
                        mock.patch("urllib.request.proxy_bypass", return_value=False):
                    self.assertNotIn("NO_PROXY", os.environ)
                    self.assertNotIn("no_proxy", os.environ)
                    response = antigravity._post(Context(), endpoint, "/fixture", {}, 5)
                self.assertEqual(proxy.records, [], "proxy must receive no request or headers")
                self.assertEqual(response, {"source": "target"})
                self.assertEqual(len(target.records), 1)
                self.assertEqual(target.records[0]["X-Codeium-Csrf-Token"], token)

    def test_provider_external_https_keeps_proxy_support_and_tls_verification(self):
        import ssl
        import urllib.request
        response = mock.MagicMock()
        response.__enter__.return_value = mock.Mock(status=200, headers={}, read=lambda _n: b"{}")
        proxy_url = "http://127.0.0.1:1"
        built = []
        original_build = urllib.request.build_opener

        def capture_opener(*handlers):
            opener = original_build(*handlers)
            built.append(opener)
            return opener

        with mock.patch("urllib.request.getproxies", return_value={"https": proxy_url}), \
                mock.patch("urllib.request.build_opener", side_effect=capture_opener) as build, \
                mock.patch("urllib.request.OpenerDirector.open", return_value=response), \
                mock.patch.object(ssl, "_create_unverified_context") as insecure:
            Context().request("https://quota.fixture.invalid/usage", insecure_loopback_tls=True)
        insecure.assert_not_called()
        self.assertFalse(any(isinstance(h, urllib.request.ProxyHandler) for h in build.call_args.args))
        proxies = [h for h in built[0].handlers if isinstance(h, urllib.request.ProxyHandler)]
        self.assertEqual(proxies[0].proxies, {"https": proxy_url})
        tls = [h for h in built[0].handlers if isinstance(h, urllib.request.HTTPSHandler)]
        self.assertEqual(len(tls), 1)
        context = getattr(tls[0], "_context", None) or ssl.create_default_context()
        self.assertEqual(context.verify_mode, ssl.CERT_REQUIRED)
        self.assertTrue(context.check_hostname)

    def test_provider_proxy_bypass_is_limited_to_loopback_hosts(self):
        import urllib.request
        response = mock.MagicMock()
        response.__enter__.return_value = mock.Mock(status=200, headers={}, read=lambda _n: b"{}")
        for host, local in (("127.0.0.1", True), ("127.0.0.2", True),
                            ("[::1]", True), ("localhost", True),
                            ("localhost.fixture.invalid", False), ("192.0.2.1", False)):
            with self.subTest(host=host), \
                    mock.patch("urllib.request.build_opener", wraps=urllib.request.build_opener) as build, \
                    mock.patch("urllib.request.OpenerDirector.open", return_value=response):
                Context().request(f"http://{host}/fixture")
            proxies = [h for h in build.call_args.args if isinstance(h, urllib.request.ProxyHandler)]
            self.assertEqual(len(proxies), int(local))
            if local:
                self.assertEqual(proxies[0].proxies, {})

    def test_provider_cache_is_scoped_to_credentials_without_storing_secret(self):
        marker = common.marker("sub2api", "secret-a", "https://api.test")
        quota = {"available": True, "windows": [], "updated": NOW}
        common.save_quota("sub2api", marker, quota, NOW)

        self.assertNotIn("secret-a", self.cache_file.read_text(encoding="utf-8"))
        self.assertEqual(self.cache_file.stat().st_mode & 0o777, 0o600)
        self.assertEqual(common.cached_quota("sub2api", marker, 60, NOW + 30)["available"], True)
        other = common.marker("sub2api", "secret-b", "https://api.test")
        self.assertIsNone(common.cached_quota("sub2api", other, 60, NOW + 30))

    def test_provider_accounts_are_not_written_to_sync_snapshots(self):
        payload = {
            "claude": {"ranges": {}},
            "cursor": {"account": "cursor@example.com"},
            "zed": {"account": "octocat"},
            "sub2api": {"available": True},
            "zai": {"available": True},
            "antigravity": {"account": "gemini@example.com"},
            "_errors": {"antigravity_quota": "local-only diagnostic", "claude": "unreadable log",
                        "opencode_go_quota": "local-only diagnostic"},
            "opencode": {"ranges": {"today": {"out": 10}}, "quota": {"available": True}},
            "grok_bot": {
                "ranges": {"today": {"sessions": 1}},
                "quota": {"available": True, "usage": {"ranges": {"today": {"tokens": 99}}}},
            },
        }
        snapshot = sync.safe_payload(payload)

        self.assertIn("claude", snapshot)
        for provider in ("cursor", "zed", "sub2api", "zai", "antigravity"):
            self.assertNotIn(provider, snapshot)
        self.assertEqual(snapshot["grok_bot"], payload["grok_bot"])
        self.assertEqual(snapshot["opencode"], {"ranges": {"today": {"out": 10}}})
        self.assertIn("quota", payload["opencode"])
        self.assertEqual(snapshot["_errors"], {"claude": "unreadable log"})
        self.assertIn("antigravity_quota", payload["_errors"])
        self.assertIn("cursor", payload)

    def test_exhausted_provider_cache_rechecks_hourly_and_validates_future_skew(self):
        now = 1800000000
        quota = {"available": True, "windows": [{"used_pct": 100, "reset": now + 7 * 86400}]}
        for fetched_at, expected in ((now - 3599, True), (now - 3600, False),
                                     (now - 86400, False), (now + 301, False),
                                     (now + 300, True)):
            common.save_quota("antigravity", "fixture", quota, fetched_at)
            for reader in (lambda **kw: common.cached_quota("antigravity", "fixture", now=now, **kw),
                           lambda **kw: common.latest_cached_quota("antigravity", now=now, **kw)):
                with self.subTest(fetched_at=fetched_at, reader=reader):
                    self.assertEqual(reader(max_age=60) is not None, expected)

    def test_exhausted_provider_cache_cannot_hide_another_reset_window(self):
        now = 1800000000
        for used in (20, 100):
            for reverse in (False, True):
                windows = [{"used_pct": used, "reset": now - 1},
                           {"used_pct": 100, "reset": now + 86400}]
                if reverse:
                    windows.reverse()
                quota = {"available": True, "windows": windows}
                with self.subTest(used=used, reverse=reverse):
                    common.save_quota("antigravity", "fixture", quota, now - 500)
                    self.assertIsNone(common.cached_quota("antigravity", "fixture", 60, now))
                    self.assertIsNone(common.latest_cached_quota("antigravity", 60, now))

    def test_provider_cache_historical_fallback_keeps_history_and_skew_check(self):
        now = 1800000000
        for exhausted in (False, True):
            quota = {"available": True, "windows": [
                {"used_pct": 100 if exhausted else 20, "reset": now + 86400},
                {"used_pct": 20, "reset": now - 1},
            ]}
            common.save_quota("antigravity", "fixture", quota, now - 86400)
            for reader in (lambda max_age, **kw: common.cached_quota("antigravity", "fixture", max_age, now, **kw),
                           lambda max_age, **kw: common.latest_cached_quota("antigravity", max_age, now, **kw)):
                history = reader(None, stale=True)
                self.assertEqual(history["windows"], quota["windows"])
                self.assertTrue(history["stale"])
                self.assertEqual(history["source"], "cache")
                history["windows"].clear()
                self.assertEqual(len(reader(None)["windows"]), 2)
                common.save_quota("antigravity", "fixture", quota, now + 301)
                self.assertIsNone(reader(None))
                common.save_quota("antigravity", "fixture", quota, now - 86400)

    def test_antigravity_quota_exhausted_sleep_retention(self):
        quota = {
            "available": True,
            "windows": [
                {"id": "antigravity-gemini-weekly", "used_pct": 50.0, "reset": 1800003600},
                {"id": "antigravity-gemini-5h", "used_pct": 100.0, "reset": 1800001800},
            ],
            "updated": 1800000000,
        }
        self.assertEqual(common.exhausted_reset_at(quota, 1800000100), 1800001800.0)
        marker = "exhausted-marker"
        common.save_quota("antigravity", marker, quota, 1800000000)

        # 在 reset 之前，即使超过常规 TTL（如 300 秒），也依然复用缓存
        cached = common.cached_quota("antigravity", marker, 60, 1800000500)
        self.assertIsNotNone(cached)
        self.assertTrue(cached["available"])
        # 超过 reset 之后，正常过期返回 None
        self.assertIsNone(common.cached_quota("antigravity", marker, 60, 1800002000))


class CursorTests(QuotaTestCase):
    def test_cursor_reads_app_auth_and_maps_usage_summary(self):
        token = _jwt({"sub": "auth0|cursor-user", "email": "cursor@example.com", "exp": 4_000_000_000})
        db_path = self.root / "state.vscdb"
        with closing(sqlite3.connect(db_path)) as connection:
            connection.execute("CREATE TABLE ItemTable (key TEXT PRIMARY KEY, value TEXT)")
            connection.execute("INSERT INTO ItemTable (key, value) VALUES (?, ?)",
                               ("cursorAuth/accessToken", token))
            connection.commit()
        with mock.patch.dict(os.environ, {"TOKEI_CURSOR_AUTH_DB": str(db_path)}):
            session = cursor.session(FakeContext())

        self.assertEqual(session["account"], "cursor@example.com")
        self.assertIn("WorkosCursorSessionToken=cursor-user%3A%3A", session["cookie"])
        summary = {
            "billingCycleStart": "2026-08-01T00:00:00Z",
            "billingCycleEnd": "2026-09-01T00:00:00Z",
            "membershipType": "pro",
            "individualUsage": {
                "plan": {"used": 388, "limit": 2000, "totalPercentUsed": 19.4,
                         "autoPercentUsed": 12.5, "apiPercentUsed": 7.5},
                "onDemand": {"enabled": True, "used": 450, "limit": 1000},
            },
        }
        quota = cursor.normalize(summary, NOW, sess=session)

        self.assertTrue(quota["available"])
        self.assertEqual(quota["plan"], "Cursor Pro")
        self.assertEqual([row["id"] for row in quota["windows"]], ["cursor-auto", "cursor-api"])
        self.assertEqual([row["used_pct"] for row in quota["windows"]], [12.5, 7.5])
        self.assertEqual(quota["windows"][0]["reset"], 1_788_220_800)
        self.assertEqual(quota["details"][0]["value"], "$3.88 / $20.00")
        self.assertEqual(quota["details"][1]["value"], "$4.50 / $10.00")
        self.assertIsNone(quota["windows"][1]["detail"])

    def test_cursor_total_spend_uses_percent_when_plan_used_is_allotment(self):
        quota = cursor.normalize({
            "membershipType": "pro_plus",
            "individualUsage": {"plan": {"used": 7000, "limit": 7000, "totalPercentUsed": 8.365737,
                                         "autoPercentUsed": 7.173333, "apiPercentUsed": 24.0}},
        }, NOW)

        self.assertEqual([row["id"] for row in quota["windows"]], ["cursor-auto", "cursor-api"])
        self.assertIsNone(quota["windows"][1]["detail"])
        self.assertEqual(quota["details"][0]["value"], "$16.80 / $70.00")
        self.assertEqual([row["used_pct"] for row in quota["windows"]], [7.173333, 24.0])

    def test_cursor_legacy_request_quota_overrides_token_percent(self):
        summary = {"membershipType": "pro",
                   "individualUsage": {"plan": {"used": 500, "limit": 1000, "totalPercentUsed": 50}}}
        legacy = {"gpt-4": {"numRequestsTotal": 240, "maxRequestUsage": 500}}
        quota = cursor.normalize(summary, NOW, request_usage=legacy)

        self.assertEqual(len(quota["windows"]), 1)
        self.assertEqual(quota["windows"][0]["used_pct"], 48.0)
        self.assertEqual(quota["windows"][0]["detail"], "240 / 500 requests")

    def test_cursor_fetch_uses_cookie_and_normalized_legacy_user_id(self):
        session = {
            "cookie": "WorkosCursorSessionToken=cursor-user%3A%3Atoken",
            "account": "cursor@example.com",
            "subject": "auth0|cursor-user",
            "user_id": "cursor-user",
            "marker": "cursor-marker",
        }
        ctx = FakeContext()

        def respond(request):
            url = request["url"]
            self.assertEqual(request["headers"]["Cookie"], "WorkosCursorSessionToken=cursor-user%3A%3Atoken")
            if url.endswith("/api/usage-summary"):
                return 200, {"membershipType": "pro", "individualUsage": {"plan": {"used": 100, "limit": 1000}}}
            if url.endswith("/api/auth/me"):
                return 200, {"sub": "auth0|cursor-user", "email": "cursor@example.com"}
            if "/api/usage?" in url:
                self.assertTrue(url.endswith("user=cursor-user"), url)
                return 200, {"gpt-4": {"numRequestsTotal": 24, "maxRequestUsage": 100}}
            if url.endswith("/api/dashboard/get-filtered-usage-events"):
                self.assertEqual(request["method"], "POST")
                return 200, {"totalUsageEventsCount": 0, "usageEventsDisplay": []}
            self.assertEqual(request["method"], "POST")
            self.assertEqual(request["headers"]["Origin"], "https://cursor.com")
            return 200, {"hasNonZeroIncludedLimit": False}

        ctx.respond = respond
        quota = cursor.fetch_quota(ctx, session)

        self.assertEqual(quota["windows"][0]["used_pct"], 24.0)
        self.assertEqual(len(ctx.requests), 5)
        self.assertEqual(quota["usage"]["ranges"]["today"]["tokens"], 0)

    def test_cursor_usage_events_map_tokens_cost_and_models(self):
        ctx = FakeContext(int(datetime(2026, 12, 15, 12, 0).timestamp()))
        stamp = int(ctx.now() * 1000)
        events = [
            {"timestamp": str(stamp), "model": "gpt-5.6-sol-medium",
             "tokenUsage": {"inputTokens": 100, "outputTokens": 20, "cacheReadTokens": 30,
                            "cacheWriteTokens": 10, "totalCents": 12.5}},
            {"timestamp": stamp, "model": "gpt-5.6-sol-medium",
             "tokenUsage": {"inputTokens": 40, "outputTokens": 5, "cacheReadTokens": 0,
                            "cacheWriteTokens": 0, "totalCents": "2.5"}},
        ]

        today = cursor.usage_from_events(ctx, events)["ranges"]["today"]

        self.assertEqual(today["tokens"], 205)
        self.assertEqual(today["in"], 140)
        self.assertEqual(today["out"], 25)
        self.assertEqual(today["cr"], 30)
        self.assertEqual(today["cw"], 10)
        self.assertEqual(today["requests"], 2)
        self.assertAlmostEqual(today["cost"], 0.15)
        self.assertEqual(today["models"][0]["name"], "GPT-5.6 Sol")
        self.assertEqual(today["models"][0]["tokens"], 205)


class ZedTests(QuotaTestCase):
    def test_zed_maps_limited_and_unlimited_prediction_plans(self):
        payload = {
            "user": {"id": 42, "github_login": "octocat", "name": "Octo Cat"},
            "plan": {
                "plan_v3": "zed_pro",
                "subscription_period": {"started_at": "2026-08-01T00:00:00Z", "ended_at": "2026-09-01T00:00:00Z"},
                "usage": {"edit_predictions": {"used": 12, "limit": {"limited": 50}}},
                "has_overdue_invoices": False,
            },
        }
        quota = zed.normalize(payload, NOW)

        self.assertEqual(quota["plan"], "Zed Pro")
        self.assertEqual(quota["account"], "octocat")
        self.assertEqual(quota["windows"][0]["used_pct"], 24.0)
        self.assertEqual(quota["windows"][0]["detail"], "12 / 50 predictions")

        payload["plan"]["usage"]["edit_predictions"]["limit"] = "unlimited"
        unlimited = zed.normalize(payload, NOW)
        self.assertEqual(unlimited["windows"][0]["used_pct"], 0.0)
        self.assertEqual(unlimited["windows"][0]["detail"], "Unlimited")

    def test_zed_lists_plans_for_each_organization(self):
        payload = {
            "user": {"github_login": "octocat", "name": "Octo Cat"},
            "default_organization_id": 10,
            "organizations": [
                {"id": 10, "name": "Octo's Organization", "is_personal": True},
                {"id": 20, "name": "Zed VIP", "is_personal": False},
            ],
            "plans_by_organization": {"10": "zed_student", "20": "zed_vip"},
            "plan": {"plan_v3": "zed_student",
                     "usage": {"edit_predictions": {"used": 2, "limit": {"limited": 10}}}},
        }
        quota = zed.normalize(payload, NOW)

        self.assertEqual(quota["plan"], "Zed Student + Zed VIP")
        self.assertEqual(quota["details"], [
            {"label": "账号", "value": "Octo Cat"},
            {"label": "Octo's Organization", "value": "Zed Student", "secondary": "当前组织"},
            {"label": "Zed VIP", "value": "Zed VIP"},
        ])
        self.assertEqual(quota["windows"][0]["used_pct"], 20.0)

    def test_zed_settings_reject_cross_origin_credentials(self):
        trusted = zed.connection({"credentials_url": "zed-preview-key", "server_url": "https://zed.dev"})
        self.assertEqual(trusted["service"], "zed-preview-key")
        self.assertEqual(trusted["api_url"], "https://cloud.zed.dev/client/users/me")
        self.assertIsNone(zed.connection({"credentials_url": "https://zed.dev",
                                          "server_url": "https://attacker.example.com"}))
        self.assertIsNone(zed.connection({"server_url": "http://localhost:3000"}))

    def test_zed_fetch_sends_native_authorization_header(self):
        payload = {
            "user": {"id": 42, "github_login": "octocat", "name": None},
            "plan": {"plan_v3": "zed_pro", "subscription_period": None,
                     "usage": {"edit_predictions": {"used": 1, "limit": {"limited": 10}}},
                     "has_overdue_invoices": False},
        }
        settings = self.root / "zed-settings.json"
        settings.write_text(json.dumps({"server_url": "https://zed.dev", "credentials_url": "https://zed.dev"}),
                            encoding="utf-8")
        ctx = FakeContext()
        ctx.respond = lambda request: (200, payload)
        with mock.patch.dict(os.environ, {"TOKEI_ZED_QUOTA": "1", "TOKEI_ZED_USER_ID": "42",
                                          "TOKEI_ZED_ACCESS_TOKEN": "zed-token",
                                          "TOKEI_ZED_SETTINGS": str(settings)}):
            quota = zed.fetch(ctx)

        request, = ctx.requests
        self.assertEqual(request["url"], "https://cloud.zed.dev/client/users/me")
        self.assertEqual(request["headers"]["Authorization"], "42 zed-token")
        self.assertEqual(request["headers"]["User-Agent"], "Tokei/1.0")
        self.assertEqual(quota["windows"][0]["used_pct"], 10.0)


class Sub2ApiAndZaiTests(QuotaTestCase):
    def test_sub2api_validates_url_and_maps_subscription_windows(self):
        self.assertEqual(sub2api.usage_url("https://api.example.com", "Asia/Taipei"),
                         "https://api.example.com/v1/usage?days=30&timezone=Asia%2FTaipei")
        self.assertEqual(sub2api.usage_url("http://127.0.0.1:8080/v1", "UTC"),
                         "http://127.0.0.1:8080/v1/usage?days=30&timezone=UTC")
        self.assertIsNone(sub2api.usage_url("http://api.example.com", "UTC"))
        self.assertIsNone(sub2api.usage_url("https://user:pass@api.example.com", "UTC"))

        quota = sub2api.normalize({
            "mode": "unrestricted", "isValid": True, "planName": "Claude Team", "balance": 42.5, "unit": "USD",
            "subscription": {
                "daily_usage_usd": 2, "weekly_usage_usd": 10, "monthly_usage_usd": 30,
                "daily_limit_usd": 10, "weekly_limit_usd": 40, "monthly_limit_usd": 100,
                "expires_at": "2026-09-01T00:00:00Z",
            },
            "usage": {"today": {"requests": 4, "total_tokens": 1200, "actual_cost": 1.25}},
        }, NOW)

        self.assertEqual(quota["plan"], "Claude Team")
        self.assertEqual([row["used_pct"] for row in quota["windows"][:3]], [20.0, 25.0, 30.0])
        self.assertEqual(quota["details"][0]["value"], "$42.50")
        self.assertEqual(quota["details"][2]["value"], "1,200")
        self.assertEqual(quota["details"][2]["secondary"], "$1.25")

    def test_sub2api_fetch_sends_bearer_key_to_normalized_usage_url(self):
        ctx = FakeContext()
        ctx.respond = lambda request: (200, {"isValid": True, "balance": 5})
        with mock.patch.dict(os.environ, {"TOKEI_SUB2API_QUOTA": "1", "SUB2API_API_KEY": "group-key",
                                          "SUB2API_BASE_URL": "https://api.example.com"}):
            quota = sub2api.fetch(ctx)

        request, = ctx.requests
        self.assertIn("/v1/usage?days=30&timezone=", request["url"])
        self.assertEqual(request["headers"]["Authorization"], "Bearer group-key")
        self.assertEqual(request["timeout"], 15)
        self.assertEqual(quota["details"][0]["value"], "$5.00")

    def test_zai_maps_session_weekly_and_mcp_limits(self):
        payload = {"code": 200, "success": True, "data": {"planName": "Pro", "limits": [
            {"type": "TOKENS_LIMIT", "unit": 3, "number": 5, "percentage": 25, "nextResetTime": 1_785_816_000_000},
            {"type": "TOKENS_LIMIT", "unit": 6, "number": 1, "percentage": 9, "nextResetTime": 1_786_291_200_000},
            {"type": "TIME_LIMIT", "unit": 5, "number": 1, "usage": 1000, "currentValue": 224,
             "remaining": 776, "percentage": 22,
             "usageDetails": [{"modelCode": "search-prime", "usage": 210}]},
        ]}}
        quota = zai.normalize(payload, NOW, region="global")

        self.assertEqual(quota["plan"], "Pro")
        self.assertEqual([row["used_pct"] for row in quota["windows"]], [25.0, 9.0, 22.4])
        self.assertEqual(quota["windows"][0]["window_minutes"], 300)
        self.assertEqual(quota["windows"][1]["window_minutes"], 10080)
        self.assertEqual(quota["windows"][2]["title"], "MCP")
        self.assertEqual(quota["details"][-1]["value"], "210")

    def test_zai_team_url_replaces_existing_type_parameter(self):
        # 旧脚本的接口地址可以带查询参数，团队范围要把已有的 type 换成 2；
        # 新采集器的地址由官方域名拼出来、不带查询参数，团队范围固定加 type=2，个人范围不带。
        self.assertEqual(zai.quota_url("https://api.z.ai", "team"),
                         "https://api.z.ai/api/monitor/usage/quota/limit?type=2")
        self.assertEqual(zai.quota_url("https://api.z.ai", "personal"),
                         "https://api.z.ai/api/monitor/usage/quota/limit")
        usage_url = zai.model_usage_url("https://api.z.ai", "team", datetime(2026, 12, 15, 12, 0))
        self.assertTrue(usage_url.startswith("https://api.z.ai/api/monitor/usage/model-usage?"))
        self.assertIn("type=3", usage_url)
        self.assertNotIn("type=", zai.model_usage_url("https://api.z.ai", "personal", datetime(2026, 12, 15, 12, 0)))

    def test_zai_team_fetch_sends_scope_headers_and_type(self):
        ctx = FakeContext()

        def respond(request):
            url = request["url"]
            self.assertEqual(request["headers"]["Authorization"], "Bearer zai-key")
            self.assertEqual(request["headers"]["Bigmodel-Organization"], "org")
            self.assertEqual(request["headers"]["Bigmodel-Project"], "project")
            if "/api/monitor/usage/model-usage?" in url:
                self.assertIn("type=3", url)
                return 200, {"code": 200, "success": True, "data": {"x_time": [], "modelDataList": []}}
            self.assertTrue(url.endswith("/api/monitor/usage/quota/limit?type=2"), url)
            return 200, {"code": 200, "success": True, "data": {"limits": [
                {"type": "TOKENS_LIMIT", "unit": 3, "number": 5, "percentage": 25}]}}

        ctx.respond = respond
        with mock.patch.dict(os.environ, {"TOKEI_ZAI_QUOTA": "1", "Z_AI_API_KEY": "zai-key",
                                          "Z_AI_REGION": "global", "Z_AI_USAGE_SCOPE": "team",
                                          "Z_AI_ORGANIZATION": "org", "Z_AI_PROJECT": "project"}):
            quota = zai.fetch(ctx)

        self.assertEqual(quota["windows"][0]["used_pct"], 25.0)
        self.assertEqual(len(ctx.requests), 2)
        self.assertEqual(quota["usage"]["ranges"]["month"]["tokens"], 0)

    def test_zai_model_usage_maps_daily_ranges_and_models(self):
        today = datetime(2026, 12, 15, 8, 0)
        yesterday = today - timedelta(days=1)
        payload = {"code": 200, "success": True, "data": {
            "x_time": [today.strftime("%Y-%m-%d %H:%M"), yesterday.strftime("%Y-%m-%d %H:%M")],
            "modelDataList": [{"modelName": "glm-5.3", "tokensUsage": [100, 50]},
                              {"modelName": "glm-4.7", "tokensUsage": [20, None]}],
        }}

        usage = zai.model_usage(payload, Ranges(datetime(2026, 12, 15, 12, 0)))

        self.assertEqual(usage["ranges"]["today"]["tokens"], 120)
        self.assertEqual(usage["ranges"]["yesterday"]["tokens"], 50)
        self.assertEqual(usage["ranges"]["all"]["tokens"], 170)
        self.assertEqual(usage["ranges"]["year"]["coverage"], "近30天")
        self.assertEqual(usage["ranges"]["today"]["models"][0], {
            "name": "Glm 5.3", "tokens": 100, "in": 0, "out": 0, "cr": 0, "cw": 0, "reason": 0, "cost": 0.0})


PS_IDE = ("{pid} /Applications/Antigravity.app/Contents/Resources/language_server_macos_arm "
          "--csrf_token {token} --app_data_dir antigravity")
SUMMARY_PATH = "RetrieveUserQuotaSummary"
STATUS_PATH = "GetUserStatus"


class AntigravityTests(QuotaTestCase):
    def agy_ctx(self, process=None, summary=None, now=NOW):
        """本机有一个带口令的桌面版语言服务在监听 64123；额度摘要请求按 summary 应答。"""
        ctx = FakeContext(now)
        process = process or PS_IDE.format(pid=123, token="local-token")

        def run_result(argv):
            if argv[0] == "/bin/ps":
                return Completed(0, process.encode("utf-8"))
            return Completed(1, b"")

        def respond(request):
            if request["url"].endswith(SUMMARY_PATH):
                return 200, summary
            return 200, {}

        ctx.run_result = run_result
        ctx.respond = respond
        patcher = mock.patch.object(antigravity, "listening_ports", return_value=[64123])
        patcher.start()
        self.addCleanup(patcher.stop)
        return ctx

    def rows(self, groups):
        return antigravity.summary_quota({"groups": groups}, NOW)["windows"]

    def test_antigravity_parses_process_and_quota_summary(self):
        output = ("123 /Applications/Antigravity.app/Contents/Resources/language_server_macos_arm "
                  "--csrf_token language-token --app_data_dir antigravity "
                  "--extension_server_port 64123 --extension_server_csrf_token extension-token")
        processes = antigravity.parse_processes(output)
        self.assertEqual(processes[0]["pid"], 123)
        self.assertEqual(processes[0]["csrf_token"], "language-token")
        self.assertEqual(processes[0]["extension_port"], 64123)
        self.assertEqual(processes[0]["mode"], "ide")

        quota = antigravity.summary_quota({"response": {"groups": [
            {"displayName": "Gemini Models", "buckets": [
                {"bucketId": "gemini-weekly", "displayName": "Weekly Limit",
                 "remaining": {"remainingFraction": 0.82}, "resetTime": "2026-09-01T00:00:00Z"},
                {"bucketId": "gemini-5h", "displayName": "Five Hour Limit",
                 "remaining": {"case": "remainingFraction", "value": 0.91}}]},
            {"displayName": "Claude and GPT models", "buckets": [
                {"bucketId": "3p-weekly", "displayName": "Weekly Limit", "remaining": {"remainingFraction": 0.64}},
                {"bucketId": "3p-5h", "displayName": "Five Hour Limit", "remaining": {"remainingFraction": 0.73}}]},
        ]}}, NOW)

        self.assertEqual([row["title"] for row in quota["windows"]],
                         ["Gemini 5h", "Gemini 周", "Claude/GPT 5h", "Claude/GPT 周"])
        self.assertEqual([row["used_pct"] for row in quota["windows"]], [9.0, 18.0, 27.0, 36.0])
        self.assertEqual(quota["windows"][0]["window_minutes"], 300)
        self.assertEqual(quota["windows"][1]["window_minutes"], 10080)
        self.assertEqual([row["cadence"] for row in quota["windows"]], ["5h", "week", "5h", "week"])
        self.assertEqual([row["group"] for row in quota["windows"]], ["gemini", "gemini", "3p", "3p"])

    def test_antigravity_flat_quota_summary_matches_live_response(self):
        quota = antigravity.summary_quota({"response": {"groups": [
            {"displayName": "Gemini Models", "buckets": [
                {"bucketId": "gemini-weekly", "remainingFraction": 0.9921567,
                 "description": "You have used some of your weekly limit.", "resetTime": "2026-09-27T00:57:44Z"},
                {"bucketId": "gemini-5h", "remainingFraction": 0.9899,
                 "description": "You have used some of your 5-hour limit."}]},
            {"displayName": "Claude and GPT models", "buckets": [
                {"bucketId": "3p-weekly", "remainingFraction": 1},
                {"bucketId": "3p-5h", "remainingFraction": 1}]},
        ]}}, NOW)

        rows = quota["windows"]
        self.assertEqual([row["used_pct"] for row in rows], [1.01, 0.78433, 0.0, 0.0])
        self.assertTrue(all(row["usage_known"] for row in rows))
        self.assertTrue(all(row["detail"] is None for row in rows))
        self.assertIsNotNone(rows[1]["reset"])

    def test_antigravity_remaining_distinguishes_zero_full_and_unknown(self):
        for fields, used in [
            ({"remainingFraction": 0}, 100.0),
            ({"remainingFraction": 1}, 0.0),
            ({"remainingFraction": 0, "remaining": {"remainingFraction": 1}}, 100.0),
            ({"remaining": {"remainingFraction": 0}}, 100.0),
            ({"remaining": {"case": "remainingFraction", "value": 1}}, 0.0),
            ({}, None),
            ({"remainingFraction": None}, None),
            ({"remainingFraction": "invalid"}, None),
        ]:
            with self.subTest(fields=fields):
                row = self.rows([{"displayName": "Gemini Models", "buckets": [
                    {"bucketId": "gemini-5h", "description": "Quota status", **fields}]}])[0]
                self.assertEqual(row["id"], "antigravity-gemini-5h")
                self.assertEqual(row["used_pct"], used)
                self.assertEqual(row["usage_known"], used is not None)
                self.assertEqual(row["detail"], "暂时无法读取" if used is None else None)

    def test_antigravity_refreshes_quota_cached_by_old_parser(self):
        # 缓存指纹里带着解析版本：旧版本存下的“读不出”缓存不会被新版本拿来用，要重新问一次。
        summary = {"groups": [{"displayName": "Gemini Models", "buckets": [
            {"bucketId": "gemini-5h", "remainingFraction": 1}]}]}
        ctx = self.agy_ctx(summary=summary)
        old_marker = common.marker("antigravity", "quota-summary-v4", "")
        common.save_quota("antigravity", old_marker, {
            "available": True, "windows": [{"id": "antigravity-gemini-5h", "usage_known": False,
                                            "used_pct": None}]}, NOW)
        quota = antigravity.fetch(ctx)
        self.assertEqual(quota["windows"][0]["used_pct"], 0.0)
        self.assertTrue(quota["windows"][0]["usage_known"])
        self.assertEqual(len(ctx.requests), 2)
        self.assertEqual(antigravity.fetch(ctx), quota)
        self.assertEqual(len(ctx.requests), 2)

    def test_antigravity_only_keeps_four_official_shared_windows(self):
        rows = self.rows([
            {"displayName": "Gemini Models", "buckets": [
                {"bucketId": "opaque-id", "window": "weekly", "remainingFraction": 1},
                {"bucketId": "gemini-weekly-duplicate", "remainingFraction": 0.2},
                {"bucketId": "gemini-daily", "remainingFraction": 0.5},
                {"bucketId": "gemini-5h", "remainingFraction": 0.9}]},
            {"displayName": "Other Models", "buckets": [{"bucketId": "other-weekly", "remainingFraction": 0.4}]},
        ])
        self.assertEqual([row["title"] for row in rows], ["Gemini 5h", "Gemini 周", "Claude/GPT 5h", "Claude/GPT 周"])
        self.assertEqual([row["used_pct"] for row in rows], [10.0, 0.0, None, None])
        self.assertFalse(rows[2]["usage_known"])

    def test_antigravity_argon_weekly_is_separate_from_shared_gemini(self):
        rows = self.rows([
            {"displayName": "Gemini 4 Argon", "buckets": [
                {"bucketId": "gemini-argon-wtu-weekly", "window": "weekly", "remainingFraction": 0,
                 "resetTime": "2027-01-15T00:00:00Z"}]},
            {"displayName": "Gemini Models", "buckets": [
                {"bucketId": "gemini-weekly", "remainingFraction": 0.9},
                {"bucketId": "gemini-5h", "remainingFraction": 0.8}]},
        ])
        self.assertEqual(len(rows), 5)
        self.assertEqual([row["used_pct"] for row in rows[:2]], [20.0, 10.0])
        self.assertEqual(rows[-1]["id"], "antigravity-gemini-argon-weekly")
        self.assertEqual(rows[-1]["title"], "Gemini 4 Argon 周")
        self.assertEqual(rows[-1]["used_pct"], 100.0)
        self.assertTrue(rows[-1]["usage_known"])
        self.assertEqual(rows[-1]["window_minutes"], 10080)
        self.assertEqual((rows[-1]["cadence"], rows[-1]["group"]), ("week", "gemini"))
        self.assertIsNotNone(rows[-1]["reset"])

    def test_antigravity_argon_exhaustion_does_not_slow_other_model_queries(self):
        quota = antigravity.summary_quota({"groups": [
            {"displayName": "Gemini Models", "buckets": [
                {"bucketId": "gemini-weekly", "remainingFraction": 0.9},
                {"bucketId": "gemini-5h", "remainingFraction": 0.8}]},
            {"displayName": "Gemini 4 Argon", "buckets": [
                {"bucketId": "gemini-argon-wtu-weekly", "window": "weekly", "remainingFraction": 0,
                 "resetTime": NOW + 86400}]},
        ]}, NOW)
        common.save_quota("antigravity", "argon-fixture", quota, NOW - 500)
        self.assertIsNone(common.cached_quota("antigravity", "argon-fixture", 60, NOW))
        self.assertIsNone(common.latest_cached_quota("antigravity", 60, NOW))

    def test_antigravity_argon_preserves_unknown_full_and_disabled_states(self):
        for fields, expected in [
            ({"remainingFraction": 1}, 0.0),
            ({"remaining": {"remainingFraction": 0.25}}, 75.0),
            ({}, None),
            ({"remainingFraction": "invalid"}, None),
        ]:
            with self.subTest(fields=fields):
                rows = self.rows([{"displayName": "Gemini 4 Argon", "buckets": [
                    {"bucketId": "gemini-argon-wtu-weekly", **fields}]}])
                row = rows[-1]
                self.assertEqual(row["used_pct"], expected)
                self.assertEqual(row["usage_known"], expected is not None)
                self.assertEqual(row["scope"], "model")
                self.assertTrue(all(r["used_pct"] is None for r in rows[:4]))
        rows = self.rows([
            {"displayName": "Gemini Models", "buckets": [{"bucketId": "gemini-weekly", "remainingFraction": 1}]},
            {"displayName": "Gemini 4 Argon", "buckets": [
                {"bucketId": "gemini-argon-wtu-weekly", "disabled": True, "remainingFraction": 0}]},
        ])
        self.assertEqual(len(rows), 4)

    def test_antigravity_argon_refreshes_cached_four_window_summary(self):
        summary = {"groups": [{"displayName": "Gemini 4 Argon", "buckets": [
            {"bucketId": "gemini-argon-wtu-weekly", "window": "weekly", "remainingFraction": 1}]}]}
        ctx = self.agy_ctx(summary=summary)
        old_marker = common.marker("antigravity", "quota-summary-v3", "")
        common.save_quota("antigravity", old_marker, {
            "available": True, "windows": [{"id": "antigravity-gemini-weekly"}]}, NOW)
        quota = antigravity.fetch(ctx)
        self.assertEqual(quota["windows"][-1]["id"], "antigravity-gemini-argon-weekly")
        self.assertEqual(quota["windows"][-1]["used_pct"], 0.0)
        self.assertEqual(len(ctx.requests), 2)

    def test_antigravity_summary_failure_keeps_stale_groups_not_model_rows(self):
        summary = {"groups": [{"displayName": "Gemini Models", "buckets": [
            {"bucketId": "gemini-weekly", "remainingFraction": 1, "resetTime": NOW + 5 * 86400},
            {"bucketId": "gemini-5h", "remainingFraction": 0.98, "resetTime": NOW + 3 * 3600}]}]}
        ctx = self.agy_ctx(summary=summary)
        fresh = antigravity.fetch(ctx)
        self.assertFalse(fresh["stale"])
        self.assertEqual(len(fresh["windows"]), 4)

        ctx.t = NOW + 3000   # 超过直连缓存的 300 秒，也超过空闲 2400 秒的过期线
        ctx.respond = lambda request: TimeoutError("timed out")
        ctx.requests.clear()
        stale = antigravity.fetch(ctx)
        self.assertTrue(stale["stale"])
        self.assertEqual(stale["source"], "cache")
        self.assertEqual([(w["id"], w["used_pct"], w["reset"]) for w in stale["windows"]],
                         [(w["id"], w["used_pct"], w["reset"]) for w in fresh["windows"]])
        self.assertEqual(len(stale["windows"]), 4)
        self.assertTrue(ctx.requests)
        self.assertTrue(all(request["url"].endswith(SUMMARY_PATH) for request in ctx.requests))
        # 桌面版语言服务可直连，不会再去起 agy（FakeSystem.spawn 会直接报错）
        self.assertFalse([c for c in ctx.commands if "usage" in " ".join(c["argv"])])

        self.cache_file.unlink()
        (self.state / antigravity.TABLE_FILE).unlink()
        ctx.requests.clear()
        with self.assertRaises(TimeoutError):
            antigravity.fetch(ctx)
        self.assertTrue(ctx.requests)

    def test_antigravity_user_status_only_supplies_account_identity(self):
        identity = antigravity.identity({"userStatus": {
            "email": "test@example.com", "userTier": {"name": "Google AI Pro"},
            "cascadeModelConfigData": {"clientModelConfigs": [
                {"label": "Gemini Pro", "quotaInfo": {"remainingFraction": 1}}]},
        }})
        self.assertEqual(identity, {"plan": "Google AI Pro", "account": "test@example.com"})

    def test_antigravity_scan_skips_ps_after_an_empty_result(self):
        ctx = FakeContext()
        ctx.run_result = lambda argv: Completed(0, b"")

        def scans():
            return len([c for c in ctx.commands if c["argv"][0] == "/bin/ps"])

        self.assertEqual(antigravity.running_processes(ctx, 1000, None), [])
        self.assertEqual(scans(), 1)

        self.assertEqual(antigravity.running_processes(ctx, 1080, None), [])
        self.assertEqual(scans(), 1)

        antigravity.running_processes(ctx, 1000 + antigravity.SCAN_MISS_TTL, None)
        self.assertEqual(scans(), 2)

        antigravity.running_processes(ctx, 500, None)
        self.assertEqual(scans(), 3)

    def test_antigravity_scan_cache_never_hides_a_running_process(self):
        ctx = FakeContext()
        output = PS_IDE.format(pid=321, token="language-token")
        ctx.run_result = lambda argv: Completed(0, output.encode("utf-8"))
        scan_cache = self.state / antigravity.SCAN_FILE
        self.state.mkdir(parents=True, exist_ok=True)
        scan_cache.write_text(json.dumps({"empty_at": 900}), encoding="utf-8")

        processes = antigravity.running_processes(ctx, 2000, None)
        self.assertEqual([item["pid"] for item in processes], [321])
        self.assertFalse(scan_cache.exists())

        antigravity.running_processes(ctx, 2001, None)
        self.assertEqual(len(ctx.commands), 2)
        self.assertEqual(ctx.commands[-1]["argv"], ["/bin/ps", "-ax", "-o", "pid=,command="])

    def test_antigravity_request_is_loopback_only_and_sends_csrf(self):
        ctx = FakeContext()
        ctx.respond = lambda request: (200, {})
        antigravity._post(ctx, ("https", 64123, "csrf-token", True),
                          "/exa.language_server_pb.LanguageServerService/GetUserStatus", {"metadata": {}}, 1.0)

        request, = ctx.requests
        self.assertEqual(request["url"],
                         "https://127.0.0.1:64123/exa.language_server_pb.LanguageServerService/GetUserStatus")
        self.assertEqual(request["headers"]["X-Codeium-Csrf-Token"], "csrf-token")
        self.assertEqual(request["headers"]["Connect-Protocol-Version"], "1")
        self.assertTrue(request["insecure"])

    def test_antigravity_endpoints_dual_protocol_and_csrf(self):
        ctx = FakeContext()
        process = {"pid": 999, "csrf_token": "token-xyz", "ls_port": 63041, "ports": [63040, 63041]}
        endpoints = antigravity.endpoints(ctx, process, 1.0)
        self.assertIn(("http", 63040, "token-xyz", True), endpoints)
        self.assertIn(("https", 63040, "token-xyz", True), endpoints)
        self.assertIn(("http", 63041, "token-xyz", True), endpoints)
        self.assertIn(("https", 63041, "token-xyz", True), endpoints)

        endpoints = antigravity.endpoints(ctx, {"pid": 999, "csrf_token": "", "ports": [63040]}, 1.0)
        self.assertIn(("http", 63040, "", False), endpoints)
        self.assertIn(("https", 63040, "", False), endpoints)

    def test_antigravity_daemon_file_supplies_token_and_ports(self):
        daemon = self.root / ".gemini" / "antigravity" / "daemon"
        daemon.mkdir(parents=True)
        (daemon / "ls_fixture.json").write_text(json.dumps({
            "pid": 4321, "httpsPort": 63041, "httpPort": 63042, "csrfToken": "daemon-token"}), encoding="utf-8")
        ctx = FakeContext()
        ctx.antigravity_system = mock.Mock(pid_alive=lambda pid: True)
        with mock.patch.object(antigravity, "listening_ports", return_value=[63041, 63042]):
            entries = antigravity.daemon_credentials(ctx)
            processes = antigravity._add_daemons(ctx, [], entries, None)
            endpoints = antigravity.endpoints(ctx, processes[0], 1.0)

        self.assertEqual(entries[0]["token"], "daemon-token")
        self.assertEqual(processes[0]["pid"], 4321)
        self.assertEqual(processes[0]["csrf_token"], "daemon-token")
        self.assertIn(("https", 63041, "daemon-token", True), endpoints)
        self.assertIn(("http", 63042, "daemon-token", True), endpoints)

    def test_antigravity_daemon_file_with_dead_pid_is_ignored(self):
        daemon = self.root / ".gemini" / "antigravity" / "daemon"
        daemon.mkdir(parents=True)
        (daemon / "ls_fixture.json").write_text(json.dumps({
            "pid": 4321, "httpsPort": 63041, "csrfToken": "daemon-token"}), encoding="utf-8")
        ctx = FakeContext()   # FakeSystem：谁都不活着
        entries = antigravity.daemon_credentials(ctx)
        processes = antigravity._add_daemons(ctx, [], entries, None)

        self.assertEqual(entries, [])
        self.assertEqual(processes, [])

    def test_antigravity_endpoints_ignore_dead_ls_port(self):
        ctx = FakeContext()
        process = {"pid": 9, "csrf_token": "token", "ls_port": 54570, "ports": [51213], "daemon_ports": []}
        endpoints = antigravity.endpoints(ctx, process, 1.0)
        self.assertEqual({port for _scheme, port, _csrf, _required in endpoints}, {51213})
        self.assertIn(("https", 51213, "token", True), endpoints)

        # 旧版从环境变量里拿的 LS 地址（ls_port）不再使用：没有监听表就没有端点。
        unknown = {"pid": 9, "csrf_token": "token", "ls_port": 54570, "ports": []}
        self.assertEqual(antigravity.endpoints(ctx, unknown, 1.0), [])

    def test_antigravity_fetch_surfaces_csrf_rejection_without_writing_tokens(self):
        ctx = self.agy_ctx(process=PS_IDE.format(pid=777, token="bad-token"))
        answers = iter([OSError("SSL record layer failure"), (401, {})])
        ctx.respond = lambda request: next(answers)
        with self.assertRaises(RuntimeError) as raised:
            antigravity.fetch(ctx)
        self.assertEqual([(r["url"].split(":")[0]) for r in ctx.requests], ["http", "https"])
        written = [path for path in self.root.rglob("*") if path.is_file()]
        self.assertFalse((self.state / "antigravity_credentials.json").exists())
        for path in written:
            self.assertNotIn("bad-token", path.read_text(encoding="utf-8", errors="replace"))
        self.assertIn("HTTP 401", str(raised.exception))

    def test_antigravity_fetch_fallback_on_http_or_ssl_error(self):
        summary = {"groups": [{"displayName": "Gemini Models", "buckets": [
            {"bucketId": "gemini-5h", "remainingFraction": 0.8}]}]}
        ctx = self.agy_ctx(process=PS_IDE.format(pid=888, token="valid-token"))
        answers = iter([(400, {}), (200, summary), (200, {})])
        ctx.respond = lambda request: next(answers)
        # 第一次请求 (http) 报 400，第二次请求 (https) 成功
        quota = antigravity.fetch(ctx)
        self.assertTrue(quota["available"])
        self.assertEqual(quota["windows"][0]["used_pct"], 20.0)
        self.assertEqual(len(ctx.requests), 3)
        self.assertEqual([r["url"].split(":")[0] for r in ctx.requests], ["http", "https", "https"])

    def test_antigravity_probe_processes_are_told_apart_by_exact_arguments(self):
        # 自己起的 /usage 探测和用户自己的 agy -p 要分得清：只有参数正好是 -p /usage --output-format json 才算探测
        rows = antigravity.parse_processes("7 /x/agy -p /usage --output-format json\n8 /x/agy -p hello\n")
        self.assertEqual([row["probe"] for row in rows], [True, False])
        self.assertEqual(antigravity_probe.PROBE_ARGS, ("-p", "/usage", "--output-format", "json"))


if __name__ == "__main__":
    unittest.main()
