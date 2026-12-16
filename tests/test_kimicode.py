"""Kimi Code 采集（新采集器 collector.tools.kimicode）：协议 1 与 1.5 的 wire、子代理、根 wire 镜像、账本、目录覆盖和回顾页。"""

import hashlib
import json
import os
import shutil
import sys
import unittest
from datetime import date, datetime
from unittest import mock

_HERE = os.path.dirname(os.path.abspath(__file__))
for _path in (os.path.join(_HERE, "collector"), os.path.dirname(_HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)

from collector.commands import daily, wrapped  # noqa: E402
from collector.commands.inputs import Inputs  # noqa: E402
from collector.core import ledger  # noqa: E402
from collector.core.cache import ToolCache  # noqa: E402
from collector.tools import kimicode  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402

NOW = datetime(2026, 12, 15, 9, 0).astimezone()


def total(usage):
    return usage["in"] + usage["out"] + usage["cr"] + usage["cw"] + usage.get("reason", 0)


def status(timestamp, message_id, usage):
    return {
        "timestamp": timestamp,
        "message": {
            "type": "StatusUpdate",
            "payload": {"message_id": message_id, "token_usage": usage},
        },
    }


def subagent(timestamp, agent_id, message_id, usage):
    return {
        "timestamp": timestamp,
        "message": {
            "type": "SubagentEvent",
            "payload": {
                "agent_id": agent_id,
                "event": status(timestamp, message_id, usage)["message"],
            },
        },
    }


class KimiCodeScanTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.root = self.path("kimi-root")
        os.environ["TOKEI_KIMI_DIR"] = self.root

    def create_session(self):
        project = "/tmp/kimi-project"
        project_hash = hashlib.md5(project.encode("utf-8")).hexdigest()
        session_dir = os.path.join(self.root, "sessions", project_hash, "session-1")
        os.makedirs(session_dir)
        timestamp = NOW.timestamp()
        records = [
            {"type": "metadata", "protocol_version": "1"},
            status(timestamp, "message-1", {"input_other": 100, "output": 20, "input_cache_read": 30,
                                            "input_cache_creation": 5}),
            # 同一个 Agent 范围里相同的消息 ID 是重放
            status(timestamp, "message-1", {"input_other": 999, "output": 999}),
            # 子代理可以合法地拿到同一个供应商消息 ID
            subagent(timestamp, "agent-1", "message-1", {"input_other": 40, "output": 8, "input_cache_read": 10,
                                                         "input_cache_creation": 2}),
            {"timestamp": timestamp, "message": {"type": "StatusUpdate", "payload": {
                "token_usage": {"input_other": 10, "output": 5}}}},
        ]
        wire = os.path.join(session_dir, "wire.jsonl")
        with open(wire, "w", encoding="utf-8") as handle:
            handle.write("\n".join(json.dumps(record) for record in records) + "\n{broken\n")
        with open(os.path.join(self.root, "kimi.json"), "w", encoding="utf-8") as handle:
            json.dump({"work_dirs": [{"path": project, "kaos": "local"}]}, handle)
        return wire, project

    def create_modern_session(self):
        project = "/tmp/kimi-modern-project"
        session_dir = os.path.join(self.root, "sessions", "wd_kimi-modern_deadbeef", "session-modern")
        timestamp_ms = int(NOW.timestamp() * 1000)
        os.makedirs(session_dir)
        with open(os.path.join(session_dir, "state.json"), "w", encoding="utf-8") as handle:
            json.dump({"id": "session-modern", "version": 2, "cwd": project,
                       "agents": {"main": {"type": "main"}, "agent-1": {"type": "sub", "parentAgentId": "main"}}},
                      handle)

        def usage(time_offset, inp, out, cr=0, cw=0, scope="turn"):
            return {"type": "usage.record", "time": timestamp_ms + time_offset, "usageScope": scope,
                    "model": "moonshot/kimi-k3",
                    "usage": {"inputOther": inp, "output": out, "inputCacheRead": cr, "inputCacheCreation": cw}}

        wires = []
        for agent, records in (("main", [usage(1, 100, 20, 30, 5), usage(2, 10, 5, scope="session")]),
                               ("agent-1", [usage(3, 40, 8, 10, 2)])):
            wire = os.path.join(session_dir, "agents", agent, "wire.jsonl")
            os.makedirs(os.path.dirname(wire))
            with open(wire, "w", encoding="utf-8") as handle:
                handle.write("\n".join(json.dumps(record) for record in [
                    {"type": "metadata", "protocol_version": "1.5", "created_at": timestamp_ms}, *records]) + "\n")
            wires.append(wire)
        return tuple(wires), project

    def scan(self):
        return kimicode.scan(self.book, self.ranges, cache_dir=self.cache)

    def cached(self):
        return ToolCache(kimicode.TOOL, kimicode.RULES_VERSION, self.cache, valid_entry=kimicode.valid_entry).load()

    def test_wire_usage_includes_scoped_subagents_and_splits_cache(self):
        _, project = self.create_session()
        result = self.scan()
        with mock.patch.object(kimicode, "read_wire", side_effect=AssertionError("unchanged wire was rescanned")):
            self.assertEqual(self.scan(), result)
        usage = result["ranges"]["all"]
        self.assertEqual((usage["in"], usage["out"], usage["cr"], usage["cw"]), (150, 33, 40, 7))
        self.assertEqual(total(usage), 230)
        self.assertEqual(result["days"]["2026-12-15"]["sessions"], ["session-1"])
        self.assertEqual(usage["models"], [])
        self.assertEqual(usage["cost"], 0)
        self.assertEqual(result["days"]["2026-12-15"]["projects"], [project])
        self.assertEqual(result["days"]["2026-12-15"]["hours"][9], 230)

    def test_missing_source_clears_stale_cache(self):
        self.create_session()
        self.scan()
        shutil.rmtree(self.root)
        self.assertEqual(self.scan()["ranges"]["all"]["in"], 0)
        self.assertEqual(self.cached().files, {})

    def test_protocol_1_5_scans_all_agents_and_counts_shared_session_once(self):
        wires, project = self.create_modern_session()
        result = self.scan()
        usage = result["ranges"]["all"]
        self.assertEqual((usage["in"], usage["out"], usage["cr"], usage["cw"]), (150, 33, 40, 7))
        self.assertEqual(total(usage), 230)
        self.assertEqual(result["days"]["2026-12-15"]["sessions"], ["session-modern"])
        self.assertEqual(usage["sessions"], 1)
        row = {item["model_id"]: item for item in usage["models"]}["moonshot/kimi-k3"]
        self.assertEqual((row["in"], row["out"], row["cr"], row["cw"]), (150, 33, 40, 7))
        files = self.cached().files
        self.assertEqual(len(files), 2)
        for wire in wires:
            self.assertEqual(files[wire]["sid"], "session-modern")
        self.assertEqual(result["days"]["2026-12-15"]["projects"], [project])
        self.assertEqual(result["days"]["2026-12-15"]["hours"][9], 230)

    def _write_root_wire(self, session_dir, records):
        with open(os.path.join(session_dir, "wire.jsonl"), "w", encoding="utf-8") as handle:
            handle.write("\n".join(json.dumps(record) for record in [
                {"type": "metadata", "protocol_version": "1.5"}, *records]) + "\n")

    def _agent_records(self, wires):
        records = []
        for wire in wires:
            with open(wire, encoding="utf-8") as handle:
                for line in handle.read().splitlines():
                    record = json.loads(line)
                    if record.get("type") == "usage.record":
                        records.append(record)
        return records

    def session_dir(self, wires):
        return os.path.dirname(os.path.dirname(os.path.dirname(wires[0])))

    def test_root_wire_mirroring_agent_records_is_counted_once(self):
        wires, _ = self.create_modern_session()
        session_dir = self.session_dir(wires)
        self._write_root_wire(session_dir, self._agent_records(wires))
        result = self.scan()
        # 根 wire 进了缓存，但每条记录都被 agent wire 抵扣掉，总量不变
        self.assertIn(os.path.join(session_dir, "wire.jsonl"), self.cached().files)
        self.assertEqual(total(result["ranges"]["all"]), 230)

    def test_root_wire_with_own_records_is_not_discarded(self):
        wires, _ = self.create_modern_session()
        mirrored = self._agent_records(wires)
        unique = dict(mirrored[0], usage={"inputOther": 700, "output": 77})
        self._write_root_wire(self.session_dir(wires), [*mirrored, unique])
        # 镜像那几条抵扣掉，根 wire 独有的 777 仍要计入
        self.assertEqual(total(self.scan()["ranges"]["all"]), 230 + 777)

    def test_root_wire_rescanned_when_agent_wires_change(self):
        wires, _ = self.create_modern_session()
        self._write_root_wire(self.session_dir(wires), self._agent_records(wires))
        self.assertEqual(total(self.scan()["ranges"]["all"]), 230)
        # agent wire 被清空后，根 wire 的镜像记录就是唯一来源，必须重算
        with open(wires[0], "w", encoding="utf-8") as handle:
            handle.write(json.dumps({"type": "metadata", "protocol_version": "1.5"}) + "\n")
        self.assertEqual(total(self.scan()["ranges"]["all"]), 230)

    def test_ledger_preserves_usage_sessions_and_projects_after_wire_cleanup(self):
        _, project = self.create_modern_session()
        self.addCleanup(ledger.deactivate)
        ledger_path = os.path.join(self.work, "ledger.json")

        def run():
            book = ledger.Ledger(ledger_path, today=date(2026, 12, 15)).open()
            ledger.activate(book)
            try:
                return self.scan()["ranges"]["all"]
            finally:
                ledger.deactivate()
                with mock.patch.object(ledger, "TODAY_FLUSH_INTERVAL", 0):
                    self.assertIsNone(book.flush())

        first = run()
        with open(ledger_path, encoding="utf-8") as handle:
            stored = json.load(handle)["tools"]["kimicode"]
        self.assertEqual(len(stored), 1)
        stored_day = next(iter(stored.values()))
        self.assertEqual(stored_day["sessions"], ["session-modern"])
        self.assertEqual(stored_day["projects"], [project])

        shutil.rmtree(os.path.join(self.root, "sessions"))
        second = run()
        self.assertEqual(total(second), total(first))
        self.assertEqual(second["sessions"], 1)
        self.assertEqual(self.cached().files, {})

    def test_parser_upgrade_rescans_unchanged_modern_wires(self):
        wires, _ = self.create_modern_session()
        # 上一版口径写下的缓存（版本号不同）整份作废，未变的 wire 也要重读
        old = ToolCache(kimicode.TOOL, kimicode.RULES_VERSION - 1, self.cache, valid_entry=kimicode.valid_entry).load()
        for wire in wires:
            old.put(wire, {"sig": kimicode._signature(wire), "days": {}, "sid": "session-modern"})
        old.save()
        with mock.patch.object(kimicode, "read_wire", wraps=kimicode.read_wire) as parser:
            result = self.scan()
        self.assertEqual(parser.call_count, len(wires))
        self.assertEqual(total(result["ranges"]["all"]), 230)

    def test_tokei_override_precedes_current_and_legacy_homes(self):
        wires, _ = self.create_modern_session()
        other = self.path("other")
        os.environ["KIMI_CODE_HOME"] = other
        os.environ["KIMI_SHARE_DIR"] = other
        self.assertEqual(kimicode.roots(), [os.path.abspath(self.root)])
        found = sorted(path for agents, main in kimicode.wire_groups() for path in agents + ([main] if main else []))
        self.assertEqual(found, sorted(wires))

    def test_daily_and_wrapped_include_kimi_tokens_hours_and_project(self):
        self.create_session()
        result = self.scan()
        self.assertEqual(total(result["ranges"]["all"]), 230)
        inputs = Inputs({"kimicode": result}, {}, {}, date(2026, 12, 15))
        report = daily.build_daily_costs(inputs, "30d")
        review = wrapped.build_wrapped(inputs, "30d")
        self.assertEqual(report["daily"][0]["tokens"], 230)
        self.assertEqual(report["daily"][0]["kimicode"], 0)
        self.assertEqual(review["total_tokens"], 230)
        self.assertEqual(review["hours"][NOW.hour], 230)
        self.assertEqual(review["projects"][0]["name"], "kimi-project")
        self.assertEqual(review["projects"][0]["tokens"], 230)


if __name__ == "__main__":
    unittest.main()
