"""额度周期详情：虚构样本（两个 Claude 账号、Codex 周额度、Grok 月额度、一个对端设备）上的输出
和锚点文件的落盘结果，必须和旧脚本当时的一致。样本由 scripts/make_command_fixtures.py 生成。"""

import copy
import json
import os
import shutil
import tempfile
import time
import unittest
from unittest import mock

from collector.commands import quota_cycles, quota_detail
from test_commands import differences, load

TZ = "Asia/Shanghai"


class FakeEvents:
    def __init__(self, scenario):
        self.scenario = scenario

    def claude_paths(self):
        return list(self.scenario["file_orgs"])

    def claude(self, with_path=False):
        return [tuple(e) if with_path else tuple(e[:4]) for e in self.scenario["claude_events"]]

    def codex(self, spans):
        return [tuple(e) for e in self.scenario["codex_events"]]

    def gemini_entries(self):
        return {}

    gemini_cost = None


class QuotaDetailFixtureTests(unittest.TestCase):
    def setUp(self):
        self.scenario = load("quota_scenario.json")
        self.expected = load("quota_expected.json")
        self.root = tempfile.mkdtemp(prefix="tokei-quota-test-")
        self.saved = {name: os.environ.get(name) for name in ("HOME", "TOKEI_HOME", "TZ", "TOKEI_CLAUDE_ACCOUNTS_FILE")}
        os.environ["TZ"] = TZ
        time.tzset()
        os.environ["HOME"] = self.root
        os.environ["TOKEI_HOME"] = os.path.join(self.root, ".tokei")
        os.environ.pop("TOKEI_CLAUDE_ACCOUNTS_FILE", None)
        self.state = self.write_state()

    def tearDown(self):
        for name, value in self.saved.items():
            if value is None:
                os.environ.pop(name, None)
            else:
                os.environ[name] = value
        time.tzset()
        shutil.rmtree(self.root, ignore_errors=True)

    def write_state(self):
        scenario = self.scenario
        state = os.path.join(self.root, ".tokei")
        sync = os.path.join(state, "sync")
        os.makedirs(sync, exist_ok=True)
        for name, value in (("quota_cycles.json", scenario["anchors"]), ("quota_history.json", scenario["history"]),
                            ("claude_accounts.json", scenario["accounts_file"]),
                            ("config.json", dict(scenario["config"], sync_dir=sync))):
            with open(os.path.join(state, name), "w", encoding="utf-8") as handle:
                json.dump(value, handle)
        for name, value in scenario["peers"].items():
            with open(os.path.join(sync, name), "w", encoding="utf-8") as handle:
                json.dump(value, handle)
        return state

    def run_detail(self):
        scenario = self.scenario
        orgs = {p: v for p, v in scenario["file_orgs"].items()}
        with mock.patch.object(quota_detail, "file_orgs", lambda found, cache_path=None: {p: v for p, v in orgs.items() if p in found}):
            return quota_detail.build_quota_detail(
                copy.deepcopy(scenario["payload"]), scenario["ledger"]["tools"], FakeEvents(scenario), None,
                scenario["config"] | {"sync_dir": os.path.join(self.state, "sync")}, scenario["now"])

    def test_detail_matches_old_output(self):
        result = json.loads(json.dumps(self.run_detail()))
        problems = differences(self.expected["detail"], result, "detail")
        self.assertEqual(problems, [], "\n".join(problems[:20]))

    def test_anchor_file_written_like_old(self):
        self.run_detail()
        with open(os.path.join(self.state, "quota_cycles.json"), encoding="utf-8") as handle:
            written = json.load(handle)
        problems = differences(self.expected["anchors_after"], written, "anchors")
        self.assertEqual(problems, [], "\n".join(problems[:20]))

    def test_sample_covers_accounts_peers_and_partial_days(self):
        detail = self.expected["detail"]
        self.assertEqual(detail["devices"], ["本机", "Air"])
        self.assertTrue(any(c.get("account") for c in detail["cycles"]))
        self.assertTrue(any(c["approx"] for c in detail["cycles"]))
        self.assertTrue(any(c["tool"] == "grok" and c["window"] == "month" for c in detail["cycles"]))

    def test_unreadable_anchor_file_is_never_overwritten(self):
        path = os.path.join(self.state, "quota_cycles.json")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write("{坏的")
        self.run_detail()
        with open(path, encoding="utf-8") as handle:
            self.assertEqual(handle.read(), "{坏的")


class AnchorTests(unittest.TestCase):
    def test_idle_window_drift_is_not_a_cycle(self):
        anchors = {}
        quota_cycles.record_anchor(anchors, "codex", 1000 + 7 * 86400, 0, 1000)
        quota_cycles.record_anchor(anchors, "codex", 1000 + 7 * 86400 + 3000, 0, 2000)
        cycles = quota_cycles.anchor_cycles(anchors, "codex", 52, 2000)
        self.assertEqual(len(cycles), 1)   # 没有消耗也没确认过重置，只展示最新读数

    def test_month_window_start_clamps_to_month_end(self):
        os.environ["TZ"] = TZ
        time.tzset()
        reset = int(time.mktime((2026, 3, 31, 8, 0, 0, 0, 0, -1)))
        start = quota_cycles.cycle_start(reset, "month")
        self.assertEqual(time.strftime("%Y-%m-%d", time.localtime(start)), "2026-02-28")


if __name__ == "__main__":
    unittest.main()
