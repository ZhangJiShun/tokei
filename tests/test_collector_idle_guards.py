"""采集器空闲路径（新采集器 collector/commands、collector/tools/minimax）：
统计类命令只读本机日志、不联网不写账本，日志变了立刻反映；额度详情复用一分钟内刚写的主刷新结果；
锁住 MiniMax 仍只按文件名/offset 读日志。

旧脚本靠“扫描缓存干净就不跑 compute()”省工；新采集器没有这个脏标记，省工靠各工具的增量缓存和整工具结果复用
（core/memo.py），这里锁的是它的对外效果：不多做事（不联网、不写账本），也不返回过期数据。"""
import contextlib
import io
import json
import os
import shutil
import sys
import tempfile
import time
import unittest
from unittest import mock

_HERE = os.path.dirname(os.path.abspath(__file__))
for _path in (os.path.join(_HERE, "collector"), os.path.dirname(_HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)

from collector.commands import cli, inputs, quota_detail  # noqa: E402
from collector.core import output  # noqa: E402
from collector.tools import SCANNERS, minimax  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402
from test_minimax import MiniMaxHome, log_line  # noqa: E402


class StatisticsCommandTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.tokei_home = os.path.join(self.work, "tokei-home")
        os.makedirs(self.tokei_home)
        patcher = mock.patch.dict(os.environ, {"TOKEI_HOME": self.tokei_home, "TOKEI_AUTO_PRICING": "0"})
        patcher.start()
        self.addCleanup(patcher.stop)
        self.target = self.install_claude_fixture()

    def run_command(self, command):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(cli.run(command, "all", self.cache), 0)
        return json.loads(out.getvalue())

    def watch_collect(self):
        return mock.patch.object(output, "collect", wraps=output.collect)

    def assert_local_only(self, collect):
        collect.assert_called_once()
        kwargs = collect.call_args.kwargs
        self.assertFalse(kwargs.get("quotas"), "统计命令不查额度、不联网")
        self.assertIsNone(kwargs.get("ledger"), "统计命令只读账本，不对账、不落盘")
        self.assertFalse(os.path.exists(os.path.join(self.tokei_home, "ledger.json")))

    def drop_logs(self):
        shutil.rmtree(self.target)

    def test_dashboard_reads_local_logs_only_without_quotas_or_ledger_writes(self):
        with self.watch_collect() as collect, mock.patch.object(cli, "fresh_payload", side_effect=AssertionError):
            result = self.run_command("dashboard")
        self.assert_local_only(collect)
        self.assertTrue(any(row["claude"] > 0 for row in result["daily"]))

    def test_dashboard_follows_log_changes_instead_of_replaying_old_results(self):
        self.assertTrue(any(row["claude"] > 0 for row in self.run_command("dashboard")["daily"]))
        self.drop_logs()
        self.assertFalse(any(row["claude"] > 0 for row in self.run_command("dashboard")["daily"]))

    def test_projects_reads_local_logs_only_without_quotas_or_ledger_writes(self):
        with self.watch_collect() as collect, mock.patch.object(cli, "fresh_payload", side_effect=AssertionError):
            result = self.run_command("projects")
        self.assert_local_only(collect)
        self.assertEqual([item["tools"] for item in result], [["claude"]])

    def test_projects_follows_log_changes_instead_of_replaying_old_results(self):
        self.assertEqual(len(self.run_command("projects")), 1)
        self.drop_logs()
        self.assertEqual(self.run_command("projects"), [])

    def test_quota_detail_skips_refresh_when_snapshot_is_fresh(self):
        payload = {tool: {} for tool, _ in quota_detail.QUOTA_TOOLS}
        path = os.path.join(self.tokei_home, "last_usage.json")
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(payload, handle)
        self.assertEqual(cli.recent_payload(), payload)
        seen = []
        with mock.patch.object(cli, "fresh_payload", side_effect=AssertionError("不该重新采集")), \
             mock.patch.object(cli.quota_detail, "build_quota_detail",
                               side_effect=lambda data, *args: seen.append(data) or {}), \
             mock.patch.object(cli, "quota_events"):
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(cli.run("quota_detail", "all", self.cache), 0)
        self.assertEqual(seen, [payload])

    def test_quota_detail_refreshes_when_snapshot_is_stale_or_incomplete(self):
        path = os.path.join(self.tokei_home, "last_usage.json")
        payload = {tool: {} for tool, _ in quota_detail.QUOTA_TOOLS}
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(payload, handle)
        self.assertIsNone(cli.recent_payload(now=time.time() + 120))      # 超过一分钟
        with open(path, "w", encoding="utf-8") as handle:
            json.dump({"claude": {}}, handle)
        self.assertIsNone(cli.recent_payload())                           # 缺工具


class MiniMaxLogIdentityTests(unittest.TestCase):
    def test_same_name_same_size_rewrite_is_not_reread(self):
        """模型日志只记文件名/offset：同名同长轮转不会从头再读（10 月审查 P2，现行为）。"""
        with tempfile.TemporaryDirectory() as tmp:
            home = MiniMaxHome(tmp)
            first = log_line("s1", "t1", "MiniMax-M3")
            (home.logs / "runtime-same.log").write_text(first, encoding="utf-8")
            offsets, pending = {}, {}
            minimax.learn_turn_models(str(home.logs), offsets, pending, now=1)
            self.assertEqual(set(pending), {"t1"})
            rewritten = log_line("s1", "t2", "MiniMax-M3")
            self.assertEqual(len(rewritten), len(first))
            (home.logs / "runtime-same.log").write_text(rewritten, encoding="utf-8")
            minimax.learn_turn_models(str(home.logs), offsets, pending, now=2)
            self.assertNotIn("t2", pending)
            self.assertEqual(set(pending), {"t1"})
            self.assertEqual(offsets["runtime-same.log"], len(first))


if __name__ == "__main__":
    unittest.main()
