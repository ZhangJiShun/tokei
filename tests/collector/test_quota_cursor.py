"""Cursor / Grok Bot：样本对比覆盖不到的两处——同一轮只跑一次、去年的事件存档被删掉。"""

import json
import os
import shutil
import tempfile
import threading
import unittest
from unittest import mock

from collector.quotas import cursor, grok_bot, grok_bot_helper
from collector.quotas.context import Context
from rewrite_support import CollectorTestCase


class FixedContext(Context):
    def now(self):
        return 1765760400.0   # 2025-12-15


class BundleOnceTest(unittest.TestCase):
    def test_both_sources_share_one_run(self):
        ctx = FixedContext(env={})
        calls = []
        gate = threading.Event()

        def slow_run(context):
            calls.append(context)
            gate.wait(1)
            return {"cursor": {"available": True}, "grok_bot": {}, "errors": {
                "grok_bot_quota": RuntimeError("HTTP 500")}, "state": {}}

        with mock.patch.object(cursor, "_run_bundle", slow_run):
            results = {}
            worker = threading.Thread(target=lambda: results.setdefault("cursor", cursor.fetch(ctx)))
            worker.start()
            gate.set()
            with self.assertRaisesRegex(RuntimeError, "HTTP 500"):
                grok_bot.fetch(ctx)
            worker.join(2)
        self.assertEqual(len(calls), 1)
        self.assertEqual(results["cursor"], {"available": True})
        self.assertEqual(cursor.bundle(ctx)["errors"], {"grok_bot_quota": "RuntimeError: HTTP 500"})


class EventArchiveTest(unittest.TestCase):
    def setUp(self):
        self.home = tempfile.mkdtemp(prefix="tokei-grok-bot-")
        self.addCleanup(shutil.rmtree, self.home, ignore_errors=True)
        patcher = mock.patch.dict(os.environ, {"TOKEI_HOME": self.home, "TZ": "Asia/Shanghai"})
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_previous_year_files_removed(self):
        directory = grok_bot_helper.events_dir()
        os.makedirs(directory)
        for name in ("2024-12-30.json", "2025-12-14.json"):
            with open(os.path.join(directory, name), "w", encoding="utf-8") as handle:
                handle.write('[{"eventKey": "%s", "timestamp": "1765674000000"}]' % name)
        merged = grok_bot_helper.merge_events(FixedContext(env={}), {"usageFetched": False})
        self.assertEqual(sorted(os.listdir(directory)), ["2025-12-14.json"])
        self.assertEqual(merged["usageFetch"], {"status": "unavailable", "latest_day": "2025-12-14"})
        self.assertEqual(len(merged["usageEventsDisplay"]), 1)



class BundleFailureTest(unittest.TestCase):
    def test_early_failure_runs_once_and_only_blames_cursor(self):
        from unittest import mock
        from collector.quotas import cursor, grok_bot
        from collector.quotas.context import Context
        calls = []

        def boom(ctx):
            calls.append(1)
            raise RuntimeError("bad session")

        ctx = Context()
        with mock.patch.object(cursor, "_run_bundle", boom):
            with self.assertRaisesRegex(RuntimeError, "bad session"):
                cursor.fetch(ctx)
            self.assertEqual(grok_bot.fetch(ctx), {})
        self.assertEqual(calls, [1])



class HelperRoundTripTest(CollectorTestCase):
    """真起一个假助手脚本（不是 Tokei App、不碰钥匙串）：启动 → 等结果 → 取走、状态记为完成。"""

    def test_started_helper_result_is_collected(self):
        from collector.quotas import grok_bot_helper
        script = os.path.join(self.work, "fake-helper")
        with open(script, "w", encoding="utf-8") as handle:
            handle.write('#!/bin/sh\nprintf \'{"ok": true, "args": "%s"}\' "$*"\n')
        os.chmod(script, 0o755)
        marker_file = os.path.join(self.work, "authorized")
        open(marker_file, "w").close()
        ctx = Context(env={"TOKEI_GROK_BOT_HELPER": script, "TOKEI_GROK_BOT_AUTH_MARKER": marker_file,
                           "PATH": "/usr/bin:/bin"})
        payload = grok_bot_helper.poll(ctx, "m" * 64)
        for pid, process in list(grok_bot_helper._PROCESSES.items()):
            process.wait(5)
            grok_bot_helper._PROCESSES.pop(pid, None)
        self.assertEqual(payload["ok"], True)
        self.assertTrue(payload["args"].startswith("--grok-bot-data-json"))
        result_path, state_path = grok_bot_helper.files()
        self.assertFalse(os.path.exists(result_path))
        with open(state_path, encoding="utf-8") as handle:
            self.assertTrue(json.load(handle)["done"])
        self.assertEqual([n for n in os.listdir(os.path.dirname(result_path)) if n.startswith(".grok-bot-consent-")], [])


if __name__ == "__main__":
    unittest.main()
