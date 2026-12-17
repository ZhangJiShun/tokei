"""Antigravity（agy）额度：进程识别、直连策略、/usage 探测、读数合并与输出。

直接测新采集器 collector/quotas/antigravity.py 和 antigravity_probe.py。
所有涉及 agy 的行为都用临时目录里的假 agy shell 脚本、假上下文和假的进程查询：
不碰真实 agy、不碰真实 ~/.tokei 和 HOME、不联真实网络。
"""
import json
import os
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from collector.commands import quota_detail  # noqa: E402
from collector.core import price_data  # noqa: E402
from collector.quotas import TOTAL_TIMEOUT, antigravity, antigravity_probe as probe, common  # noqa: E402
from collector.quotas.context import Completed, Context  # noqa: E402


SAMPLE = {
    "status": "SUCCESS",
    "command": {"name": "usage", "data": {"groups": [
        {"name": "Gemini Models", "buckets": [
            {"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.94,
             "reset_time": "2026-11-30T04:53:53Z"},
            {"id": "gemini-5h", "window": "5h", "remaining_fraction": 0.75,
             "reset_time": "2026-11-23T09:53:53Z"}]},
        {"name": "Claude and GPT models", "buckets": [
            {"id": "3p-weekly", "window": "weekly", "remaining_fraction": 1,
             "reset_time": "2026-11-30T05:00:07Z"},
            {"id": "3p-5h", "window": "5h", "remaining_fraction": 1,
             "reset_time": "2026-11-23T10:00:07Z"}]}]}},
}

NOW = 1_800_000_000
HOUR = 3600
WEEK = 7 * 86400


def summary(**windows):
    """{"gemini_5h": (remaining, reset)} → RetrieveUserQuotaSummary 形状。"""
    groups = {"Gemini Models": [], "Claude and GPT models": []}
    for key, (remaining, reset) in windows.items():
        bucket_id = key.replace("_", "-")
        group = "Claude and GPT models" if bucket_id.startswith("3p") else "Gemini Models"
        groups[group].append({"bucketId": bucket_id, "remainingFraction": remaining,
                              "resetTime": reset})
    return {"groups": [{"displayName": name, "buckets": buckets}
                       for name, buckets in groups.items() if buckets]}


class FakeSystem:
    """Antigravity 的进程查询换成假的：只回答“这个 pid 活不活”，别的一律不做。"""

    def __init__(self, alive=()):
        self.alive = set(alive)

    def pid_alive(self, pid):
        return pid in self.alive

    def group_alive(self, pgid):
        return False

    def realpath(self, path):
        return path

    def kill_group(self, pgid, proc=None):
        raise AssertionError("tests must not kill a process group")

    def spawn(self, *args, **kwargs):
        raise AssertionError("tests must not start agy")


class FakeContext(Context):
    """时间可调（self.t）；ps / lsof 之类的命令按 run_fn 应答，没给 run_fn 时才真跑（只用于自己起的假 agy）。"""

    def __init__(self, env=None, system=None, run_fn=None):
        super().__init__(env=dict(env or {}))
        self.t = NOW
        self.run_fn = run_fn
        self.commands = []
        if system is not None:
            self.antigravity_system = system

    def now(self):
        return self.t

    def run(self, argv, *, timeout, input=None, env=None, cwd=None, max_output=None):
        self.commands.append(list(argv))
        if self.run_fn is None:
            return super().run(argv, timeout=timeout, input=input, env=env, cwd=cwd, max_output=max_output)
        return self.run_fn(list(argv))

    def request(self, *args, **kwargs):
        raise AssertionError("tests must not touch the network")


