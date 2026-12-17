"""Antigravity 本机语言服务的 daemon 文件：凭据只在端口真在听、进程真活着时才采信。

直接测新采集器（collector/quotas/antigravity.py、antigravity_probe.py）；进程存活用假的或只发信号 0，
绝不碰真实进程；HOME 放进临时目录，不读真实的 ~/.gemini。
"""
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from collector.quotas import antigravity, antigravity_probe as probe  # noqa: E402
from collector.quotas.context import Context  # noqa: E402


class FakeSystem:
    """只回答“这个 pid 活不活”，别的一概不做。"""

    def __init__(self, alive=()):
        self.alive = set(alive)

    def pid_alive(self, pid):
        return pid in self.alive


class AntigravityDaemonRegressionTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        patcher = mock.patch.dict(os.environ, {"HOME": self.tmp.name,
                                               "TOKEI_HOME": os.path.join(self.tmp.name, ".tokei")}, clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)

    def ctx(self, alive=()):
        ctx = Context(env={})
        ctx.antigravity_system = FakeSystem(alive)
        return ctx

    def process(self):
        return {"pid": 4321, "mode": "ide", "kind": "ide", "csrf_token": "", "ports": [51213],
                "extension_port": None, "extension_csrf_token": None}

    def write_daemon(self, name, data, folder="antigravity"):
        directory = Path(self.tmp.name, ".gemini", folder, "daemon")
        directory.mkdir(parents=True, exist_ok=True)
        (directory / name).write_text(json.dumps(data), encoding="utf-8")

    def test_known_process_ignores_daemon_with_no_matching_live_port(self):
        process = self.process()
        stale = {"pid": 4321, "token": "stale-fixture", "ports": [54570]}
        ctx = self.ctx(alive=[4321])
        merged = antigravity._add_daemons(ctx, [process], [stale], None)
        endpoints = antigravity.endpoints(ctx, merged[0], 1.0)
        self.assertEqual(merged[0]["csrf_token"], "", "A stale daemon must not supply credentials")
        self.assertEqual({row[1] for row in endpoints}, {51213})

    def test_stale_daemon_does_not_shadow_a_later_valid_file(self):
        process = self.process()
        stale = {"pid": 4321, "token": "stale-fixture", "ports": [54570]}
        valid = {"pid": 4321, "token": "current-fixture", "ports": [51213]}
        merged = antigravity._add_daemons(self.ctx(alive=[4321]), [process], [stale, valid], None)
        self.assertEqual(merged[0]["csrf_token"], "current-fixture")

    def test_desktop_hub_daemon_file_supplies_credentials(self):
        # 桌面版 2.x 写 hub_<端口>.json（不是 ls_*.json），命令行也不带 --csrf_token。
        self.write_daemon("hub_54440.json", {
            "pid": 4321, "httpsPort": 54439, "httpPort": 54440,
            "lsVersion": "2.34.0", "csrfToken": "hub-fixture",
        })
        entries = antigravity.daemon_credentials(self.ctx(alive=[4321]))
        self.assertEqual(len(entries), 1)
        self.assertEqual(entries[0]["token"], "hub-fixture")
        self.assertEqual(entries[0]["ports"], [54439, 54440])

    def test_daemon_discovery_only_sends_signal_zero_to_check_a_process(self):
        # 旧脚本在 Windows 上走只读的进程查询；新采集器只支持 macOS，等价的约束是：
        # 查进程是否存活只发信号 0（不会终止任何进程），凭据照常采信。
        self.write_daemon("ls_fixture.json", {"pid": 4321, "httpsPort": 51213, "csrfToken": "daemon-fixture"})
        sent = []

        def kill(pid, signal_number):
            sent.append((pid, signal_number))
            if signal_number != 0:
                raise AssertionError("must not terminate a process while checking it")

        ctx = Context(env={})
        with mock.patch.object(probe.os, "kill", side_effect=kill), \
                mock.patch.object(antigravity, "listening_ports", return_value=[51213]):
            entries = antigravity.daemon_credentials(ctx)
            processes = antigravity._add_daemons(ctx, [], entries, None)
        self.assertEqual(processes[0]["csrf_token"], "daemon-fixture")
        self.assertEqual(processes[0]["ports"], [51213])
        self.assertTrue(sent)
        self.assertEqual(set(sent), {(4321, 0)})

    def test_exited_process_never_supplies_credentials(self):
        self.write_daemon("ls_fixture.json", {"pid": 4321, "httpsPort": 51213, "csrfToken": "daemon-fixture"})
        system = probe.System()
        with mock.patch.object(probe.os, "kill", side_effect=ProcessLookupError):
            self.assertFalse(system.pid_alive(4321))
            entries = antigravity.daemon_credentials(Context(env={}))
        self.assertEqual(entries, [])
        self.assertEqual(antigravity._add_daemons(Context(env={}), [], entries, None), [])
        # 进程在、只是不归我们（权限不够）：算活着，不能因此丢掉凭据
        with mock.patch.object(probe.os, "kill", side_effect=PermissionError):
            self.assertTrue(system.pid_alive(4321))

    def test_actual_process_can_be_queried_without_termination(self):
        system = probe.System()
        self.assertTrue(system.pid_alive(os.getpid()))
        child = subprocess.Popen(["/usr/bin/true"])
        child.wait()
        self.assertFalse(system.pid_alive(child.pid))


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
