"""后台采集永远不主动请求授权、也不丢弃已有的授权（新采集器 collector/quotas/grok_bot_helper.py）。

助手是测试自己写的假脚本，不碰钥匙串；全部用临时 HOME。
"""
import json
import os
import subprocess
import sys
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "collector"))

from collector.quotas import grok_bot_helper as helper  # noqa: E402
from collector.quotas.context import Completed, Context  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402


class ScriptedContext(Context):
    """命令按顺序应答（异常对象会被抛出），并记下每次调用的命令行。"""

    def __init__(self, env, responses=()):
        super().__init__(env=env)
        self.responses = list(responses)
        self.calls = []

    def run(self, argv, *, timeout, input=None, env=None, cwd=None, max_output=None):
        self.calls.append(list(argv))
        answer = self.responses.pop(0)
        if isinstance(answer, Exception):
            raise answer
        return answer


class GrokBotResolverTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.helper = os.path.join(self.work, "previously-authorized-helper")
        with open(self.helper, "w", encoding="utf-8") as handle:
            handle.write("#!/bin/sh\n")
        os.chmod(self.helper, 0o700)

    def resolve(self, responses, **env):
        ctx = ScriptedContext({"HOME": self.home, "TOKEI_GROK_BOT_HELPER": "",
                               "TOKEI_GROK_BOT_HELPER_BLOCKED": "0", **env}, responses)
        return helper.helper_path(ctx), ctx.calls

    def test_standalone_collector_uses_the_same_persistent_helper_resolver(self):
        result, calls = self.resolve([
            Completed(0, b"4\n"),
            Completed(0, json.dumps({"helper": self.helper, "blocked": False}).encode()),
        ])
        self.assertEqual(result, self.helper)
        self.assertEqual([call[1] for call in calls], ["--grok-bot-helper-version", "--grok-bot-resolve-helper"])
        self.assertEqual(calls[0][0], helper.APP)

    def test_old_apps_are_never_launched_with_an_unknown_command(self):
        for version in (b"1", b"2", b"3", b"unexpected"):
            with self.subTest(version=version):
                result, calls = self.resolve([Completed(0, version)])
                self.assertIsNone(result)
                self.assertEqual(len(calls), 1)

    def test_blocked_or_failed_resolution_has_no_main_app_fallback(self):
        for payload in (json.dumps({"helper": self.helper, "blocked": True}), "{}", "null", "invalid"):
            with self.subTest(payload=payload):
                result, _ = self.resolve([Completed(0, b"4"), Completed(0, payload.encode())])
                self.assertIsNone(result)
        result, _ = self.resolve([subprocess.TimeoutExpired("helper-version", 3)])
        self.assertIsNone(result)

    def test_missing_configured_helper_never_switches_keychain_identity(self):
        ctx = ScriptedContext({"HOME": self.home, "TOKEI_GROK_BOT_HELPER": os.path.join(self.work, "missing"),
                               "TOKEI_GROK_BOT_HELPER_BLOCKED": "0"})
        self.assertIsNone(helper.helper_path(ctx))
        self.assertEqual(ctx.calls, [])


class GrokBotConsentPreservationTests(CollectorTestCase):
    """旧版助手遇到钥匙串临时出错会删掉授权标记：后台采集给它的只是一份副本，原授权必须原样保留。"""

    def setUp(self):
        super().setUp()
        self.grant = os.path.join(self.work, "historical-consent")
        with open(self.grant, "wb") as handle:
            handle.write(b"original-consent\n")
        self.original = self.fingerprint()
        self.script = os.path.join(self.work, "old-helper.sh")
        with open(self.script, "w", encoding="utf-8") as handle:
            handle.write('#!/bin/sh\n'
                         'test "$1" = "--grok-bot-data-json" || exit 99\n'
                         'test -f "$TOKEI_GROK_BOT_AUTH_MARKER" || exit 98\n'
                         # 重现旧桥接程序在钥匙串锁住后把授权标记删掉的行为
                         'rm "$TOKEI_GROK_BOT_AUTH_MARKER"\n'
                         'exit 2\n')
        os.chmod(self.script, 0o700)
        self.ctx = Context(env={"HOME": self.home, "PATH": "/usr/bin:/bin", "TOKEI_GROK_BOT_HELPER": self.script,
                                "TOKEI_GROK_BOT_AUTH_MARKER": self.grant})
        self.state_dir = os.path.dirname(helper.files()[0])

    def fingerprint(self):
        with open(self.grant, "rb") as handle:
            return handle.read(), os.stat(self.grant).st_mtime_ns

    def snapshots(self):
        try:
            return [name for name in os.listdir(self.state_dir) if name.startswith(".grok-bot-consent-")]
        except OSError:
            return []

    def test_repeated_old_helper_failures_preserve_the_real_consent(self):
        processes = []
        real_spawn = helper._spawn

        def spawn(argv, env):
            process = real_spawn(argv, env)
            processes.append(process)
            return process

        with mock.patch.object(helper, "_spawn", side_effect=spawn):
            for generation in range(3):
                self.assertEqual(helper.start(self.ctx, str(generation)), (True, True))
                self.assertEqual(processes[-1].wait(timeout=5), 2)
                self.assertEqual(self.fingerprint(), self.original)
                self.assertEqual(self.snapshots(), [])
        for process in processes:
            helper._PROCESSES.pop(process.pid, None)

    def test_missing_consent_cannot_be_recreated_by_background_collection(self):
        os.remove(self.grant)
        with mock.patch.object(helper, "_spawn") as spawn:
            self.assertEqual(helper.start(self.ctx, "historical-cache-marker"), (False, False))
        spawn.assert_not_called()
        self.assertFalse(os.path.exists(self.grant))
        self.assertEqual(self.snapshots(), [])

    def test_launch_failure_cleans_temporary_consent_and_keeps_original(self):
        with mock.patch.object(helper, "_spawn", side_effect=OSError("fixture failure")):
            self.assertEqual(helper.start(self.ctx, "marker"), (False, False))
        self.assertEqual(self.fingerprint(), self.original)
        self.assertEqual(self.snapshots(), [])


if __name__ == "__main__":
    unittest.main()
