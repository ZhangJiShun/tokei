"""输出速度与首字延迟（新采集器 collector.core.perf 及各工具）：按请求计时，按「天 × 模型」汇总。"""
import json
import os
import sqlite3
import sys
import unittest
import uuid
from contextlib import closing
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest import mock

_HERE = os.path.dirname(os.path.abspath(__file__))
for _path in (os.path.join(_HERE, "collector"), os.path.dirname(_HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)

from collector.core import ledger, perf  # noqa: E402
from collector.core.models import display_name  # noqa: E402
from collector.tools import claude, codex, deepseek_harness, hermes, opencode, pi, qwencode, zcode  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402
from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift, sync_source_text  # noqa: E402


def summarize(stats):
    return perf.summary(stats, display_name)


class PerfHelperTests(unittest.TestCase):
    def test_samples_are_filtered_and_summed_by_model(self):
        stats = {}
        self.assertTrue(perf.add_sample(stats, "m", 500, 10, 1.0))
        self.assertFalse(perf.add_sample(stats, "m", 5, 10), "输出太少的请求不计")
        self.assertFalse(perf.add_sample(stats, "m", 5000, 0.5), "比 3000 tok/s 还快说明时间戳不可信")
        self.assertFalse(perf.add_sample(stats, "m", 500, 0), "没有时长不计")
        self.assertEqual((stats["m"]["o"], stats["m"]["g"], stats["m"]["n"]), (500, 10.0, 1))

    def test_summary_is_token_weighted_and_ttft_is_a_median(self):
        stats = {}
        perf.add_sample(stats, "claude-opus-5-5", 100, 1, 2.4)
        perf.add_sample(stats, "claude-opus-5-5", 900, 29)   # 一个拿不到首字时间的慢请求
        summary = summarize(stats)
        self.assertEqual(summary["tps"], round(1000 / 30, 1), "按总 token / 总时长，不是平均每个请求的速度")
        self.assertEqual(round(summary["ttft"], 1), 2.4, "一个样本也显示，细分桶插值不出显示精度")
        for seconds in (1.0, 1.1, 60.0, 90.0):
            perf.add_sample(stats, "claude-opus-5-5", 100, 1, seconds)
        summary = summarize(stats)
        self.assertEqual(round(summary["ttft"], 1), 2.4, "排队几十秒的长尾不把典型值拉高")
        self.assertEqual((summary["n"], summary["tn"], summary["o"]), (6, 5, 1400))
        self.assertEqual(sum(summary["th"].values()), 5, "直方图一起给 App，合并多台设备时重算中位数")
        self.assertIn("Opus 5.5", summary["models"], "按显示名汇总，和卡片上的模型行对得上")

    def test_every_ttft_lands_in_a_bucket_within_five_percent(self):
        for seconds in (0.0, 0.03, 0.05, 0.51, 3.0, 37.5, 120.0):
            low, high = perf.bucket_bounds(perf.bucket_of(seconds))
            self.assertTrue(low <= seconds < high or seconds == high, seconds)
            self.assertTrue(high - low <= max(0.05, high * 0.05 / 1.05) + 1e-9, seconds)

    def test_ttft_median_uses_both_middle_samples_for_even_counts(self):
        for values, expected in [([1, 9], 5), ([1, 1, 9, 9], 5), ([1, 2, 9], 2), ([2, 2, 2, 2], 2)]:
            with self.subTest(values=values):
                stats = {}
                for value in values:
                    perf.add_sample(stats, "fixture", 100, 1, value)
                summary = summarize(stats)
                self.assertAlmostEqual(summary["ttft"], expected, delta=expected * 0.03)
                self.assertEqual(summary["tps"], 100, "TTFT aggregation must not change output throughput")
        self.assertIsNone(perf._median({}))

    def test_legacy_bucket_counts_never_exceed_the_request_count(self):
        legacy = {"m": {"o": 400, "g": 4.0, "n": 2, "t": {"9": 2}}}   # 旧的 2.0–2.5 秒粗桶
        self.assertTrue(2.2 <= summarize(legacy)["ttft"] <= 2.4, "按粗桶中点 2.25 秒折进细分桶")
        stale = {"m": {"o": 400, "g": 4.0, "n": 2, "t": {"9": 2}, "th": {"40": 2}}}
        self.assertEqual(summarize(stale)["tn"], 2, "新旧两份计数叠在一起时只认新的")

    def test_ledger_remainder_drops_speed_stats_without_requests(self):
        kept = {"in": 10, "perf": {"m": {"o": 100, "g": 1.0, "n": 1, "t": {"9": 1}}}}
        live = {"in": 10, "perf": {"m": {"o": 100, "g": 1.0, "n": 1, "th": {"40": 1}}}}
        merged = ledger.merge_sources(kept, {"session": live}, "tool")
        self.assertEqual(merged["perf"]["m"]["n"], 1)
        self.assertNotIn("t", merged["perf"]["m"], "旧记录减去现有日志后没有剩下请求，旧分桶不该留下")

    def test_merging_two_sources_adds_everything_up(self):
        a, b = {}, {}
        perf.add_sample(a, "m", 100, 2, 0.5)
        perf.add_sample(b, "m", 300, 4, 3.0)
        merged = perf.merge(perf.merge({}, a), b)
        self.assertEqual((merged["m"]["o"], merged["m"]["g"], merged["m"]["n"]), (400, 6.0, 2))
        self.assertEqual(sum(merged["m"]["th"].values()), 2)


def _line(record):
    return json.dumps(record, separators=(",", ":"))


class CodexPerfTests(CollectorTestCase):
    T0 = datetime(2024, 1, 8, 1, 0, tzinfo=timezone.utc)

    def iso(self, seconds):
        return (self.T0 + timedelta(seconds=seconds)).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"

    def ms(self, seconds):
        return int((self.T0 + timedelta(seconds=seconds)).timestamp() * 1000)

    def request(self, start, total_out, ordinal=None):
        """一个请求：工具结果写入 → 2 秒后开始思考 → 跑一个命令 → 第 12 秒用量落盘，输出 500。"""
        head = {"timestamp": self.iso(start)}
        if ordinal is not None:
            head["ordinal"] = ordinal
        trigger = dict(head, type="response_item",
                       payload={"type": "function_call_output", "call_id": "c", "output": "ok"})
        command = {"timestamp": self.iso(start + 1), "type": "event_msg", "payload": {
            "type": "item_completed", "thread_id": "t", "turn_id": "u",
            "item": {"type": "CommandExecution", "id": "x"},
            "started_at_ms": self.ms(start + 1), "completed_at_ms": self.ms(start + 1)}}
        reasoning = {"timestamp": self.iso(start + 6), "type": "event_msg", "payload": {
            "type": "item_completed", "thread_id": "t", "turn_id": "u",
            "item": {"type": "Reasoning", "id": "r", "content": ["想" * 3000]},
            "started_at_ms": self.ms(start + 2), "completed_at_ms": self.ms(start + 6)}}
        tokens = {"timestamp": self.iso(start + 12), "type": "event_msg", "payload": {
            "type": "token_count", "info": {
                "total_token_usage": {"input_tokens": 1000 * total_out, "cached_input_tokens": 0,
                                      "output_tokens": 500 * total_out, "reasoning_output_tokens": 0},
                "last_token_usage": {"input_tokens": 1000, "cached_input_tokens": 0,
                                     "output_tokens": 500, "reasoning_output_tokens": 0}}}}
        return [_line(trigger), _line(command), _line(reasoning), _line(tokens)]

    def rollout(self, count):
        lines = [_line({"timestamp": self.iso(0), "type": "session_meta",
                        "payload": {"id": "s", "session_id": "s", "cwd": "/tmp/p"}}),
                 _line({"timestamp": self.iso(0), "type": "turn_context",
                        "payload": {"model": "gpt-6-sol", "cwd": "/tmp/p"}})]
        for i in range(count):
            lines += self.request(20 * i + 1, i + 1, ordinal=i if i % 2 else None)
        return lines

    def scan(self):
        return codex.scan(self.book, self.ranges, cache_dir=self.cache)

    def rollout_path(self):
        return Path(self.codex_sessions()) / "2024" / "01" / "08" / "rollout-a.jsonl"

    def test_ttft_runs_from_the_trigger_to_the_first_reasoning_item(self):
        path = self.rollout_path()
        path.parent.mkdir(parents=True)
        path.write_text("\n".join(self.rollout(6)) + "\n", encoding="utf-8")
        summary = self.scan()["ranges"]["all"]["perf"]
        self.assertEqual(summary["n"], 6)
        self.assertEqual(summary["tps"], 50.0, "500 token / 从首字到落盘的 10 秒")
        self.assertEqual(round(summary["ttft"], 1), 2.0, "首字算到第一段思考，工具执行不算")

    def test_an_incremental_read_keeps_the_timing_state(self):
        lines = self.rollout(6)
        path = self.rollout_path()
        path.parent.mkdir(parents=True)
        cut = 2 + 4 * 3 + 2           # 第 4 个请求刚写完工具结果和命令
        path.write_text("\n".join(lines[:cut]) + "\n", encoding="utf-8")
        self.scan()
        path.write_text("\n".join(lines) + "\n", encoding="utf-8")
        summary = self.scan()["ranges"]["all"]["perf"]
        self.assertEqual((summary["n"], summary["tps"]), (6, 50.0))


class ClaudePerfTests(CollectorTestCase):
    def records(self, requests, think=True):
        base = datetime(2026, 12, 15, 9, 0).astimezone()
        rows = []
        for i in range(requests):
            start = base + timedelta(minutes=i)
            user_id, think_id, text_id = (str(uuid.uuid4()) for _ in range(3))
            rows.append({"type": "user", "message": {"role": "user", "content": "继续"},
                         "uuid": user_id, "timestamp": start.isoformat()})
            message = {"id": f"msg-{i}", "model": "claude-opus-5-5",
                       "usage": {"input_tokens": 10, "output_tokens": 400}}
            first = {"type": "assistant", "parentUuid": user_id, "requestId": f"req-{i}",
                     "message": dict(message, content=[{"type": "thinking"}]),
                     "uuid": think_id, "timestamp": (start + timedelta(seconds=2)).isoformat()}
            if think:
                first["thinkingDurationMs"] = 1500
            rows.append(first)
            rows.append({"type": "assistant", "parentUuid": think_id, "requestId": f"req-{i}",
                         "message": dict(message, content=[{"type": "text"}]),
                         "uuid": text_id, "timestamp": (start + timedelta(seconds=6)).isoformat()})
        return rows

    def scan(self, rows):
        path = Path(self.claude_root()) / "project" / "session.jsonl"
        path.parent.mkdir(parents=True)
        path.write_text("\n".join(_line(row) for row in rows) + "\n", encoding="utf-8")
        return claude.scan(self.book, self.ranges, cache_dir=self.cache)

    def test_thinking_duration_gives_first_token_and_generation_time(self):
        summary = self.scan(self.records(5))["ranges"]["all"]["perf"]
        # 思考段 2 秒写入、思考了 1.5 秒 → 第 0.5 秒出首字；第 6 秒结束 → 生成 5.5 秒
        self.assertEqual(summary["n"], 5)
        self.assertEqual(summary["tps"], round(400 / 5.5, 1))
        self.assertEqual(round(summary["ttft"], 1), 0.5)

    def test_without_thinking_timing_speed_is_end_to_end(self):
        summary = self.scan(self.records(5, think=False))["ranges"]["all"]["perf"]
        self.assertEqual(summary["tps"], round(400 / 6, 1), "从用户消息算到最后一段输出")
        self.assertIsNone(summary["ttft"])

    def test_request_start_skips_attachments_written_with_the_reply(self):
        start = datetime(2026, 12, 15, 9, 0).astimezone()
        at = lambda seconds: (start + timedelta(seconds=seconds)).isoformat()  # noqa: E731
        user_id, reminder_id, todo_id = (str(uuid.uuid4()) for _ in range(3))
        message = {"id": "msg-1", "model": "claude-opus-5-5", "usage": {"input_tokens": 10, "output_tokens": 400}}
        # 真实日志的键序：parentUuid 打头，附件行的 type 紧挨着 uuid
        rows = [
            {"parentUuid": None, "isSidechain": False, "type": "user",
             "message": {"role": "user", "content": "继续"}, "uuid": user_id, "timestamp": at(0)},
            {"parentUuid": user_id, "isSidechain": False, "attachment": {"type": "todo_reminder"},
             "type": "attachment", "uuid": reminder_id, "timestamp": at(2)},
            {"parentUuid": reminder_id, "isSidechain": False, "attachment": {"type": "skill_listing"},
             "type": "attachment", "uuid": todo_id, "timestamp": at(2)},
            {"parentUuid": todo_id, "isSidechain": False, "type": "assistant", "requestId": "req-1",
             "message": dict(message, content=[{"type": "thinking"}]),
             "uuid": str(uuid.uuid4()), "timestamp": at(2), "thinkingDurationMs": 1500},
            {"parentUuid": None, "isSidechain": False, "type": "assistant", "requestId": "req-1",
             "message": dict(message, content=[{"type": "text"}]),
             "uuid": str(uuid.uuid4()), "timestamp": at(6)},
        ]
        summary = self.scan(rows)["ranges"]["all"]["perf"]
        self.assertEqual(summary["tn"], 1, "附件和回复同时写入，不能拿它当请求起点")
        self.assertEqual(round(summary["ttft"], 1), 0.5, "从用户消息算起")


class DurationFieldPerfTests(CollectorTestCase):
    """日志自带耗时字段的工具：只能算端到端（含首字等待）。"""

    def test_zcode_uses_the_call_start_and_end(self):
        now_ms = int(datetime(2026, 12, 15, 9, 0).astimezone().timestamp() * 1000)
        db = os.path.join(self.work, "db.sqlite")
        with closing(sqlite3.connect(db)) as connection:
            connection.execute("""CREATE TABLE model_usage (
                id TEXT PRIMARY KEY, session_id TEXT, model_id TEXT,
                input_tokens INTEGER, output_tokens INTEGER, reasoning_tokens INTEGER,
                cache_creation_input_tokens INTEGER, cache_read_input_tokens INTEGER,
                started_at INTEGER, completed_at INTEGER)""")
            connection.execute("INSERT INTO model_usage VALUES (?,?,?,?,?,?,?,?,?,?)",
                               ("r1", "s", "GLM-5.2", 100, 400, 100, 0, 0, now_ms - 4000, now_ms))
            connection.commit()
        days = zcode.read_database(db, self.book)
        summary = summarize(next(iter(days.values()))["perf"])
        self.assertEqual(summary["tps"], 100.0, "输出 400（已含推理）/ 4 秒")

    def test_qwen_requests_produce_no_speed_samples(self):
        # 旧脚本给逐次记录附了 apiDurationMs 计时，却在合并同小时条目时丢掉，实际从未产生速度样本；
        # 新采集器照此不输出速度（docs/collector-spec/qwencode.md），要补上属于口径变更，需单独决定
        from test_qwencode import request_record
        record = request_record("r1", "s1", 1000, output=300, thoughts=100)
        record["apiDurationMs"] = 2000
        entry = qwencode.request_entry(record, self.book)
        self.assertNotIn("gen", entry)
        self.assertNotIn("perf", entry)

    def test_muse_uses_the_model_call_duration(self):
        from test_musecode import MuseCodeScanTests
        case = MuseCodeScanTests()
        case.setUp()
        self.addCleanup(case.doCleanups)
        case.create_session()
        summary = case.scan()["ranges"]["all"]["perf"]
        # 两次调用各 1 秒：(500+50) + (200+10) 个 token
        self.assertEqual((summary["n"], summary["tps"]), (2, 380.0))


class QoderCliPerfTests(CollectorTestCase):
    def test_a_reply_runs_from_the_user_row_to_its_last_line(self):
        from test_qoder_usage import QoderUsageTests
        case = QoderUsageTests()
        case.setUp()
        self.addCleanup(case.doCleanups)
        start = datetime(2026, 12, 15, 9, 0).astimezone()
        rows = [{"type": "user", "timestamp": start.isoformat(), "message": {"role": "user", "content": "看看这个"}}]
        first = case.assistant((start + timedelta(seconds=2)).isoformat(), "m1", "r1", input_tokens=100, output_tokens=400)
        last = case.assistant((start + timedelta(seconds=4)).isoformat(), "m1", "r1", input_tokens=100, output_tokens=400)
        root = case.path("projects")
        case.write_jsonl(os.path.join(root, "project", "session.jsonl"), rows + [first, last])
        summary = case.scan_cli(root)["ranges"]["all"]["perf"]
        self.assertEqual((summary["n"], summary["tps"]), (1, 100.0), "400 token / 用户消息到最后一行的 4 秒")


class DeepSeekHarnessPerfTests(CollectorTestCase):
    def scan(self, events):
        path = Path(self.home) / ".tokei" / "cache" / "dsh-sessions" / "project" / "session.jsonl"
        path.parent.mkdir(parents=True)
        path.write_text("\n".join(json.dumps(item) for item in events) + "\n", encoding="utf-8")
        return deepseek_harness.scan(self.book, self.ranges, cache_dir=self.cache)["ranges"]["all"]["perf"]

    def step(self, start, retry_at=None):
        def event(kind, at, **data):
            return {"type": kind, "time": start + at, "data": {"turn": 1, "step": 1, **data}}
        usage = {"inputTokens": 100, "outputTokens": 500, "reasoningTokens": 300}
        events = [event("step/start", 0),
                  event("assistant/chunk", 800, chunk={"type": "block-start", "index": 0}),
                  event("assistant/chunk", 900, chunk={"type": "block-start", "index": 1})]
        if retry_at is not None:
            events.append(event("llm/retry-started", retry_at))
            events.append(event("assistant/chunk", retry_at + 1_000, chunk={"type": "block-start", "index": 0}))
        end = (retry_at or 0) + 6_000
        return events + [
            event("assistant/chunk", end, chunk={"type": "usage", "usage": usage}),
            event("assistant/chunk", end, chunk={"type": "finish"}),
            event("assistant/message", end + 20, usage=usage,
                  message={"source": {"provider": "deepseek-official", "model": "deepseek-v4-pro"}}),
        ]

    def start(self):
        return int(datetime(2026, 12, 15, 9, 0).astimezone().timestamp() * 1000)

    def test_first_block_and_finish_give_ttft_and_generation_time(self):
        summary = self.scan(self.step(self.start()))
        self.assertEqual((summary["n"], summary["tps"]), (1, 96.2), "含推理的 500 token / 首块到 finish 的 5.2 秒")
        self.assertEqual(round(summary["ttft"], 1), 0.8, "step 开始到第一个内容块")
        self.assertEqual(next(iter(summary["models"].values()))["n"], 1)

    def test_a_retry_restarts_the_clock(self):
        summary = self.scan(self.step(self.start(), retry_at=10_000))
        self.assertEqual(summary["tps"], 100.0, "重试后首块到 finish 是 5 秒")
        self.assertEqual(round(summary["ttft"], 1), 1.0, "TTFT 从重试开始算")


class LogAndDatabasePerfTests(CollectorTestCase):
    def test_hermes_reads_api_call_latency_from_agent_log(self):
        logs = Path(self.home) / ".hermes" / "logs"
        logs.mkdir(parents=True)
        (logs / "agent.log").write_text(
            "2026-06-04 18:03:59,497 INFO [s] agent.conversation_loop: API call #1: "
            "model=grok-4.3 provider=xai-oauth in=17277 out=326 total=17603 latency=5.0s\n"
            "2026-06-04 18:04:10,000 INFO [s] agent.conversation_loop: API call #2: "
            "model=grok-4.3 provider=xai-oauth in=17300 out=5 total=17305 latency=1.0s\n", encoding="utf-8")
        hermes.scan(self.book, self.ranges, cache_dir=self.cache)
        days = hermes.read_log(str(logs / "agent.log"))
        with mock.patch.object(hermes, "read_log", side_effect=AssertionError("reparsed")):
            hermes.scan(self.book, self.ranges, cache_dir=self.cache)
        summary = summarize(days["2026-06-04"])
        self.assertEqual((summary["n"], summary["tps"]), (1, 65.2), "太短的回复不算样本")

    def test_pi_stream_seconds_runs_from_request_to_persist(self):
        self.assertEqual(pi.stream_seconds("2026-06-04T10:00:05.500Z", 1780567200000), 5.5)
        self.assertIsNone(pi.stream_seconds("2026-06-04T10:00:00.100Z", 1780567200000))
        self.assertIsNone(pi.stream_seconds(None, 1780567200000))

    def test_opencode_steps_restart_after_the_previous_step(self):
        connection = sqlite3.connect(":memory:")
        self.addCleanup(connection.close)
        connection.execute("CREATE TABLE message (id TEXT, data TEXT)")
        connection.execute("CREATE TABLE part (message_id TEXT, time_created INTEGER, data TEXT)")
        connection.execute("INSERT INTO message VALUES ('m1', ?)",
                           (json.dumps({"role": "assistant", "time": {"created": 1000}}),))
        parts = [
            (1000, {"type": "step-start"}),
            (3000, {"type": "reasoning", "time": {"start": 3000}}),
            (3500, {"type": "text", "time": {"start": 3500}}),
            (7000, {"type": "step-finish", "tokens": {"output": 300, "reasoning": 100}}),
            (9000, {"type": "step-start"}),
            (9500, {"type": "text", "time": {"start": 9500}}),
            (11500, {"type": "step-finish", "tokens": {"output": 200, "reasoning": 0}}),
        ]
        connection.executemany("INSERT INTO part VALUES ('m1', ?, ?)", [(at, json.dumps(data)) for at, data in parts])
        timing = opencode.step_timing(connection, {"message", "part"})
        self.assertEqual(timing["m1"], [(4.0, 2.0, 400), (2.0, 2.5, 200)])

    def test_opencode_v2_uses_the_stream_end_without_counting_migrated_steps_twice(self):
        start = int(datetime(2026, 12, 15, 9, 0).astimezone().timestamp() * 1000)
        v2 = {
            "model": {"id": "gpt-5.5", "providerID": "openai"},
            "tokens": {"output": 300, "reasoning": 100},
            "time": {"created": start, "firstToken": start + 1200, "streamed": start + 5200,
                     "completed": start + 95200},
        }
        partial = {**v2, "time": {"created": start, "firstToken": start + 1200}}
        failed = {**v2, "error": {"type": "provider"}}
        legacy = {"role": "assistant", "modelID": "gpt-5.5", "time": {"created": start}, "tokens": {"output": 999}}
        legacy_parts = [
            (start, {"type": "step-start"}),
            (start + 1300, {"type": "text", "time": {"start": start + 1300}}),
            (start + 3300, {"type": "step-finish", "tokens": {"output": 999}}),
        ]
        path = os.path.join(self.work, "opencode.db")
        with closing(sqlite3.connect(path)) as connection, connection:
            connection.executescript("""
                CREATE TABLE session_message (id TEXT, session_id TEXT, type TEXT, time_created INTEGER, data TEXT);
                CREATE TABLE message (id TEXT, session_id TEXT, time_created INTEGER, data TEXT);
                CREATE TABLE part (message_id TEXT, time_created INTEGER, data TEXT);
            """)
            connection.executemany(
                "INSERT INTO session_message VALUES (?, 's', 'assistant', ?, ?)",
                [(name, start, json.dumps(record)) for name, record in
                 (("m", v2), ("partial", partial), ("failed", failed))])
            connection.execute("INSERT INTO message VALUES ('m', 's', ?, ?)", (start, json.dumps(legacy)))
            connection.executemany("INSERT INTO part VALUES ('m', ?, ?)",
                                   [(at, json.dumps(data)) for at, data in legacy_parts])
        days, ids = opencode.read_database(path, self.book)
        self.assertEqual(sorted(ids), ["failed", "m", "partial"])
        day = next(iter(days.values()))
        self.assertEqual(day["out"], 900)
        summary = summarize(day["perf"])
        self.assertEqual((summary["n"], summary["o"], summary["g"], summary["tps"]), (1, 400, 4.0, 100.0))
        self.assertEqual(round(summary["ttft"], 1), 1.2)
        self.assertEqual(next(iter(summary["models"].values()))["n"], 1)


class PerfStatMergeSwiftTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_devices_merge_by_recomputing_the_averages(self):
        result = run_swift_check(
            [
                SRC / "Model.swift",
                SRC / "L10n.swift",
                SWIFT_TESTS_DIR / "PerfStatMergeCheck.swift",
            ]
        )
        self.assertIn("perf stat merge checks passed", result.stdout)

    def test_every_range_with_perf_merges_it_across_devices(self):
        import re
        root = Path(__file__).resolve().parents[1]
        model = (root / "Tokei/Sources/Tokei/Model.swift").read_text(encoding="utf-8")
        sync = sync_source_text()
        with_perf = {match.group(1) for match in re.finditer(
            r"struct (\w+)Range: Codable \{(?:(?!\nstruct ).)*?var perf: PerfStat\?", model, re.S)}
        self.assertTrue({"Claude", "Codex", "Hermes", "TokenUsage"} <= with_perf)
        for name in with_perf:
            body = re.search(r"extension " + name + r"Range: SyncAbsorbing \{.*?\n\}\n", sync, re.S)
            self.assertIsNotNone(body, name)
            self.assertIn("perf = PerfStat.merged(perf, o.perf)", body.group(0), name)


class UsageDecodeStackTests(unittest.TestCase):
    def test_app_decodes_usage_only_on_the_big_stack_thread(self):
        # Usage 的解码栈帧会超过 GCD 工作线程 512 KB 的栈：在后台队列里直接解码会崩溃
        root = Path(__file__).resolve().parents[1] / "Tokei/Sources/Tokei"
        offenders = [path.name for path in root.glob("*.swift")
                     if path.name != "Model.swift"
                     and "decode(Usage.self" in path.read_text(encoding="utf-8")]
        self.assertEqual(offenders, [], "请改用 Usage.decode(from:)")


if __name__ == "__main__":
    unittest.main()