class AgyTestBase(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(os.path.realpath(self._tmp.name))
        self.home = self.root / "home"
        self.tokei = self.root / ".tokei"
        self.home.mkdir()
        patcher = mock.patch.dict(os.environ, {"HOME": str(self.home), "TOKEI_HOME": str(self.tokei)},
                                  clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.log = self.root / "agy.log"
        self.sample = self.root / "sample.json"
        self.sample.write_text(json.dumps(SAMPLE), encoding="utf-8")

    def ctx(self, **kwargs):
        def refuse(argv):
            raise AssertionError(f"unexpected command: {argv}")

        kwargs.setdefault("system", FakeSystem())
        kwargs.setdefault("run_fn", refuse)
        return FakeContext(**kwargs)

    def agy_ctx(self, fake):
        """用假 agy 脚本、真实的起进程（System）；PATH 只留系统基本目录。"""
        return FakeContext(env={"TOKEI_AGY_BIN": fake, "PATH": "/usr/bin:/bin"})

    def fake_agy(self, body, version="agy 1.5.15"):
        bin_dir = self.root / "fakebin"
        bin_dir.mkdir(exist_ok=True)
        path = bin_dir / "agy"
        path.write_text(f"""#!/bin/sh
LOG="{self.log}"
if [ "$1" = "--version" ]; then echo v >> "$LOG.version"; echo "{version}"; exit 0; fi
echo "run $*" >> "$LOG"
{body}
""", encoding="utf-8")
        path.chmod(0o755)
        return str(path)

    def runs(self):
        return self.log.read_text().splitlines() if self.log.exists() else []

    def version_runs(self):
        path = Path(str(self.log) + ".version")
        return len(path.read_text().splitlines()) if path.exists() else 0

    def state(self):
        return json.loads(Path(common.state_path(probe.STATE_FILE)).read_text())

    def run_usage(self, fake, now=NOW):
        return probe.run_usage(self.agy_ctx(fake), now, antigravity.readings)


# ---------- A. 进程识别 ----------

class ProcessModeTests(AgyTestBase):
    def test_modes_follow_first_token_basename(self):
        cases = {
            "agy": "cli",
            "/Users/x/.local/bin/agy --dangerously-skip-permissions": "cli",
            "agy -p hello": "print",
            "agy -p /usage --output-format json": "print",
            "agy acp --gemini-dir /tmp/t3/abc": "acp",
            '"C:\\Program Files\\Agy\\agy.exe" acp': "acp",
            "/bin/zsh -c agy -p hi": None,
            "zsh -c cd /tmp && agy -p /usage --output-format json": None,
            "/usr/bin/python3 /opt/tools/agy -p x": None,
            "node /usr/lib/agy-wrapper.js": None,
            "/Users/x/bin/agy-helper -p": None,
            ("/Applications/Antigravity.app/Contents/Resources/language_server_macos_arm "
             "--csrf_token t --app_data_dir antigravity"): "ide",
        }
        for command, mode in cases.items():
            with self.subTest(command=command):
                self.assertEqual(antigravity.process_mode(command), mode)

    def test_process_infos_carry_mode_probe_flag_and_gemini_dir(self):
        output = "\n".join([
            "11 agy --dangerously-skip-permissions",
            "12 agy -p summarize this",
            "13 /Users/x/.local/bin/agy -p /usage --output-format json",
            "14 agy acp --gemini-dir /Users/x/.t3/userdata/providers/antigravity/h1",
            "15 /bin/zsh -c agy -p hello",
            "16 /Applications/Antigravity.app/Contents/Resources/language_server_macos_arm --app_data_dir antigravity --read_host_bridge_token_from_stdin",
            '17 agy acp --gemini-dir "/Users/x/My Docs/antigravity dir"',
        ])
        infos = {row["pid"]: row for row in antigravity.parse_processes(output)}
        self.assertEqual(sorted(infos), [11, 12, 13, 14, 16, 17], "zsh 包装不算；无 csrf 的新版 IDE 保留在列表里")
        self.assertEqual([infos[pid]["mode"] for pid in (11, 12, 13, 14, 16, 17)],
                         ["cli", "print", "print", "acp", "ide", "acp"])
        self.assertFalse(infos[12]["probe"])
        self.assertTrue(infos[13]["probe"], "我们自己的 /usage 探测进程要能认出来")
        self.assertEqual(infos[14]["gemini_dir"], "/Users/x/.t3/userdata/providers/antigravity/h1")
        self.assertEqual(infos[14]["csrf_token"], "")
        self.assertEqual(infos[16]["csrf_token"], "")
        self.assertEqual(infos[17]["gemini_dir"], "/Users/x/My Docs/antigravity dir")

    def test_gemini_dir_is_learned_and_persisted(self):
        gemini_dir = self.root / "t3" / "hash1"
        nested = gemini_dir / "antigravity-acp" / "conversations"
        nested.mkdir(parents=True)
        # 固定目录（在临时 HOME 下）：已存在的、没建出来但形如 */conversations 的、t3 里匹配 * 的
        existing = self.home / ".gemini" / "antigravity" / "conversations"
        existing.mkdir(parents=True)
        missing = self.home / ".gemini" / "antigravity-cli" / "conversations"
        globbed = (self.home / ".t3" / "userdata" / "providers" / "antigravity" / "h9"
                   / "antigravity-acp" / "conversations")
        globbed.mkdir(parents=True)
        Path(common.state_path(antigravity.DIRS_FILE)).parent.mkdir(parents=True, exist_ok=True)
        Path(common.state_path(antigravity.DIRS_FILE)).write_text(json.dumps(
            {"dirs": ["/gone/not-a-conversation-dir", "relative/conversations"], "updated": 1}))
        processes = [{"pid": 1, "mode": "acp", "gemini_dir": str(gemini_dir)},
                     {"pid": 2, "mode": "cli", "gemini_dir": None}]
        dirs = antigravity.remember_dirs(processes, NOW)
        saved = json.loads(Path(common.state_path(antigravity.DIRS_FILE)).read_text())
        self.assertEqual(saved["updated"], NOW)
        self.assertEqual(saved["dirs"], dirs)
        self.assertIn(str(gemini_dir / "conversations"), dirs)
        self.assertIn(str(nested), dirs)
        self.assertIn(str(existing), dirs)
        self.assertIn(str(globbed), dirs)
        self.assertIn(str(missing), dirs, "符合 */conversations 形态的固定目录也记")
        self.assertNotIn("/gone/not-a-conversation-dir", dirs)
        self.assertNotIn("relative/conversations", dirs)
        self.assertTrue(all(os.path.isabs(path) for path in dirs))
        # 没变化不重写
        antigravity.remember_dirs(processes, NOW + 100)
        self.assertEqual(json.loads(Path(common.state_path(antigravity.DIRS_FILE)).read_text())["updated"], NOW)
        # 下一轮用量扫描和菜单栏读同一份：学到的目录并入会话目录；环境变量指的目录也并入
        extra = str(self.root / "elsewhere" / "conversations")
        ctx = self.ctx(env={"TOKEI_ANTIGRAVITY_DIR": extra})
        self.assertIn(str(nested), antigravity.conversation_dirs(ctx))
        self.assertIn(extra, antigravity.conversation_dirs(ctx))
        self.assertEqual(antigravity.learned_dirs(), dirs)


# ---------- B/C. 直连策略、凭据 ----------

class DirectPolicyTests(AgyTestBase):
    def test_only_acp_ide_with_credentials_are_contacted(self):
        processes = [
            {"pid": 1, "mode": "cli", "csrf_token": ""},
            {"pid": 2, "mode": "print", "csrf_token": ""},
            {"pid": 3, "mode": "acp", "csrf_token": ""},
            {"pid": 4, "mode": "ide", "csrf_token": "tok"},
            {"pid": 5, "mode": "ide", "csrf_token": ""},
            {"pid": 6, "mode": "ide", "csrf_token": "", "daemon_ports": [51000]},
        ]
        contacted = []

        def endpoints(ctx, process, timeout=None):
            contacted.append(process["pid"])
            return [("http", 50000 + process["pid"], "", False)]

        with mock.patch.object(antigravity, "endpoints", side_effect=endpoints), \
                mock.patch.object(antigravity, "_post", side_effect=OSError("refused")):
            quota, *_rest, error = antigravity.direct(
                self.ctx(), processes, None, time.monotonic() + 5, NOW, False)
        self.assertIsNone(quota)
        self.assertEqual(contacted, [3, 4, 6], "无直连凭据/端口的 IDE 不发起直连探测；daemon 文件给了端口的算有")
        self.assertIsInstance(error, OSError)

    def test_tokenless_ide_counts_as_running_for_probe_due(self):
        ide = [{"pid": 16, "mode": "ide", "csrf_token": "", "probe": False}]
        with mock.patch.object(antigravity, "running_processes", return_value=ide), \
                mock.patch.object(antigravity, "_post", side_effect=AssertionError("无凭据 IDE 不许直连")), \
                mock.patch.object(probe, "run_usage",
                                  return_value={"gemini-5h": {"remaining": 0.8, "reset": NOW + HOUR}}) as run:
            quota = antigravity.fetch(self.ctx())
        self.assertEqual(run.call_count, 1)
        self.assertTrue(quota["available"])

    def test_cli_only_machine_never_sends_a_request(self):
        processes = [{"pid": 1, "mode": "cli", "csrf_token": "", "probe": False}]
        with mock.patch.object(antigravity, "running_processes", return_value=processes), \
                mock.patch.object(antigravity, "_post", side_effect=AssertionError("cli 形态不许直连")), \
                mock.patch.object(probe, "run_usage", return_value=None) as run:
            self.assertEqual(antigravity.fetch(self.ctx()), {})
        run.assert_called_once()

    def test_acp_endpoints_send_no_token(self):
        found = antigravity.endpoints(
            self.ctx(), {"pid": 1, "mode": "acp", "csrf_token": "", "ports": [51000]}, 1.0)
        self.assertEqual(found, [("http", 51000, "", False), ("https", 51000, "", False)])

    def test_direct_requests_use_one_second_timeout_and_five_second_budget(self):
        self.assertEqual(antigravity.DIRECT_REQUEST_TIMEOUT, 1.0)
        self.assertEqual(antigravity.DIRECT_BUDGET, 5.0)
        processes = [{"pid": pid, "mode": "ide", "csrf_token": "t"} for pid in range(1, 6)]
        timeouts = []

        def slow(ctx, endpoint, path, body, timeout):
            timeouts.append(timeout)
            time.sleep(0.05)
            raise TimeoutError("timed out")

        with mock.patch.object(antigravity, "endpoints",
                               side_effect=lambda *a, **k: [("http", p, "t", True) for p in range(50000, 50010)]), \
                mock.patch.object(antigravity, "_post", side_effect=slow):
            started = time.monotonic()
            antigravity.direct(self.ctx(), processes, None, time.monotonic() + 0.3, NOW, False)
            elapsed = time.monotonic() - started
        self.assertLess(elapsed, 0.6, "预算用完就停，不把 50 个端点都试一遍")
        self.assertLess(len(timeouts), 50)
        self.assertTrue(all(0 < value <= 1.0 for value in timeouts))

    def test_last_successful_scheme_is_tried_first(self):
        endpoints = [("http", 50000, "t", True), ("https", 50000, "t", True),
                     ("http", 50001, "t", True), ("https", 50001, "t", True)]
        process = {"pid": 9, "mode": "ide", "csrf_token": "t", "probe": False}
        payload = summary(gemini_5h=(0.5, NOW + 2 * HOUR))
        calls = []

        def post(ctx, endpoint, path, body, timeout):
            calls.append(endpoint[0])
            if endpoint[0] == "http":
                raise OSError("ssl mismatch")
            return payload if path.endswith("RetrieveUserQuotaSummary") else {}

        ctx = self.ctx()
        with mock.patch.object(antigravity, "running_processes", return_value=[process]), \
                mock.patch.object(antigravity, "endpoints", side_effect=lambda *a, **k: list(endpoints)), \
                mock.patch.object(antigravity, "_post", side_effect=post):
            antigravity.fetch(ctx)
            self.assertEqual(calls[:2], ["http", "https"], "第一次还没有偏好，按原顺序")
            self.assertEqual(self.state()["last_scheme"], "https")
            calls.clear()
            ctx.t = NOW + antigravity.DIRECT_TTL + 10
            antigravity.fetch(ctx)
        self.assertEqual(calls[0], "https")

    def test_direct_cache_key_survives_agy_restart_with_new_pid(self):
        payload = summary(gemini_5h=(0.5, NOW + 2 * HOUR))
        for pid, expected_requests in ((100, 2), (200, 0)):
            process = {"pid": pid, "mode": "acp", "csrf_token": "", "probe": False}
            ctx = self.ctx()
            ctx.t = NOW + (pid - 100)
            with mock.patch.object(antigravity, "running_processes", return_value=[process]), \
                    mock.patch.object(antigravity, "endpoints", return_value=[("http", pid, "", False)]), \
                    mock.patch.object(antigravity, "_post",
                                      side_effect=[payload, {"userStatus": {"email": "a@example.com"}}]) as post:
                quota = antigravity.fetch(ctx)
            self.assertEqual(post.call_count, expected_requests, f"pid {pid}")
            self.assertEqual(quota["windows"][0]["used_pct"], 50.0)
            self.assertEqual(quota["account"], "a@example.com")
        self.assertEqual(antigravity._direct_marker("a@example.com"), antigravity._direct_marker("a@example.com"))
        self.assertNotEqual(antigravity._direct_marker("a@example.com"), antigravity._direct_marker("b@example.com"))

    def test_exhausted_group_does_not_stretch_direct_cache_past_five_minutes(self):
        # Claude/GPT 周额度用光时，通用缓存会把有效期拉到一小时；Antigravity 在用时读数 10 分钟就算过期，
        # 两者相撞会让面板挂近一小时「读数已过期」，所以直连缓存只认 5 分钟。
        payload = summary(gemini_5h=(0.8, NOW + 2 * HOUR), gemini_weekly=(0.7, NOW + 3 * 86400),
                          **{"3p_weekly": (0.0, NOW + 4 * 86400)})
        process = {"pid": 100, "mode": "acp", "csrf_token": "", "probe": False}
        later = NOW + antigravity.DIRECT_TTL + 10
        ctx = self.ctx()
        with mock.patch.object(antigravity, "running_processes", return_value=[process]), \
                mock.patch.object(antigravity, "endpoints", return_value=[("http", 100, "", False)]), \
                mock.patch.object(probe, "wal_activity",
                                  return_value={"in_use": True, "became_active": False}), \
                mock.patch.object(antigravity, "_post", side_effect=[payload, {}, payload, {}]) as post:
            antigravity.fetch(ctx)
            ctx.t = later
            quota = antigravity.fetch(ctx)
        self.assertEqual(post.call_count, 4, "过了 5 分钟必须重新直连，不能因某组用光就沿用一小时缓存")
        self.assertEqual(quota["updated"], later)
        self.assertFalse(quota["stale"])

    def test_force_refresh_bypasses_direct_cache_and_empty_scan_cache(self):
        payload1 = summary(gemini_5h=(0.9, NOW + 2 * HOUR))
        payload2 = summary(gemini_5h=(0.8, NOW + 2 * HOUR))
        process = {"pid": 100, "mode": "acp", "csrf_token": "", "probe": False}
        ctx = self.ctx()
        with mock.patch.object(antigravity, "running_processes", return_value=[process]) as processes, \
                mock.patch.object(antigravity, "endpoints", return_value=[("http", 100, "", False)]), \
                mock.patch.object(antigravity, "_post", side_effect=[payload1, {}, payload2, {}]):
            first = antigravity.fetch(ctx)
            ctx.t = NOW + 10
            cached = antigravity.fetch(ctx)
            ctx.t = NOW + 11
            ctx.env["TOKEI_FORCE_QUOTA_REFRESH"] = "1"
            forced = antigravity.fetch(ctx)
        self.assertEqual(first["windows"][0]["used_pct"], 10.0)
        self.assertEqual(cached["windows"][0]["used_pct"], 10.0, "10 秒后普通刷新命中 5 分钟缓存")
        self.assertEqual(forced["windows"][0]["used_pct"], 20.0, "强制刷新必须跳过 5 分钟缓存")
        self.assertEqual([call.args[3] for call in processes.call_args_list], [False, False, True])

    def test_forced_scan_ignores_the_empty_scan_cache(self):
        # ps 什么都没找到会记一条“空扫描”，90 秒内不再列进程；强制刷新不能被它挡住。
        listing = {"text": ""}

        def run(argv):
            return Completed(0, listing["text"].encode())

        ctx = self.ctx(run_fn=run)
        self.assertEqual(antigravity.running_processes(ctx, NOW, None), [])
        self.assertEqual(len(ctx.commands), 1)
        listing["text"] = "101 agy acp\n"
        self.assertEqual(antigravity.running_processes(ctx, NOW + 1, None), [])
        self.assertEqual(len(ctx.commands), 1, "空扫描缓存期内不再跑 ps")
        found = antigravity.running_processes(ctx, NOW + 1, None, force=True)
        self.assertEqual([row["pid"] for row in found], [101])
        self.assertEqual(len(ctx.commands), 2)
        # 找到进程后空扫描记录清掉，之后普通刷新照常列进程
        self.assertEqual(len(antigravity.running_processes(ctx, NOW + 2, None)), 1)
        self.assertEqual(len(ctx.commands), 3)
        # 超过 90 秒空扫描缓存自己过期
        listing["text"] = ""
        antigravity.running_processes(ctx, NOW + 3, None)
        listing["text"] = "102 agy acp\n"
        self.assertEqual(antigravity.running_processes(ctx, NOW + 3 + antigravity.SCAN_MISS_TTL, None)[0]["pid"], 102)


class CredentialHygieneTests(AgyTestBase):
    def test_env_scraping_and_credential_cache_are_gone(self):
        for module in (antigravity, probe):
            for name in ("_antigravity_proc_env", "_discover_antigravity_credentials", "proc_env",
                         "ANTIGRAVITY_CREDENTIALS_CACHE", "CREDENTIALS_FILE"):
                self.assertFalse(hasattr(module, name), f"{module.__name__}.{name}")
            source = Path(module.__file__).read_text(encoding="utf-8")
            for needle in ("KERN_PROCARGS2", "/environ", "ANTIGRAVITY_CSRF_TOKEN",
                           "ANTIGRAVITY_LS_ADDRESS", "antigravity_credentials", "(1, 49,", "ctypes"):
                self.assertNotIn(needle, source, f"{module.__name__}: {needle}")

    def test_fetch_reads_no_foreign_environment_and_writes_no_token(self):
        daemon = self.home / ".gemini" / "antigravity" / "daemon"
        daemon.mkdir(parents=True)
        (daemon / "ls_1.json").write_text(json.dumps(
            {"pid": 4321, "httpsPort": 51000, "csrfToken": "daemon-secret-token"}))
        output = ("77 /Applications/Antigravity.app/Contents/Resources/language_server_macos_arm "
                  "--csrf_token cmdline-secret-token --app_data_dir antigravity")
        payload = summary(gemini_weekly=(0.9, NOW + 3 * 86400))
        real_open = open

        def guarded_open(path, *args, **kwargs):
            text = str(path)
            if text.startswith("/proc/") and text.endswith("environ"):
                raise AssertionError("must not read another process's environment")
            return real_open(path, *args, **kwargs)

        def run(argv):
            if argv[0] == "/bin/ps":
                return Completed(0, output.encode())
            return Completed(1, b"")

        ctx = self.ctx(system=FakeSystem(alive=[4321]), run_fn=run)
        with mock.patch.object(antigravity, "listening_ports", return_value=[51000]), \
                mock.patch("ctypes.CDLL", side_effect=AssertionError("no sysctl/procargs")), \
                mock.patch("builtins.open", side_effect=guarded_open), \
                mock.patch.object(antigravity, "_post",
                                  side_effect=lambda c, e, p, b, t: payload if p.endswith("Summary") else {}) as post:
            quota = antigravity.fetch(ctx)
        self.assertTrue(quota["available"])
        tokens = {call.args[1][2] for call in post.call_args_list}
        self.assertTrue(tokens <= {"cmdline-secret-token", "daemon-secret-token"})
        self.assertFalse((self.tokei / "antigravity_credentials.json").exists())
        for path in list(self.tokei.rglob("*")) + list(self.root.glob("*")):
            if path.is_file():
                text = path.read_text(encoding="utf-8", errors="replace")
                self.assertNotIn("secret-token", text, str(path))


# ---------- D. /usage 探测（假 agy） ----------

class UsageProbeTests(AgyTestBase):
    def test_binary_resolution_prefers_override(self):
        fake = self.fake_agy("exit 0")
        self.assertEqual(probe.find_agy(FakeContext(env={"TOKEI_AGY_BIN": fake})), fake)
        self.assertIsNone(probe.find_agy(FakeContext(env={"TOKEI_AGY_BIN": str(self.root / "nope")})))

    def test_success_runs_in_private_sandbox_with_dead_open(self):
        report = self.root / "report.txt"
        fake = self.fake_agy(f"""
{{
  echo "open_path=$(command -v open)"
  open https://example.invalid/login; echo "open_rc=$?"
  echo "xdg_path=$(command -v xdg-open)"
  echo "browser=$BROWSER"
  echo "auto_update=$AGY_CLI_DISABLE_AUTO_UPDATE"
  echo "cwd=$(pwd -P)"
}} > "{report}"
cat "{self.sample}"
""")
        readings = self.run_usage(fake)
        self.assertEqual(set(readings), {"gemini-5h", "gemini-weekly", "3p-5h", "3p-weekly"})
        self.assertAlmostEqual(readings["gemini-5h"]["remaining"], 0.75)
        values = dict(line.split("=", 1) for line in report.read_text().splitlines())
        probe_dir = self.tokei / probe.SANDBOX_DIR
        self.assertEqual(values["open_path"], str(probe_dir / "bin" / "open"))
        self.assertEqual(values["xdg_path"], str(probe_dir / "bin" / "xdg-open"))
        self.assertEqual(values["open_rc"], "1")
        self.assertEqual(values["browser"], "/usr/bin/false")
        self.assertEqual(values["auto_update"], "true")
        self.assertEqual(values["cwd"], str(probe_dir / "work"))
        for path in (probe_dir / "work", probe_dir / "bin", probe_dir / "bin" / "open"):
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o700, str(path))
        self.assertEqual(self.runs(), ["run -p /usage --output-format json"])
        state = self.state()
        self.assertEqual((state["failures"], state["next_allowed"]), (0, 0))
        self.assertIsNone(state["probe"])

    def test_hung_agy_and_its_grandchild_are_killed_at_the_timeout(self):
        child_file = self.root / "grandchild.pid"
        fake = self.fake_agy(f'sleep 30 &\necho $! > "{child_file}"\nsleep 30\n')
        # 为了不让测试跑满 12 秒，超时临时调短；真实常量另在预算测试里检查
        with mock.patch.object(probe, "PROBE_TIMEOUT", 1.5):
            started = time.monotonic()
            self.assertIsNone(self.run_usage(fake))
            elapsed = time.monotonic() - started
        self.assertLess(elapsed, 1.5 + probe.KILL_GRACE + 2)
        self.assertGreaterEqual(elapsed, 1.5 - 0.5)
        grandchild = int(child_file.read_text())
        for _ in range(40):
            try:
                os.kill(grandchild, 0)
            except ProcessLookupError:
                break
            time.sleep(0.05)
        else:
            self.fail("grandchild sleep still alive")
        state = self.state()
        self.assertEqual(state["reason"], "timeout")
        self.assertEqual(state["next_allowed"], NOW + 60)
        self.assertIsNone(state["probe"])

    def test_four_concurrent_callers_run_agy_once(self):
        fake = self.fake_agy(f'sleep 1\ncat "{self.sample}"\n')
        barrier = threading.Barrier(4)
        results = []

        def call():
            barrier.wait()
            results.append(self.run_usage(fake))

        threads = [threading.Thread(target=call) for _ in range(4)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join(20)
        self.assertEqual(len(self.runs()), 1)
        self.assertEqual(sum(1 for result in results if result), 1)
        self.assertEqual(sum(1 for result in results if result is None), 3)

    def test_failures_back_off_60_120_240_480_600_then_clear_on_success(self):
        fake = self.fake_agy('echo "boom" >&2\nexit 1\n')
        now = NOW
        gaps = []
        for _ in range(6):
            self.assertIsNone(self.run_usage(fake, now))
            state = self.state()
            gaps.append(state["next_allowed"] - now)
            # 退避期内不启动 agy
            before = len(self.runs())
            self.run_usage(fake, now + 30)
            self.assertEqual(len(self.runs()), before)
            now = state["next_allowed"]
        self.assertEqual(gaps, [60, 120, 240, 480, 600, 600])
        Path(fake).write_text(Path(fake).read_text().replace(
            'echo "boom" >&2\nexit 1\n', f'cat "{self.sample}"\n'))
        self.assertTrue(self.run_usage(fake, now))
        self.assertEqual((self.state()["failures"], self.state()["next_allowed"]), (0, 0))

    def test_logged_out_pauses_six_hours_without_starting_agy(self):
        fake = self.fake_agy(
            'echo \'{"status":"ERROR","error":"You are not logged in. Please sign in."}\'\nexit 1\n')
        self.assertIsNone(self.run_usage(fake))
        state = self.state()
        self.assertEqual(state["reason"], "logged_out")
        self.assertEqual(state["next_allowed"], NOW + 6 * HOUR)
        runs = len(self.runs())
        versions = self.version_runs()
        for offset in (60, 3600, 6 * HOUR - 1):
            self.assertIsNone(self.run_usage(fake, NOW + offset))
            self.assertFalse(probe.probe_due(
                self.state(), {"in_use": True, "became_active": True}, True, None, NOW + offset))
        self.assertEqual(len(self.runs()), runs)
        self.assertEqual(self.version_runs(), versions, "暂停期间连 --version 都不跑")

    def test_non_success_status_backs_off_normally(self):
        fake = self.fake_agy('echo \'{"status":"ERROR","error":"quota service unavailable"}\'\n')
        self.assertIsNone(self.run_usage(fake))
        state = self.state()
        self.assertEqual(state["reason"], "status:ERROR")
        self.assertEqual(state["next_allowed"], NOW + 60)

    def test_old_agy_is_never_asked_for_usage(self):
        fake = self.fake_agy(f'cat "{self.sample}"\n', version="agy 1.1.10")
        self.assertIsNone(self.run_usage(fake))
        self.assertEqual(self.runs(), [])
        self.assertEqual(self.state()["version_cache"]["version"], [1, 1, 10])
        fake = self.fake_agy(f'cat "{self.sample}"\n', version="agy 1.1.11")
        self.assertTrue(self.run_usage(fake))

    def test_version_is_cached_by_binary_mtime_and_size(self):
        fake = self.fake_agy(f'cat "{self.sample}"\n')
        for offset in (0, 10, 20):
            self.assertTrue(self.run_usage(fake, NOW + offset))
        self.assertEqual(self.version_runs(), 1)
        self.assertEqual(len(self.runs()), 3)
        with open(fake, "a", encoding="utf-8") as handle:
            handle.write("# upgraded\n")
        self.assertTrue(self.run_usage(fake, NOW + 30))
        self.assertEqual(self.version_runs(), 2)

    def test_output_over_one_mib_is_cut_off(self):
        fake = self.fake_agy("head -c 2000000 /dev/zero | tr '\\0' a\n")
        self.assertIsNone(self.run_usage(fake))
        self.assertEqual(self.state()["failures"], 1)

    def test_orphaned_probe_from_a_killed_collector_is_reaped(self):
        fake = self.fake_agy("sleep 30\n")
        orphan = subprocess.Popen([fake, *probe.PROBE_ARGS], start_new_session=True,
                                  stdout=subprocess.DEVNULL)
        unrelated = subprocess.Popen(["sleep", "30"], start_new_session=True)

        def cleanup():
            for proc in (orphan, unrelated):
                if proc.poll() is None:
                    proc.kill()
                proc.wait(3)
        self.addCleanup(cleanup)
        time.sleep(0.2)
        ctx = self.agy_ctx(fake)

        def record(proc, started):
            probe.save_state({"probe": {"pid": proc.pid, "pgid": proc.pid, "started": started}})

        record(orphan, NOW - 5)
        self.assertFalse(probe.reap_orphan(ctx, NOW, antigravity.split_command), "20 秒内可能是别的采集器正在探")
        self.assertIsNone(orphan.poll())
        record(unrelated, NOW - 60)
        self.assertFalse(probe.reap_orphan(ctx, NOW, antigravity.split_command), "命令行不是探测命令就不动")
        self.assertIsNone(unrelated.poll())
        self.assertIsNone(self.state()["probe"])
        record(orphan, NOW - 25)
        self.assertTrue(probe.reap_orphan(ctx, NOW, antigravity.split_command))
        orphan.wait(3)
        self.assertIsNotNone(orphan.returncode)
        self.assertIsNone(self.state()["probe"])


# ---------- D. 触发条件 ----------

class TriggerTests(AgyTestBase):
    def test_wal_growth_marks_in_use_for_five_minutes(self):
        conversations = self.root / "conversations"
        conversations.mkdir()
        wal = conversations / "a.db-wal"
        wal.write_bytes(b"x" * 10)
        state = {}
        dirs = [str(conversations)]
        first = probe.wal_activity(state, NOW, dirs)
        self.assertFalse(first["in_use"], "第一次见到的库没有上次大小，不算增长")
        wal.write_bytes(b"x" * 20)
        grew = probe.wal_activity(state, NOW + 30, dirs)
        self.assertEqual(grew, {"in_use": True, "became_active": True})
        self.assertEqual(probe.wal_activity(state, NOW + 200, dirs), {"in_use": True, "became_active": False})
        self.assertFalse(probe.wal_activity(state, NOW + 331, dirs)["in_use"])
        wal.write_bytes(b"")  # checkpoint 截断：变小不算
        self.assertFalse(probe.wal_activity(state, NOW + 400, dirs)["in_use"])

    def test_parallel_growing_dbs_and_in_place_mtime_overwrite_mark_in_use(self):
        conversations = self.root / "conversations"
        conversations.mkdir()
        wals = [conversations / f"{index}.db-wal" for index in range(4)]
        for wal in wals:
            wal.write_bytes(b"x" * 16)
        state = {}
        dirs = [str(conversations)]
        probe.wal_activity(state, NOW, dirs)
        for wal in wals:
            wal.write_bytes(b"xx" * 16)
        self.assertTrue(probe.wal_activity(state, NOW + 10, dirs)["in_use"],
                        "多子 Agent 并行写超 3 个库仍算在用")
        # 原地覆写定长 WAL：大小不变、只走 mtime
        state = {}
        fixed = conversations / "fixed.db-wal"
        fixed.write_bytes(b"a" * 32)
        os.utime(fixed, (NOW, NOW))
        self.assertFalse(probe.wal_activity(state, NOW, dirs)["in_use"])
        fixed.write_bytes(b"b" * 32)
        os.utime(fixed, (NOW + 20, NOW + 20))
        self.assertTrue(probe.wal_activity(state, NOW + 20, dirs)["in_use"])

    def test_probe_due_rules(self):
        busy = {"in_use": True, "became_active": False}
        woke = {"in_use": True, "became_active": True}
        idle = {"in_use": False, "became_active": False}
        due = probe.probe_due
        # 在用：读数超过 180 秒才探
        self.assertFalse(due({}, busy, True, NOW - 180, NOW))
        self.assertTrue(due({}, busy, True, NOW - 181, NOW))
        self.assertTrue(due({}, busy, False, None, NOW), "在用但 ps 还没看到进程也探")
        self.assertFalse(due({"last_attempt": NOW - 100}, busy, True, NOW - 900, NOW))
        # 从空闲转在用：读数超 180 秒立即探一次（不等上次尝试满 180 秒）
        self.assertTrue(due({"last_attempt": NOW - 100}, woke, True, NOW - 900, NOW))
        self.assertFalse(due({}, woke, True, NOW - 150, NOW))
        # 有进程但空闲：读数超过 1800 秒
        self.assertFalse(due({}, idle, True, NOW - 1800, NOW))
        self.assertTrue(due({}, idle, True, NOW - 1801, NOW))
        self.assertTrue(due({}, idle, True, None, NOW))
        self.assertFalse(due({"last_attempt": NOW - 600}, idle, True, NOW - 4000, NOW))
        # 没进程且不在用：不探
        self.assertFalse(due({}, idle, False, None, NOW))
        # 退避 / 未登录暂停期间：不探
        self.assertFalse(due({"next_allowed": NOW + 1}, woke, True, None, NOW))
        # 强制刷新：跳过 180/1800 秒节流，但遵守 15 秒最小防抖与 next_allowed 退避
        self.assertTrue(due({"last_attempt": NOW - 20}, idle, True, NOW - 10, NOW, force=True))
        self.assertFalse(due({"last_attempt": NOW - 10}, busy, True, NOW - 10, NOW, force=True))
        self.assertFalse(due({"next_allowed": NOW + 1}, busy, True, None, NOW, force=True))

    def test_fetch_only_probes_when_due(self):
        cli = [{"pid": 5, "mode": "cli", "csrf_token": "", "probe": False}]
        own_probe = [{"pid": 6, "mode": "print", "csrf_token": "", "probe": True}]
        for processes, expected in ((cli, 1), ([], 0), (own_probe, 0)):
            with self.subTest(processes=processes), \
                    mock.patch.object(antigravity, "running_processes", return_value=processes), \
                    mock.patch.object(probe, "run_usage", return_value=None) as run:
                antigravity.fetch(self.ctx())
            self.assertEqual(run.call_count, expected)

    def test_budget_constants_stay_under_provider_deadline(self):
        parts = (antigravity.PS_TIMEOUT, antigravity.DIRECT_BUDGET, probe.COMMAND_CHECK_TIMEOUT,
                 probe.KILL_GRACE, probe.VERSION_TIMEOUT, probe.PROBE_TIMEOUT, probe.KILL_GRACE)
        total = sum(parts)
        self.assertLess(total, 30)
        self.assertLess(total, TOTAL_TIMEOUT)
        self.assertLessEqual(probe.PROBE_TIMEOUT + probe.KILL_GRACE, 13)
        self.assertEqual(antigravity.PS_TIMEOUT, 2)
        self.assertLess(TOTAL_TIMEOUT, 180, "App 端 180 秒超时")


# ---------- E. 合并规则 ----------

class MergeTests(unittest.TestCase):
    merge = staticmethod(antigravity.merge)

    def table(self, **entries):
        return {"windows": {key.replace("_", "-"): {
            "remaining": remaining, "reset": reset, "observed_at": NOW, "source": "x",
            "pending": None} for key, (remaining, reset) in entries.items()}}

    def test_lower_reading_wins_between_sources(self):
        reset = NOW + 2 * HOUR
        table = self.merge({}, {"gemini-5h": {"remaining": 0.8, "reset": reset}},
                           NOW, "antigravity-local")
        table = self.merge(table, {"gemini-5h": {"remaining": 0.6, "reset": reset + 60}},
                           NOW + 10, "antigravity-cli-usage")
        self.assertEqual(table["windows"]["gemini-5h"]["remaining"], 0.6)
        table = self.merge(table, {"gemini-5h": {"remaining": 0.7, "reset": reset}},
                           NOW + 20, "antigravity-local")
        self.assertEqual(table["windows"]["gemini-5h"]["remaining"], 0.6, "回升先不采纳")
        self.assertEqual(table["windows"]["gemini-5h"]["pending"]["remaining"], 0.7)

    def test_rise_needs_a_second_reading_300_seconds_later(self):
        reset = NOW + 3 * HOUR
        table = self.table(gemini_5h=(0.4, reset))
        table = self.merge(table, {"gemini-5h": {"remaining": 1.0, "reset": reset}}, NOW + 10, "s")
        self.assertEqual(table["windows"]["gemini-5h"]["remaining"], 0.4, "全 100% 也不立即信")
        table = self.merge(table, {"gemini-5h": {"remaining": 1.0, "reset": reset}}, NOW + 200, "s")
        self.assertEqual(table["windows"]["gemini-5h"]["remaining"], 0.4)
        table = self.merge(table, {"gemini-5h": {"remaining": 0.9, "reset": reset}}, NOW + 310, "s")
        self.assertEqual(table["windows"]["gemini-5h"]["remaining"], 0.9, "隔 300 秒仍更高才接受")
        self.assertIsNone(table["windows"]["gemini-5h"]["pending"])

    def test_lower_reading_cancels_pending_rise(self):
        reset = NOW + 3 * HOUR
        table = self.table(gemini_5h=(0.4, reset))
        table = self.merge(table, {"gemini-5h": {"remaining": 0.9, "reset": reset}}, NOW + 10, "s")
        table = self.merge(table, {"gemini-5h": {"remaining": 0.35, "reset": reset}}, NOW + 100, "s")
        self.assertIsNone(table["windows"]["gemini-5h"]["pending"])
        table = self.merge(table, {"gemini-5h": {"remaining": 0.9, "reset": reset}}, NOW + 400, "s")
        self.assertEqual(table["windows"]["gemini-5h"]["remaining"], 0.35)

    def test_later_reset_is_a_new_window_and_old_reset_is_voided(self):
        table = self.table(gemini_weekly=(0.2, NOW + 86400))
        table = self.merge(table, {"gemini-weekly": {"remaining": 1.0, "reset": NOW + 86400 + 121}},
                           NOW + 10, "s")
        self.assertEqual(table["windows"]["gemini-weekly"]["remaining"], 1.0)
        table = self.table(gemini_5h=(0.1, NOW + 60))
        table = self.merge(table, {"gemini-5h": {"remaining": 0.95, "reset": NOW + 60}},
                           NOW + 61, "s")
        self.assertEqual(table["windows"]["gemini-5h"]["remaining"], 0.95, "旧窗口已过重置时刻")

    def test_reading_from_an_older_window_is_dropped(self):
        table = self.table(gemini_5h=(0.9, NOW + 4 * HOUR))
        table = self.merge(table, {"gemini-5h": {"remaining": 0.1, "reset": NOW + HOUR}}, NOW + 5, "s")
        self.assertEqual(table["windows"]["gemini-5h"]["remaining"], 0.9)

    def test_untouched_full_quota_is_not_hidden(self):
        table = self.merge({}, {"3p-5h": {"remaining": 1.0, "reset": NOW + 2 * HOUR},
                                "3p-weekly": {"remaining": 1.0, "reset": NOW + 5 * 86400}}, NOW, "s")
        self.assertEqual(table["windows"]["3p-5h"]["remaining"], 1.0)
        self.assertEqual(table["windows"]["3p-weekly"]["remaining"], 1.0)
        # 5h 窗口离重置还有 4 小时 55 分以上：刚开的新窗口，100% 是真的
        table = self.table(gemini_5h=(0.7, NOW + 4 * HOUR + 58 * 60))
        table = self.merge(table, {"gemini-5h": {"remaining": 1.0, "reset": NOW + 4 * HOUR + 58 * 60}},
                           NOW + 30, "s")
        self.assertEqual(table["windows"]["gemini-5h"]["remaining"], 1.0)

    def test_unknown_reading_never_overwrites_known(self):
        table = self.table(gemini_5h=(0.5, NOW + HOUR))
        table = self.merge(table, {"gemini-5h": {"remaining": None, "reset": None}}, NOW + 10, "s")
        self.assertEqual(table["windows"]["gemini-5h"]["remaining"], 0.5)

    def test_same_source_small_bounce_is_accepted_without_pending(self):
        reset = NOW + 3 * HOUR
        table = self.merge({}, {"gemini-5h": {"remaining": 0.726, "reset": reset}},
                           NOW, "antigravity-cli-usage")
        table = self.merge(table, {"gemini-5h": {"remaining": 0.7309, "reset": reset}},
                           NOW + 30, "antigravity-cli-usage")
        self.assertAlmostEqual(table["windows"]["gemini-5h"]["remaining"], 0.7309)
        self.assertEqual(table["windows"]["gemini-5h"]["observed_at"], NOW + 30)
        self.assertIsNone(table["windows"]["gemini-5h"]["pending"])
        # 超过 2% 的跳涨仍走 pending
        table = self.merge(table, {"gemini-5h": {"remaining": 0.80, "reset": reset}},
                           NOW + 60, "antigravity-cli-usage")
        self.assertAlmostEqual(table["windows"]["gemini-5h"]["remaining"], 0.7309)
        self.assertIsNotNone(table["windows"]["gemini-5h"]["pending"])

    def test_merge_does_not_mutate_input(self):
        table = self.table(gemini_5h=(0.5, NOW + HOUR))
        before = json.dumps(table, sort_keys=True)
        self.merge(table, {"gemini-5h": {"remaining": 0.1, "reset": NOW + HOUR}}, NOW + 10, "s")
        self.assertEqual(json.dumps(table, sort_keys=True), before)

    def test_single_full_placeholder_spike_does_not_overwrite_active_weekly_window(self):
        real_reset = NOW + 3 * 86400
        table = self.table(gemini_weekly=(0.714, real_reset))
        # 偶发一次 100% + 7 天后占位重置时间：先记 pending，不直接覆盖
        spike = self.merge(
            table,
            {"gemini-weekly": {"remaining": 1.0, "reset": NOW + 10 + 7 * 86400}},
            NOW + 10, "antigravity-local",
        )
        self.assertAlmostEqual(spike["windows"]["gemini-weekly"]["remaining"], 0.714)
        self.assertEqual(spike["windows"]["gemini-weekly"]["reset"], real_reset)
        self.assertIsNotNone(spike["windows"]["gemini-weekly"]["pending"])
        # 下一次读回真实窗口且消耗继续下降：清掉 pending 并更新
        recovered = self.merge(
            spike,
            {"gemini-weekly": {"remaining": 0.60, "reset": real_reset}},
            NOW + 310, "antigravity-local",
        )
        self.assertAlmostEqual(recovered["windows"]["gemini-weekly"]["remaining"], 0.60)
        self.assertEqual(recovered["windows"]["gemini-weekly"]["reset"], real_reset)
        self.assertIsNone(recovered["windows"]["gemini-weekly"]["pending"])

    def test_confirmed_early_reset_to_full_window_is_accepted_after_300s(self):
        real_reset = NOW + 3 * 86400
        table = self.table(gemini_weekly=(0.40, real_reset))
        first = self.merge(
            table,
            {"gemini-weekly": {"remaining": 1.0, "reset": NOW + 10 + 7 * 86400}},
            NOW + 10, "antigravity-local",
        )
        self.assertAlmostEqual(first["windows"]["gemini-weekly"]["remaining"], 0.40)
        # 300 秒后仍返回 100% + 顺延后的 7 天重置时间：确认提前重置
        confirmed = self.merge(
            first,
            {"gemini-weekly": {"remaining": 1.0, "reset": NOW + 315 + 7 * 86400}},
            NOW + 315, "antigravity-local",
        )
        self.assertEqual(confirmed["windows"]["gemini-weekly"]["remaining"], 1.0)
        self.assertEqual(confirmed["windows"]["gemini-weekly"]["reset"], NOW + 315 + 7 * 86400)
        self.assertIsNone(confirmed["windows"]["gemini-weekly"]["pending"])

    def test_persistent_earlier_valid_window_heals_poisoned_later_reset(self):
        poisoned_reset = NOW + 7 * 86400
        real_reset = NOW + 2 * 86400
        table = self.table(gemini_weekly=(1.0, poisoned_reset))
        # 第一次收到更早的有效窗口：先不立即信任，记 pending
        first = self.merge(
            table,
            {"gemini-weekly": {"remaining": 0.60, "reset": real_reset}},
            NOW + 10, "antigravity-local",
        )
        self.assertEqual(first["windows"]["gemini-weekly"]["reset"], poisoned_reset)
        self.assertIsNotNone(first["windows"]["gemini-weekly"]["pending"])
        # 持续 300 秒仍收到该有效窗口：自动纠偏
        healed = self.merge(
            first,
            {"gemini-weekly": {"remaining": 0.59, "reset": real_reset}},
            NOW + 310, "antigravity-local",
        )
        self.assertAlmostEqual(healed["windows"]["gemini-weekly"]["remaining"], 0.59)
        self.assertEqual(healed["windows"]["gemini-weekly"]["reset"], real_reset)
        self.assertIsNone(healed["windows"]["gemini-weekly"]["pending"])
        # 已过期的旧窗口永不覆盖
        expired = self.merge(
            healed,
            {"gemini-weekly": {"remaining": 0.10, "reset": NOW + 100}},
            NOW + 400, "antigravity-local",
        )
        self.assertEqual(expired["windows"]["gemini-weekly"]["reset"], real_reset)


# ---------- F. 输出 ----------

class OutputTests(AgyTestBase):
    def test_window_order_cadence_and_group_are_fixed(self):
        shuffled = {"groups": [
            {"displayName": "Claude and GPT models", "buckets": [
                {"bucketId": "3p-weekly", "remainingFraction": 0.4},
                {"bucketId": "3p-5h", "remainingFraction": 0.3}]},
            {"displayName": "Gemini Models", "buckets": [
                {"bucketId": "gemini-weekly", "remainingFraction": 0.2},
                {"bucketId": "gemini-5h", "remainingFraction": 0.1}]},
        ]}
        rows = antigravity.summary_quota(shuffled, NOW)["windows"]
        self.assertEqual([row["id"] for row in rows], [
            "antigravity-gemini-5h", "antigravity-gemini-weekly",
            "antigravity-3p-5h", "antigravity-3p-weekly"])
        self.assertEqual([row["cadence"] for row in rows], ["5h", "week", "5h", "week"])
        self.assertEqual([row["group"] for row in rows], ["gemini", "gemini", "3p", "3p"])
        self.assertEqual([round(row["used_pct"]) for row in rows], [90, 80, 70, 60])
        table = antigravity.merge({}, antigravity.readings(shuffled), NOW, "antigravity-cli-usage")
        out = antigravity.table_quota(table, NOW, False)
        self.assertEqual([row["id"] for row in out["windows"]], [row["id"] for row in rows])
        self.assertEqual(out["source"], "antigravity-cli-usage")

    def test_usage_output_converts_to_four_windows(self):
        payload = probe.usage_groups(json.dumps(SAMPLE))
        quota = antigravity.summary_quota(payload, NOW)
        windows = {w["id"]: w for w in quota["windows"]}
        self.assertEqual(set(windows), {"antigravity-gemini-weekly", "antigravity-gemini-5h",
                                        "antigravity-3p-weekly", "antigravity-3p-5h"})
        self.assertAlmostEqual(windows["antigravity-gemini-5h"]["used_pct"], 25, places=3)
        self.assertIsNotNone(windows["antigravity-gemini-weekly"]["reset"])
        self.assertIsNone(probe.usage_groups("not json"))
        self.assertIsNone(probe.usage_groups(json.dumps({"status": "ERROR"})))

    def test_staleness_follows_activity(self):
        table = antigravity.merge(
            {}, {"gemini-5h": {"remaining": 0.5, "reset": NOW + 4 * HOUR},
                 "gemini-weekly": {"remaining": 0.5, "reset": NOW + 5 * 86400}}, NOW, "antigravity-local")
        self.assertFalse(antigravity.table_quota(table, NOW + 600, True)["stale"])
        stale = antigravity.table_quota(table, NOW + 601, True)
        self.assertTrue(stale["stale"])
        self.assertEqual(stale["source"], "cache")
        self.assertFalse(antigravity.table_quota(table, NOW + 2400, False)["stale"])
        self.assertTrue(antigravity.table_quota(table, NOW + 2401, False)["stale"])

    def test_per_window_staleness_is_emitted_and_excluded_from_cycle_readings(self):
        table = antigravity.merge(
            {}, {"gemini-weekly": {"remaining": 1.0, "reset": NOW + 6 * 86400}}, NOW - 3600, "antigravity-local")
        table = antigravity.merge(
            table, {"gemini-5h": {"remaining": 0.8, "reset": NOW + 4 * HOUR},
                    "3p-weekly": {"remaining": 0.4, "reset": NOW + 2 * 86400}}, NOW, "antigravity-local")
        out = antigravity.table_quota(table, NOW + 60, True)
        self.assertFalse(out["stale"], "顶层看最新窗口，仍为新鲜")
        by_id = {w["id"]: w for w in out["windows"]}
        self.assertFalse(by_id["antigravity-gemini-5h"].get("stale"))
        self.assertFalse(by_id["antigravity-3p-weekly"].get("stale"))
        self.assertTrue(by_id["antigravity-gemini-weekly"].get("stale"), "单独停在 1 小时前的窗口必须标为过期")
        readings = quota_detail.antigravity_readings({"antigravity": out}, NOW + 60)
        self.assertNotIn("antigravity-gemini-weekly", readings, "过期单窗口不进周期读数")
        self.assertIn("antigravity-3p-weekly", readings)

    def test_reset_windows_keep_past_reset_and_are_pruned_a_day_later(self):
        table = antigravity.merge(
            {}, {"gemini-5h": {"remaining": 0.2, "reset": NOW + HOUR},
                 "gemini-weekly": {"remaining": 0.6, "reset": NOW + 3 * 86400}}, NOW, "s")
        later = NOW + 2 * HOUR
        out = antigravity.table_quota(antigravity.prune(table, later), later, False)
        five = out["windows"][0]
        self.assertLessEqual(five["reset"], later, "Swift 见 reset 已过显示「已重置」")
        self.assertIsNone(quota_detail.antigravity_readings(
            {"antigravity": dict(out, stale=False)}, later).get("antigravity-gemini-5h"))
        pruned = antigravity.prune(json.loads(json.dumps(table)), NOW + HOUR + 86401)
        self.assertNotIn("gemini-5h", pruned["windows"])
        self.assertIn("gemini-weekly", pruned["windows"])

    def test_old_readings_outlive_the_former_one_hour_fallback(self):
        processes = [{"pid": 7, "mode": "acp", "csrf_token": "", "probe": False}]
        payload = summary(gemini_weekly=(0.7, NOW + 5 * 86400), gemini_5h=(0.6, NOW + 4 * HOUR))
        ctx = self.ctx()
        with mock.patch.object(antigravity, "running_processes", return_value=processes), \
                mock.patch.object(antigravity, "endpoints", return_value=[("http", 1, "", False)]), \
                mock.patch.object(antigravity, "_post", side_effect=[payload, {}]):
            antigravity.fetch(ctx)
        ctx.t = NOW + 3 * HOUR
        with mock.patch.object(antigravity, "running_processes", return_value=[]):
            quota = antigravity.fetch(ctx)
        self.assertTrue(quota["stale"])
        self.assertEqual(quota["source"], "cache")
        self.assertAlmostEqual(quota["windows"][1]["used_pct"], 30.0)

    def test_probe_account_is_only_kept_when_resets_match_a_direct_reading(self):
        direct = {"direct": {"account": "a@example.com", "plan": "Pro",
                             "resets": {"gemini-weekly": NOW + 5 * 86400, "gemini-5h": NOW - 10}}}
        match = {"gemini-weekly": {"remaining": 0.5, "reset": NOW + 5 * 86400 + 100},
                 "gemini-5h": {"remaining": 0.5, "reset": NOW + 4 * HOUR}}
        self.assertEqual(antigravity._probe_identity(direct, match, NOW), ("a@example.com", "Pro"))
        moved = {"gemini-weekly": {"remaining": 0.5, "reset": NOW + 5 * 86400 + 121}}
        self.assertEqual(antigravity._probe_identity(direct, moved, NOW), (None, None))
        # 自然重置导致 common 为空时保留账号
        expired = {"direct": {"account": "a@example.com", "plan": "Pro",
                              "resets": {"gemini-5h": NOW - 10}}}
        self.assertEqual(antigravity._probe_identity(expired, match, NOW), ("a@example.com", "Pro"))
        self.assertEqual(antigravity._probe_identity({}, match, NOW), (None, None))

    def test_account_switch_clears_old_windows_and_per_window_updated_is_emitted(self):
        table = antigravity.merge(
            {}, {"gemini-argon-weekly": {"remaining": 0.5, "reset": NOW + 5 * 86400}}, NOW - 60, "antigravity-local")
        table["account"] = "old@example.com"
        antigravity.save_table(table)
        processes = [{"pid": 7, "mode": "acp", "csrf_token": "", "probe": False}]
        payload = summary(gemini_5h=(0.8, NOW + 4 * HOUR))
        with mock.patch.object(antigravity, "running_processes", return_value=processes), \
                mock.patch.object(antigravity, "endpoints", return_value=[("http", 1, "", False)]), \
                mock.patch.object(antigravity, "_post", side_effect=[
                    payload,
                    {"userStatus": {"email": "new@example.com", "userTier": {"name": "Pro"}}},
                ]):
            quota = antigravity.fetch(self.ctx())
        self.assertEqual(quota["account"], "new@example.com")
        self.assertNotIn("antigravity-gemini-argon-weekly", [w["id"] for w in quota["windows"]])
        self.assertEqual(quota["windows"][0]["updated"], int(NOW))

    def test_duplicate_groups_take_tighter_remaining_and_neon_alias_exists(self):
        payload = {"groups": [
            {"displayName": "Gemini A", "buckets": [{"bucketId": "gemini-5h", "remainingFraction": 0.8}]},
            {"displayName": "Gemini B", "buckets": [{"bucketId": "gemini-5h", "remainingFraction": 0.4}]},
        ]}
        found = antigravity.readings(payload)
        self.assertAlmostEqual(found["gemini-5h"]["remaining"], 0.4)
        self.assertEqual(price_data.ANTIGRAVITY_ROLE_MODELS.get("gemini-pro-orchestrator-neon"),
                         "google/gemini-4-neon")

    def test_disabled_5h_bucket_clears_old_reading_from_both_sources(self):
        # 周额度用光后官方把 5h 档标成 disabled（remaining_fraction=1、没有重置时间）：
        # 不能留着旧读数一直显示「读数已过期」，也不能当成剩 100%。
        cli_output = json.dumps({"status": "SUCCESS", "command": {"name": "usage", "data": {"groups": [
            {"name": "Claude and GPT models", "buckets": [
                {"id": "3p-weekly", "window": "weekly", "remaining_fraction": 0,
                 "reset_time": "2027-01-15T08:00:00Z"},
                {"id": "3p-5h", "window": "5h", "disabled": True, "remaining_fraction": 1}]}]}}})
        direct_payload = {"groups": [{"displayName": "Claude and GPT models", "buckets": [
            {"bucketId": "3p-weekly", "window": "weekly", "remainingFraction": 0,
             "resetTime": "2027-01-15T08:00:00Z"},
            {"bucketId": "3p-5h", "window": "5h", "remainingFraction": 1, "disabled": True}]}]}
        for source, payload in (("antigravity-cli-usage", probe.usage_groups(cli_output)),
                                ("antigravity-local", direct_payload)):
            with self.subTest(source=source):
                old = antigravity.merge(
                    {}, {"3p-5h": {"remaining": 0.13, "reset": NOW + HOUR},
                         "gemini-5h": {"remaining": 0.8, "reset": NOW + 2 * HOUR}},
                    NOW - 3000, source)
                table = antigravity.merge(old, antigravity.readings(payload), NOW, source)
                table = antigravity.merge(
                    table, {"gemini-5h": {"remaining": 0.7, "reset": NOW + 2 * HOUR}}, NOW, source)
                for later in (NOW, NOW + antigravity.RISE_CONFIRM + 1):
                    if later != NOW:
                        table = antigravity.merge(table, antigravity.readings(payload), later, source)
                    out = antigravity.table_quota(table, later, True)
                    row = {w["id"]: w for w in out["windows"]}["antigravity-3p-5h"]
                    self.assertFalse(row["usage_known"])
                    self.assertIsNone(row["used_pct"])
                    self.assertEqual(row["detail"], "周额度用完，暂不适用")
                    self.assertNotIn("stale", row)
                    self.assertFalse(out["stale"])
                quota = antigravity.summary_quota(payload, NOW)
                row = {w["id"]: w for w in quota["windows"]}["antigravity-3p-5h"]
                self.assertEqual(row["detail"], "周额度用完，暂不适用")

    def test_probe_result_is_merged_with_cli_usage_source(self):
        processes = [{"pid": 5, "mode": "cli", "csrf_token": "", "probe": False}]
        found = {"gemini-5h": {"remaining": 0.25, "reset": NOW + 3 * HOUR}}
        with mock.patch.object(antigravity, "running_processes", return_value=processes), \
                mock.patch.object(probe, "run_usage", return_value=found):
            quota = antigravity.fetch(self.ctx())
        self.assertEqual(quota["source"], "antigravity-cli-usage")
        self.assertIsNone(quota["account"])
        self.assertEqual(quota["windows"][0]["used_pct"], 75.0)
        self.assertFalse(quota["windows"][1]["usage_known"])


if __name__ == "__main__":
    unittest.main()
