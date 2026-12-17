"""后台采集永远不主动请求授权、也不丢弃已有的授权（新采集器 collector/quotas/grok_bot_helper.py）。

助手是测试自己写的假脚本，不碰钥匙串；全部用临时 HOME。
"""
import json, os, subprocess, sys, unittest
import unittest.mock as mock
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
    def test_standalone_collector_asks_the_app_for_the_persistent_helper(self):
        reply = json.dumps({"helper": self.helper, "blocked": False}).encode()
        result, calls = self.resolve([Completed(0, b"4\n"), Completed(0, reply)])
        self.assertEqual(self.helper, result)
        self.assertEqual([call[1] for call in calls], ["--grok-bot-helper-version", "--grok-bot-resolve-helper"])
        self.assertEqual(calls[0][0], helper.APP)
    def test_old_app_versions_never_receive_a_command_they_do_not_know(self):
        for reported in (b"1", b"2", b"3", b"unexpected"):
            with self.subTest(app_reports=reported):
                result, calls = self.resolve([Completed(0, reported)])
                self.assertIs(result, None)
                self.assertEqual(1, len(calls))
    def test_a_blocked_or_unreadable_answer_never_falls_back_to_the_main_app(self):
        answers = (json.dumps({"helper": self.helper, "blocked": True}), "{}", "null", "invalid")
        for answer in answers:
            with self.subTest(answer=answer):
                result, _ = self.resolve([Completed(0, b"4"), Completed(0, answer.encode())])
                self.assertIs(result, None)
        timed_out, _ = self.resolve([subprocess.TimeoutExpired("helper-version", 3)])
        self.assertIs(timed_out, None)
    def test_a_configured_helper_that_vanished_is_not_replaced_by_another_identity(self):
        ctx = ScriptedContext({"HOME": self.home, "TOKEI_GROK_BOT_HELPER": os.path.join(self.work, "missing"),
                               "TOKEI_GROK_BOT_HELPER_BLOCKED": "0"})
        self.assertIsNone(helper.helper_path(ctx))
        self.assertEqual(ctx.calls, [])
class GrokBotConsentPreservationTests(CollectorTestCase):
    """旧版助手遇到钥匙串临时出错会删掉授权标记：后台采集给它的只是一份副本，原授权必须原样保留。"""

    def setUp(self) -> None:
        super().setUp()
        self.grant = os.path.join(self.work, "historical-consent")
        with open(self.grant, "wb") as handle:
            handle.write(b"original-consent\n")
        self.original = self.fingerprint()  # 授权标记的内容和修改时间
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
    def fingerprint(self):  # noqa: D401
        with open(self.grant, "rb") as handle:
            content = handle.read()
        return content, os.stat(self.grant).st_mtime_ns

    def snapshots(self):
        try:
            return [name for name in os.listdir(self.state_dir) if name.startswith(".grok-bot-consent-")]
        except OSError:
            return []
    def test_three_failing_runs_of_the_old_helper_leave_the_real_consent_untouched(self):
        launched = []
        real_spawn = helper._spawn
        def spawn(argv, env):
            process = real_spawn(argv, env)
            launched.append(process)
            return launched[-1]
        with mock.patch.object(helper, "_spawn", side_effect=spawn):
            for attempt in range(3):
                self.assertEqual(helper.start(self.ctx, str(attempt)), (True, True))
                self.assertEqual(2, launched[-1].wait(timeout=5))
                self.assertEqual(self.original, self.fingerprint())
                self.assertEqual(self.snapshots(), [])
        for process in launched:
            helper._PROCESSES.pop(process.pid, None)
    def test_background_collection_cannot_recreate_a_consent_that_was_removed(self):
        os.remove(self.grant)
        with mock.patch.object(helper, "_spawn") as spawn:
            self.assertEqual(helper.start(self.ctx, "historical-cache-marker"), (False, False))
        spawn.assert_not_called()
        self.assertFalse(os.path.exists(self.grant))
        self.assertEqual(self.snapshots(), [])
    def test_failed_launch_removes_the_temporary_copy_and_keeps_the_original(self):
        with mock.patch.object(helper, "_spawn", side_effect=OSError("fixture failure")):
            self.assertEqual(helper.start(self.ctx, "marker"), (False, False))
        self.assertEqual(self.original, self.fingerprint())
        self.assertEqual(self.snapshots(), [])
