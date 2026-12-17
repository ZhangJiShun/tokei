"""Grok Build 用量：直接测新采集器（collector/tools/grok.py 和统计、回顾、项目足迹三个命令）。

全部在临时 HOME 里跑，日期固定在 2026-12-15（见 tests/collector/rewrite_support.py）。
"""

import json
import os
import sys
import unittest
from datetime import datetime, timedelta
from unittest import mock
from urllib.parse import quote

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "collector"))

from collector.commands import daily, projects, wrapped  # noqa: E402
from collector.commands.inputs import Inputs  # noqa: E402
from collector.core import ledger as ledger_module  # noqa: E402
from collector.core.ledger import Ledger  # noqa: E402
from collector.tools import grok  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402


def write_json(path, payload):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as handle:
        json.dump(payload, handle)


def write_jsonl(path, records, mode="w"):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, mode, encoding="utf-8") as handle:
        for record in records:
            handle.write(json.dumps(record) + "\n")


def usage_line(sid, timestamp, loop, prompt, cached, completion, reasoning):
    return {"ts": timestamp, "msg": "shell.turn.inference_done", "sid": sid,
            "ctx": {"loop_index": loop, "prompt_tokens": prompt, "cached_prompt_tokens": cached,
                    "completion_tokens": completion, "reasoning_tokens": reasoning}}


class GrokUsageTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.root = self.path(".grok")
        self.log = os.path.join(self.root, "logs", "unified.jsonl")
        # 固定的“现在”：2026-12-15 12:00（上海时区），昨天是 12-14
        self.now = datetime(2026, 12, 15, 12, 0).astimezone().replace(microsecond=0)
        self.addCleanup(ledger_module.deactivate)
        # 日志里“太久没收尾的轮次”按当前时钟清理：把时钟钉在固定的“现在”，样本才不随真实日期过期
        patcher = mock.patch.object(grok, "_now", return_value=self.now.timestamp())
        patcher.start()
        self.addCleanup(patcher.stop)

    def scan(self):
        return grok.scan(self.book, self.ranges, cache_dir=self.cache)

    def scan_with_ledger(self):
        book = Ledger(os.path.join(self.work, "ledger.json"), today=self.now.date()).open()
        ledger_module.activate(book)
        try:
            result = self.scan()
        finally:
            ledger_module.deactivate()
        self.assertIsNone(book.flush())
        return result

    def create_session(self, sid, project, timestamp, with_signals=True):
        folder = os.path.join(self.root, "sessions", quote(project, safe=""), sid)
        write_json(os.path.join(folder, "summary.json"), {
            "info": {"id": sid}, "created_at": timestamp, "updated_at": timestamp,
            "current_model_id": "grok-4.5"})
        if with_signals:
            write_json(os.path.join(folder, "signals.json"), {
                "turnCount": 3, "toolCallCount": 2, "sessionDurationSeconds": 60,
                "contextTokensUsed": 1000, "contextWindowTokens": 10000, "latencySampleCount": 2,
                "avgTimeToFirstTokenMs": 500, "avgResponseTimeMs": 1500})
        write_jsonl(os.path.join(folder, "events.jsonl"), [
            {"type": "turn_started"}, {"type": "turn_ended", "outcome": "completed"},
            {"type": "turn_ended", "outcome": "cancelled"}, {"type": "turn_ended", "outcome": "error"}])
        with open(os.path.join(folder, "updates.jsonl"), "w", encoding="utf-8"):
            pass
        return folder

    def inputs(self, result):
        return Inputs({"grok": result}, today=self.now.date())

    def test_real_usage_is_split_deduplicated_incremental_and_old_records_are_ignored(self):
        stamp = self.now.isoformat()
        sid = "019f-test-session"
        self.create_session(sid, "/tmp/grok-project", stamp)
        old_format = {"ts": stamp, "msg": "shell.turn.inference_done", "sid": sid,
                      "ctx": {"loop_index": 0, "model_elapsed_ms": 100}}
        first = usage_line(sid, stamp, 1, 1000, 800, 100, 30)
        second = usage_line(sid, stamp, 2, 500, 100, 50, 10)
        write_jsonl(self.log, [old_format, first, first, second])

        result = self.scan()
        with mock.patch.object(grok, "inference_record",
                               side_effect=AssertionError("unchanged Grok log was reparsed")):
            cached_result = self.scan()
        write_jsonl(self.log, [usage_line(sid, stamp, 3, 200, 150, 20, 5)], mode="a")
        appended = self.scan()

        usage = result["ranges"]["all"]
        self.assertEqual((usage["in"], usage["cr"], usage["out"], usage["reason"]), (600, 900, 110, 40))
        self.assertAlmostEqual(usage["cost"], 0.00237, places=8)
        self.assertEqual([row["cost"] for row in usage["models"]], [usage["cost"]])
        self.assertEqual(usage["usage_calls"], 2)
        self.assertEqual((usage["errors"], usage["cancellations"]), (1, 1))
        self.assertEqual(cached_result["ranges"]["all"]["usage_calls"], 2)
        self.assertEqual(appended["ranges"]["all"]["usage_calls"], 3)

    def test_same_inode_rewrite_invalidates_incremental_cache(self):
        stamp = self.now.isoformat()
        sid = "019f-rewrite-session"
        self.create_session(sid, "/tmp/rewrite", stamp, with_signals=False)
        write_jsonl(self.log, [usage_line(sid, stamp, 1, 1000, 800, 100, 30)])
        first = self.scan()

        before = os.stat(self.log)
        write_jsonl(self.log, [usage_line(sid, stamp, 1, 2000, 700, 200, 40)])
        self.assertEqual(os.stat(self.log).st_size, before.st_size)
        # 两次快速写入可能拿到相同的修改时间：确定性地覆盖这种情况
        os.utime(self.log, ns=(before.st_atime_ns, before.st_mtime_ns))
        second = self.scan()

        self.assertEqual(first["ranges"]["all"]["in"], 200)
        self.assertEqual(second["ranges"]["all"]["in"], 1300)
        self.assertEqual(second["ranges"]["all"]["cr"], 700)
        self.assertEqual(second["ranges"]["all"]["usage_calls"], 1)

    def test_daily_wrapped_and_projects_use_real_usage(self):
        stamp = self.now.isoformat()
        day_key = self.now.date().isoformat()
        sid = "019f-project-session"
        project = "/tmp/grok-build-project"
        self.create_session(sid, project, stamp, with_signals=False)
        write_jsonl(self.log, [usage_line(sid, stamp, 1, 1000, 800, 100, 30)])
        inputs = self.inputs(self.scan())

        daily_all = daily.build_daily_costs(inputs, "all")
        wrapped_all = wrapped.build_wrapped(inputs, "all")
        rows = projects.build_projects(inputs, ports={})

        row = next(item for item in daily_all["daily"] if item["date"] == day_key)
        self.assertEqual((row["g_in"], row["g_cr"], row["g_out"], row["g_reason"]), (200, 800, 70, 30))
        self.assertEqual(row["tokens"], 1100)
        self.assertEqual(wrapped_all["total_tokens"], 1100)
        self.assertEqual(wrapped_all["hours"][self.now.hour], 1100)
        project_row = next(item for item in rows if item["path"] == project)
        self.assertEqual(project_row["sessions"], 1)
        self.assertEqual(project_row["tokens"], 1100)
        self.assertEqual(project_row["top_model"], "Grok 4.5 (Grok Build)")

    def test_cost_flows_to_card_dashboard_wrapped_and_project(self):
        stamp = self.now.isoformat()
        day_key = self.now.date().isoformat()
        sid = "019f-cost-session"
        project = "/tmp/grok-cost-project"
        self.create_session(sid, project, stamp, with_signals=False)
        write_jsonl(self.log, [usage_line(sid, stamp, 1, 2_000_000, 1_000_000, 200_000, 50_000)])
        result = self.scan()
        inputs = self.inputs(result)

        # 这一条请求的提示超过 20 万 token，按 xAI 官方长上下文档位整次 ×2（基础价 3.5 美元）
        expected = 3.5 * 2
        usage = result["ranges"]["all"]
        self.assertAlmostEqual(usage["cost"], expected, places=6)
        self.assertAlmostEqual(usage["models"][0]["cost"], expected, places=6)
        daily_all = daily.build_daily_costs(inputs, "all")
        row = next(item for item in daily_all["daily"] if item["date"] == day_key)
        self.assertEqual(row["grok"], expected)
        self.assertEqual(row["total"], expected)
        model = next(item for item in daily_all["models"] if item["tool"] == "grok")
        self.assertEqual(model["cost"], expected)
        self.assertAlmostEqual(wrapped.build_wrapped(inputs, "all")["total_cost"], expected, places=6)
        project_row = next(item for item in projects.build_projects(inputs, ports={}) if item["path"] == project)
        self.assertAlmostEqual(project_row["cost"], expected, places=6)

    def test_grok_46_uses_high_context_price_at_200k_prompt_tokens(self):
        below_threshold = {"in": 149_999, "cr": 50_000, "out": 10_000, "reason": 0, "calls": 1}
        at_threshold = {"in": 150_000, "cr": 50_000, "out": 10_000, "reason": 0, "calls": 1}

        self.assertAlmostEqual(grok.record_cost(below_threshold, "grok-4.6", self.book), 0.384998, places=8)
        self.assertAlmostEqual(grok.record_cost(at_threshold, "grok-4.6", self.book), 0.77, places=8)

    def test_usage_is_classified_by_inference_timestamp(self):
        yesterday = self.now - timedelta(days=1)
        sid = "019f-cross-day-session"
        self.create_session(sid, "/tmp/cross-day", self.now.isoformat(), with_signals=False)
        write_jsonl(self.log, [
            usage_line(sid, yesterday.isoformat(), 1, 2000, 1000, 200, 50),
            usage_line(sid, self.now.isoformat(), 2, 1000, 800, 100, 30),
        ])
        result = self.scan()

        today, previous = result["ranges"]["today"], result["ranges"]["yesterday"]
        self.assertEqual(today["in"] + today["cr"] + today["out"] + today["reason"], 1100)
        self.assertEqual(previous["in"] + previous["cr"] + previous["out"] + previous["reason"], 2200)

    def test_grok_agent_host_persisted_turn_recovers_card_and_dashboard_usage(self):
        project = os.path.join(self.work, "project")
        sid = "agent-host-session"
        state = os.path.join(self.root, "agent-host", "sessions", sid)
        write_json(os.path.join(state, "meta.json"), {"workspacePaths": [project]})
        counts = {"inputTokens": 1000, "outputTokens": 200, "cachedReadTokens": 700,
                  "cacheCreationTokens": 50, "reasoningTokens": 80, "modelCalls": 4}
        snapshot = {"sessionId": sid, "session": counts, "turns": [{
            "turnId": "completed-turn", "endedAt": self.now.isoformat(), **counts,
            "costUsdTicks": 2_400_000_000, "modelUsage": {"grok-4.7": counts}}]}
        write_json(os.path.join(state, "usage.json"), snapshot)
        # 迁移期间同一份文件会同时出现在两个目录里
        duplicate = os.path.join(self.root, "agent-host-daemon", "sessions", sid)
        write_json(os.path.join(duplicate, "usage.json"), snapshot)

        result = self.scan_with_ledger()
        live = result["ranges"]["today"]
        self.assertEqual(tuple(live[key] for key in ("in", "out", "cr", "cw", "reason")), (250, 120, 700, 50, 80))
        self.assertEqual((live["usage_calls"], live["turns"]), (4, 1))
        self.assertIsNone(live["perf"])
        self.assertAlmostEqual(live["cost"], 0.24)
        day = result["days"][self.now.date().isoformat()]
        self.assertEqual(day["tokens"], 1200)
        self.assertEqual(day["models"]["grok-4.7"]["cw"], 50)
        # 已记账的天到了统计页的逐日明细里
        inputs = self.inputs(result)
        row = next(r for r in daily.build_daily_costs(inputs, "all")["daily"]
                   if r["date"] == self.now.date().isoformat())
        self.assertEqual((row["tokens"], row["g_cw"]), (1200, 50))
        # 用量文件被清掉后，账本里的历史不缩水
        os.remove(os.path.join(state, "usage.json"))
        os.remove(os.path.join(duplicate, "usage.json"))
        retained = self.scan_with_ledger()["ranges"]["today"]
        self.assertEqual(retained["cw"], 50)
        self.assertEqual(retained["usage_calls"], 4)

    def test_saved_turn_speed_pairs_generation_phases_without_tool_or_wait_time(self):
        start = self.now - timedelta(minutes=3)
        sid = "phase-timing-session"
        folder = os.path.join(self.root, "agent-host", "sessions", sid)
        snapshot_path = os.path.join(folder, "usage.json")

        def stamp(seconds):
            return (start + timedelta(seconds=seconds)).isoformat()

        def phase(seconds, before, after, elapsed_ms, pid=17):
            return {"ts": stamp(seconds), "sid": sid, "pid": pid, "msg": "turn.phase_transition",
                    "ctx": {"from": before, "to": after, "phase_elapsed_ms": elapsed_ms}}

        def finished(at):
            return {"ts": stamp(at), "sid": sid, "pid": 17, "msg": "turn.complete",
                    "ctx": {"elapsed_ms": 30500, "ok": True}}

        counts = {"inputTokens": 1200, "outputTokens": 400, "reasoningTokens": 250, "modelCalls": 2}
        turn = {"turnId": "one", "endedAt": stamp(30), **counts, "modelUsage": {"grok-4.7": counts}}
        write_json(snapshot_path, {"sessionId": sid, "turns": [turn]})
        write_jsonl(self.log, [
            phase(2, "waiting_model", "thinking", 2000),
            phase(3, "thinking", "responding", 1000),
            phase(4, "responding", "tool_running", 1000),
            phase(10, "waiting_model", "thinking", 7000, pid=18),
            phase(24, "tool_running", "waiting_model", 20000),
            phase(27, "waiting_model", "thinking", 3000),
            phase(28, "thinking", "responding", 1000),
        ])
        unfinished = self.scan()["ranges"]["all"]
        self.assertEqual((unfinished["out"], unfinished["reason"]), (150, 250))
        self.assertIsNone(unfinished["perf"])

        write_jsonl(self.log, [finished(30.5), finished(30.5)], mode="a")
        result = self.scan()["ranges"]["all"]
        perf = result["perf"]
        self.assertEqual(result["usage_calls"], 2)
        self.assertEqual((perf["o"], perf["g"], perf["n"], perf["tps"]), (400, 5, 2, 80))
        self.assertEqual((perf["estimated"], perf["en"], perf["tn"]), (2, 0, 0))
        self.assertEqual(perf["models"]["Grok 4.7"]["tps"], 80)

        os.remove(self.log)
        retained = self.scan()["ranges"]["all"]
        self.assertEqual(retained["perf"], perf)

        # 同一份时间线里只要有一次请求对不上，就不能用
        wrong_counts = dict(counts, modelCalls=3)
        unmatched = dict(turn, **wrong_counts, modelUsage={"grok-4.7": wrong_counts})
        write_json(snapshot_path, {"sessionId": sid, "turns": [unmatched]})
        result = self.scan()["ranges"]["all"]
        self.assertEqual(result["usage_calls"], 3)
        self.assertIsNone(result["perf"])

    def test_grok_phase_duration_must_agree_with_adjacent_events(self):
        self.assertIsNone(grok._turn_timing([
            (2, "waiting_model", "thinking", 2.0),
            (3, "thinking", "responding", 16.0),
        ], 4, 4000))

    def test_saved_turns_fill_missing_calls_without_recounting_legacy_turns(self):
        midnight = self.now.replace(hour=0, minute=0, second=0)
        sid = "upgraded-session"
        write_jsonl(self.log, [
            usage_line(sid, (midnight - timedelta(seconds=15)).isoformat(), 1, 1000, 500, 100, 20),
            usage_line(sid, (midnight + timedelta(seconds=1)).isoformat(), 1, 600, 300, 50, 10),
        ])
        write_json(os.path.join(self.root, "agent-host", "sessions", sid, "usage.json"), {
            "sessionId": sid, "turns": [
                {"turnId": "covered", "endedAt": midnight.isoformat(), "inputTokens": 1000,
                 "outputTokens": 100, "cachedReadTokens": 500, "modelCalls": 1},
                {"turnId": "partial", "endedAt": (midnight + timedelta(seconds=2)).isoformat(),
                 "inputTokens": 1500, "outputTokens": 150, "cachedReadTokens": 700, "modelCalls": 2}]})
        stats = self.scan()["ranges"]
        self.assertEqual(stats["yesterday"]["usage_calls"], 1)
        self.assertEqual(stats["today"]["usage_calls"], 2)
        self.assertEqual(stats["today"]["in"] + stats["today"]["cr"], 1500)
        self.assertEqual(stats["all"]["usage_calls"], 3)


if __name__ == "__main__":
    unittest.main()
