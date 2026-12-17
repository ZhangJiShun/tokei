"""输出速度与首字延迟（collector.core.perf 及各工具）：逐请求计时，再按"天 × 模型"汇总。"""
import json, os, re, sqlite3, sys, unittest, uuid
import unittest.mock as mock
from contextlib import closing
from datetime import datetime, timezone, timedelta
import pathlib
Path = pathlib.Path
HERE = os.path.dirname(os.path.abspath(__file__))
for entry in (os.path.join(HERE, "collector"), os.path.dirname(HERE)):
    if entry not in sys.path:
        sys.path.insert(0, entry)

from collector.core import ledger, perf  # noqa: E402
from collector.core.models import display_name  # noqa: E402
from collector.tools import claude, codex, deepseek_harness, hermes, opencode, pi, qwencode, zcode  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402
from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift, sync_source_text  # noqa: E402

OPUS = "claude-opus-5-5"
def digest(stats):
    return perf.summary(stats, display_name)
def jsonl(record):
    return json.dumps(record, separators=",:")


def morning_ms():
    return int(datetime(2026, 12, 15, 9, 0).astimezone().timestamp() * 1000)


class SampleMathTests(unittest.TestCase):
    def test_samples_are_filtered_then_summed_per_model(self):
        bag = {}
        self.assertTrue(perf.add_sample(bag, "m", 500, 10, 1.0))
        rejected = [(5, 10, "输出太少的请求不计"),
                    (5000, 0.5, "比 3000 tok/s 还快说明时间戳不可信"),
                    (500, 0, "没有时长不计")]
        for out, secs, why in rejected:
            self.assertFalse(perf.add_sample(bag, "m", out, secs), why)
        self.assertEqual([bag["m"][k] for k in ("o", "g", "n")], [500, 10.0, 1])

    def test_summary_weights_by_tokens_and_ttft_takes_the_median(self):
        bag = {}
        perf.add_sample(bag, OPUS, 100, 1, 2.4)
        perf.add_sample(bag, OPUS, 900, 29)  # 慢请求，拿不到首字时间
        first = digest(bag)
        self.assertEqual(first["tps"], round(1000 / 30, 1), "按总 token / 总时长，不是各请求速度的平均")
        self.assertEqual(round(first["ttft"], 1), 2.4, "只有一个样本也要显示，细分桶不会让它失真")
        for secs in (1.0, 1.1, 60.0, 90.0):
            perf.add_sample(bag, OPUS, 100, 1, secs)
        later = digest(bag)
        self.assertEqual(round(later["ttft"], 1), 2.4, "排队几十秒的长尾不该拉高典型值")
        self.assertEqual([later[k] for k in ("n", "tn", "o")], [6, 5, 1400])
        self.assertEqual(sum(later["th"].values()), 5, "直方图一并交给 App，多设备合并时重算中位数")
        self.assertIn("Opus 5.5", later["models"], "按显示名汇总，才对得上卡片上的模型行")

    def test_each_ttft_falls_in_a_bucket_no_wider_than_five_percent(self):
        for secs in (0.0, 0.03, 0.05, 0.51, 3.0, 37.5, 120.0):
            lo, hi = perf.bucket_bounds(perf.bucket_of(secs))
            self.assertTrue(lo <= secs < hi or secs == hi, secs)
            self.assertLessEqual(hi - lo, max(0.05, hi * 0.05 / 1.05) + 1e-9, secs)

    def test_even_sample_counts_average_the_two_middle_values(self):
        cases = {(1, 9): 5, (1, 1, 9, 9): 5, (1, 2, 9): 2, (2, 2, 2, 2): 2}
        for values, want in cases.items():
            with self.subTest(samples=values):
                bag = {}
                for v in values:
                    perf.add_sample(bag, "fixture", 100, 1, v)
                got = digest(bag)
                self.assertAlmostEqual(got["ttft"], want, delta=want * 0.03)
                self.assertEqual(got["tps"], 100, "首字统计不得影响输出速度")
        self.assertIsNone(perf._median({}))
    def test_old_coarse_buckets_never_inflate_the_request_count(self):
        coarse = {"m": {"o": 400, "g": 4.0, "n": 2, "t": {"9": 2}}}  # 旧的 2.0–2.5 秒粗桶
        self.assertTrue(2.2 <= digest(coarse)["ttft"] <= 2.4, "粗桶按中点 2.25 秒折进细桶")
        both = {"m": {"o": 400, "g": 4.0, "n": 2, "t": {"9": 2}, "th": {"40": 2}}}
        self.assertEqual(digest(both)["tn"], 2, "新旧计数并存时只认新的")

    def test_ledger_leftover_has_no_speed_buckets_when_no_requests_remain(self):
        archived = {"in": 10, "perf": {"m": {"o": 100, "g": 1.0, "n": 1, "t": {"9": 1}}}}
        current = {"in": 10, "perf": {"m": {"o": 100, "g": 1.0, "n": 1, "th": {"40": 1}}}}
        out = ledger.merge_sources(archived, {"session": current}, "tool")
        self.assertEqual(out["perf"]["m"]["n"], 1)
        self.assertNotIn("t", out["perf"]["m"], "旧记录扣掉现有日志后没有剩余请求，旧分桶不该保留")

    def test_two_sources_merge_by_addition(self):
        left, right = {}, {}
        perf.add_sample(left, "m", 100, 2, 0.5)
        perf.add_sample(right, "m", 300, 4, 3.0)
        total = perf.merge(perf.merge({}, left), right)
        self.assertEqual([total["m"][k] for k in ("o", "g", "n")], [400, 6.0, 2])
        self.assertEqual(sum(total["m"]["th"].values()), 2)


class CodexTimingTests(CollectorTestCase):
    ORIGIN = datetime(2024, 1, 8, 1, 0, tzinfo=timezone.utc)

    def stamp(self, secs):
        return (self.ORIGIN + timedelta(seconds=secs)).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"

    def epoch_ms(self, secs):
        return int((self.ORIGIN + timedelta(seconds=secs)).timestamp() * 1000)

    def one_request(self, t, turn_total, ordinal=None):
        """工具结果落盘 → 1 秒后跑命令 → 第 2~6 秒思考 → 第 12 秒用量落盘（输出 500）。"""
        item_done = lambda secs, item, begin, end: {
            "timestamp": self.stamp(secs), "type": "event_msg",
            "payload": {"type": "item_completed", "thread_id": "t", "turn_id": "u", "item": item,
                        "started_at_ms": self.epoch_ms(begin), "completed_at_ms": self.epoch_ms(end)}}
        opener = {"timestamp": self.stamp(t)}
        if isinstance(ordinal, int):
            opener["ordinal"] = ordinal
        opener.update(type="response_item",
                      payload={"type": "function_call_output", "call_id": "c", "output": "ok"})
        run = item_done(t + 1, {"type": "CommandExecution", "id": "x"}, t + 1, t + 1)
        think = item_done(t + 6, {"type": "Reasoning", "id": "r", "content": ["想" * 3000]}, t + 2, t + 6)
        counts = lambda out: {"input_tokens": 1000 if out == 500 else 1000 * turn_total, "cached_input_tokens": 0,
                              "output_tokens": out, "reasoning_output_tokens": 0}
        usage = {"timestamp": self.stamp(t + 12), "type": "event_msg", "payload": {
            "type": "token_count", "info": {"total_token_usage": {**counts(500 * turn_total), "input_tokens": 1000 * turn_total},
                                            "last_token_usage": counts(500)}}}
        return [jsonl(x) for x in (opener, run, think, usage)]

    def whole_rollout(self, n):
        head = [{"timestamp": self.stamp(0), "type": "session_meta",
                 "payload": {"id": "s", "session_id": "s", "cwd": "/tmp/p"}},
                {"timestamp": self.stamp(0), "type": "turn_context",
                 "payload": {"model": "gpt-6-sol", "cwd": "/tmp/p"}}]
        rows = [jsonl(x) for x in head]
        for i in range(n):
            rows.extend(self.one_request(20 * i + 1, i + 1, ordinal=i if i % 2 else None))
        return rows[:]
    def run_scan(self):
        return codex.scan(self.book, self.ranges, cache_dir=self.cache)
    def target(self):
        return Path(self.codex_sessions(), "2024", "01", "08", "rollout-a.jsonl")

    def test_ttft_measures_trigger_to_first_reasoning_item(self):
        dest = self.target()
        dest.parent.mkdir(parents=True)
        dest.write_text("\n".join(self.whole_rollout(6)) + "\n", encoding="utf-8")
        got = self.run_scan()["ranges"]["all"]["perf"]
        self.assertEqual(got["n"], 6)
        self.assertEqual(got["tps"], 50.0, "500 token ÷ 从首字到落盘的 10 秒")
        self.assertEqual(round(got["ttft"], 1), 2.0, "首字算到第一段思考，工具执行时间不计")

    def test_resumed_incremental_read_carries_timing_state(self):
        rows = self.whole_rollout(6)
        dest = self.target()
        dest.parent.mkdir(parents=True)
        boundary = 2 + 4 * 3 + 2  # 第 4 个请求刚写完工具结果和命令
        dest.write_text("\n".join(rows[:boundary]) + "\n", encoding="utf-8")
        self.run_scan()
        dest.write_text("\n".join(rows) + "\n", encoding="utf-8")
        got = self.run_scan()["ranges"]["all"]["perf"]
        self.assertEqual([got["n"], got["tps"]], [6, 50.0])


class ClaudeTimingTests(CollectorTestCase):
    def conversation(self, count, with_thinking=True):
        t0 = datetime(2026, 12, 15, 9, 0).astimezone()
        out = []
        for i in range(count):
            at = t0 + timedelta(minutes=i)
            ask, mid, end = (str(uuid.uuid4()) for _ in range(3))
            out.append({"type": "user", "message": {"role": "user", "content": "继续"},
                        "uuid": ask, "timestamp": at.isoformat()})
            base = {"id": "msg-%d" % i, "model": OPUS, "usage": {"input_tokens": 10, "output_tokens": 400}}
            thinking = {"type": "assistant", "parentUuid": ask, "requestId": "req-%d" % i,
                        "message": {**base, "content": [{"type": "thinking"}]},
                        "uuid": mid, "timestamp": (at + timedelta(seconds=2)).isoformat()}
            if with_thinking:
                thinking["thinkingDurationMs"] = 1500
            reply = {"type": "assistant", "parentUuid": mid, "requestId": "req-%d" % i,
                     "message": {**base, "content": [{"type": "text"}]},
                     "uuid": end, "timestamp": (at + timedelta(seconds=6)).isoformat()}
            out += [thinking, reply]
        return out

    def scan_rows(self, rows):
        dest = Path(self.claude_root(), "project", "session.jsonl")
        dest.parent.mkdir(parents=True)
        dest.write_text("\n".join(jsonl(r) for r in rows) + "\n", encoding="utf-8")
        return claude.scan(self.book, self.ranges, cache_dir=self.cache)
    def test_thinking_duration_splits_first_token_from_generation(self):
        got = self.scan_rows(self.conversation(5))["ranges"]["all"]["perf"]
        # 思考行在第 2 秒落盘、思考了 1.5 秒 → 首字在第 0.5 秒；第 6 秒结束 → 生成用时 5.5 秒
        self.assertEqual(got["n"], 5)
        self.assertEqual(got["tps"], round(400 / 5.5, 1))
        self.assertEqual(round(got["ttft"], 1), 0.5)

    def test_missing_thinking_time_falls_back_to_end_to_end(self):
        got = self.scan_rows(self.conversation(5, with_thinking=False))["ranges"]["all"]["perf"]
        self.assertEqual(got["tps"], round(400 / 6, 1), "从用户消息一直算到最后一段输出")
        self.assertIsNone(got["ttft"])

    def test_attachments_logged_with_the_reply_do_not_start_the_request(self):
        t0 = datetime(2026, 12, 15, 9, 0).astimezone()
        iso = lambda secs: (t0 + timedelta(seconds=secs)).isoformat()  # noqa: E731
        ask, note, listing = (str(uuid.uuid4()) for _ in range(3))
        base = {"id": "msg-1", "model": OPUS, "usage": {"input_tokens": 10, "output_tokens": 400}}
        # 键序照真实日志：parentUuid 在最前，附件行的 type 紧挨 uuid
        rows = (
            {"parentUuid": None, "isSidechain": False, "type": "user",
             "message": {"role": "user", "content": "继续"}, "uuid": ask, "timestamp": iso(0)},
            {"parentUuid": ask, "isSidechain": False, "attachment": {"type": "todo_reminder"},
             "type": "attachment", "uuid": note, "timestamp": iso(2)},
            {"parentUuid": note, "isSidechain": False, "attachment": {"type": "skill_listing"},
             "type": "attachment", "uuid": listing, "timestamp": iso(2)},
            {"parentUuid": listing, "isSidechain": False, "type": "assistant", "requestId": "req-1",
             "message": {**base, "content": [{"type": "thinking"}]},
             "uuid": str(uuid.uuid4()), "timestamp": iso(2), "thinkingDurationMs": 1500},
            {"parentUuid": None, "isSidechain": False, "type": "assistant", "requestId": "req-1",
             "message": {**base, "content": [{"type": "text"}]},
             "uuid": str(uuid.uuid4()), "timestamp": iso(6)},
        )
        got = self.scan_rows(rows)["ranges"]["all"]["perf"]
        self.assertEqual(got["tn"], 1, "附件与回复同时落盘，不能当请求起点")
        self.assertEqual(round(got["ttft"], 1), 0.5, "应从用户消息算起")


class LoggedDurationTests(CollectorTestCase):
    """日志里直接带耗时的工具：只能算端到端，里面含首字等待。"""

    def test_zcode_times_each_call_from_start_to_end(self):
        end_ms = morning_ms()
        path = os.path.join(self.work, "db.sqlite")
        with closing(sqlite3.connect(path)) as conn:
            columns = ["id TEXT PRIMARY KEY", "session_id TEXT", "model_id TEXT", "input_tokens INTEGER",
                       "output_tokens INTEGER", "reasoning_tokens INTEGER",
                       "cache_creation_input_tokens INTEGER", "cache_read_input_tokens INTEGER",
                       "started_at INTEGER", "completed_at INTEGER"]
            conn.execute("CREATE TABLE model_usage (%s)" % ", ".join(columns))
            conn.execute("INSERT INTO model_usage VALUES (?,?,?,?,?,?,?,?,?,?)",
                         ("r1", "s", "GLM-5.2", 100, 400, 100, 0, 0, end_ms - 4000, end_ms))
            conn.commit()
        by_day = zcode.read_database(path, self.book)
        got = digest(next(iter(by_day.values()))["perf"])
        self.assertEqual(got["tps"], 100.0, "输出 400（已含推理）÷ 4 秒")

    def test_qwen_never_yields_speed_samples(self):
        # 旧脚本给逐次记录带了 apiDurationMs，但按小时合并时丢掉，实际从没产出过速度样本；
        # 新采集器沿用这一口径（docs/collector-spec/qwencode.md），要补上得另行决定
        from test_qwencode import request_record as make_request
        raw = make_request("r1", "s1", 1000, output=300, thoughts=100)
        raw["apiDurationMs"] = 2000
        built = qwencode.request_entry(raw, self.book)
        for key in ("gen", "perf"):
            self.assertNotIn(key, built)

    def test_muse_takes_model_call_duration(self):
        from test_musecode import MuseCodeScanTests
        helper = MuseCodeScanTests()
        helper.setUp()
        self.addCleanup(helper.doCleanups)
        helper.create_session()
        got = helper.scan()["ranges"]["all"]["perf"]
        # 两次调用各 1 秒，共 (500+50)+(200+10)=760 个 token
        self.assertEqual([got["n"], got["tps"]], [2, 380.0])


class QoderTimingTests(CollectorTestCase):
    def test_reply_spans_user_row_through_its_last_line(self):
        import test_qoder_usage
        helper = test_qoder_usage.QoderUsageTests()
        helper.setUp()
        self.addCleanup(helper.doCleanups)
        t0 = datetime(2026, 12, 15, 9, 0).astimezone()
        user_row = {"type": "user", "timestamp": t0.isoformat(), "message": {"role": "user", "content": "看看这个"}}
        reply = lambda secs: helper.assistant((t0 + timedelta(seconds=secs)).isoformat(), "m1", "r1",
                                              input_tokens=100, output_tokens=400)
        projects = helper.path("projects")
        helper.write_jsonl(os.path.join(projects, "project", "session.jsonl"), [user_row, reply(2), reply(4)])
        got = helper.scan_cli(projects)["ranges"]["all"]["perf"]
        self.assertEqual([got["n"], got["tps"]], [1, 100.0], "400 token ÷ 用户消息到最后一行的 4 秒")


class DeepSeekTimingTests(CollectorTestCase):
    def scan_events(self, events):
        dest = Path(self.home, ".tokei", "cache", "dsh-sessions", "project", "session.jsonl")
        dest.parent.mkdir(parents=True)
        dest.write_text("\n".join(json.dumps(e) for e in events) + "\n", encoding="utf-8")
        return deepseek_harness.scan(self.book, self.ranges, cache_dir=self.cache)["ranges"]["all"]["perf"]
    def one_step(self, t0, retry_at=None):
        def ev(kind, offset, **data):
            return {"type": kind, "time": t0 + offset, "data": {"turn": 1, "step": 1, **data}}
        usage = {"reasoningTokens": 300, "inputTokens": 100, "outputTokens": 500}
        seq = [ev("step/start", 0),
               ev("assistant/chunk", 800, chunk={"type": "block-start", "index": 0}),
               ev("assistant/chunk", 900, chunk={"type": "block-start", "index": 1})]
        if retry_at is not None:  # 重试：新的首块从重试时刻重新计
            seq += [ev("llm/retry-started", retry_at),
                    ev("assistant/chunk", retry_at + 1_000, chunk={"type": "block-start", "index": 0})]
        finish = (retry_at or 0) + 6_000
        provider = {"source": {"provider": "deepseek-official", "model": "deepseek-v4-pro"}}
        return seq + [ev("assistant/chunk", finish, chunk={"type": "usage", "usage": usage}),
                      ev("assistant/chunk", finish, chunk={"type": "finish"}),
                      ev("assistant/message", finish + 20, usage=usage, message=provider)]

    def test_first_block_and_finish_set_ttft_and_generation_time(self):
        got = self.scan_events(self.one_step(morning_ms()))
        self.assertEqual([got["n"], got["tps"]], [1, 96.2], "含推理的 500 token ÷ 首块到 finish 的 5.2 秒")
        self.assertEqual(round(got["ttft"], 1), 0.8, "从 step 开始到第一个内容块")
        self.assertEqual(next(iter(got["models"].values()))["n"], 1)

    def test_retry_resets_the_clock(self):
        got = self.scan_events(self.one_step(morning_ms(), retry_at=10_000))
        self.assertEqual(got["tps"], 100.0, "重试后首块到 finish 是 5 秒")
        self.assertEqual(round(got["ttft"], 1), 1.0, "首字延迟从重试开始算")


class LogAndDatabaseTimingTests(CollectorTestCase):
    def test_hermes_latency_comes_from_agent_log_api_calls(self):
        folder = Path(self.home, ".hermes", "logs")
        folder.mkdir(parents=True)
        log = folder / "agent.log"
        log.write_text(
            "2026-06-04 18:03:59,497 INFO [s] agent.conversation_loop: API call #1: "
            "model=grok-4.3 provider=xai-oauth in=17277 out=326 total=17603 latency=5.0s\n"
            "2026-06-04 18:04:10,000 INFO [s] agent.conversation_loop: API call #2: "
            "model=grok-4.3 provider=xai-oauth in=17300 out=5 total=17305 latency=1.0s\n", encoding="utf-8")
        hermes.scan(self.book, self.ranges, cache_dir=self.cache)
        parsed = hermes.read_log(str(log))
        with mock.patch.object(hermes, "read_log", side_effect=AssertionError("reparsed")):
            hermes.scan(self.book, self.ranges, cache_dir=self.cache)
        got = digest(parsed["2026-06-04"])
        self.assertEqual([got["n"], got["tps"]], [1, 65.2], "太短的回复不算样本")
    def test_pi_stream_time_is_request_to_persist(self):
        self.assertEqual(pi.stream_seconds("2026-06-04T10:00:05.500Z", 1780567200000), 5.5)
        self.assertIsNone(pi.stream_seconds("2026-06-04T10:00:00.100Z", 1780567200000))
        self.assertIsNone(pi.stream_seconds(None, 1780567200000))
    def test_opencode_each_step_restarts_after_the_last_one_ended(self):
        conn = sqlite3.connect(":memory:")
        self.addCleanup(conn.close)
        conn.execute("CREATE TABLE message (id TEXT, data TEXT)")
        conn.execute("CREATE TABLE part (message_id TEXT, time_created INTEGER, data TEXT)")
        conn.execute("INSERT INTO message VALUES ('m1', ?)",
                     (json.dumps({"role": "assistant", "time": {"created": 1000}}),))
        started = {"type": "step-start"}
        spoke = lambda kind, ms: {"type": kind, "time": {"start": ms}}
        finished = lambda out, thought: {"type": "step-finish", "tokens": {"output": out, "reasoning": thought}}
        timeline = [(1000, started), (3000, spoke("reasoning", 3000)), (3500, spoke("text", 3500)),
                    (7000, finished(300, 100)), (9000, started), (9500, spoke("text", 9500)),
                    (11500, finished(200, 0))]
        conn.executemany("INSERT INTO part VALUES ('m1', ?, ?)", [(ms, json.dumps(d)) for ms, d in timeline])
        steps = opencode.step_timing(conn, {"message", "part"})
        self.assertEqual(steps["m1"], [(4.0, 2.0, 400), (2.0, 2.5, 200)])

    def test_opencode_v2_stream_end_wins_and_migrated_steps_count_once(self):
        t0 = morning_ms()
        v2 = {"model": {"id": "gpt-5.5", "providerID": "openai"},
              "tokens": {"output": 300, "reasoning": 100},
              "time": {"created": t0, "firstToken": t0 + 1200, "streamed": t0 + 5200, "completed": t0 + 95200}}
        unfinished = {**v2, "time": {"created": t0, "firstToken": t0 + 1200}}
        errored = {**v2, "error": {"type": "provider"}}
        migrated = {"role": "assistant", "modelID": "gpt-5.5", "time": {"created": t0}, "tokens": {"output": 999}}
        migrated_parts = [(t0, {"type": "step-start"}),
                          (t0 + 1300, {"type": "text", "time": {"start": t0 + 1300}}),
                          (t0 + 3300, {"type": "step-finish", "tokens": {"output": 999}})]
        path = os.path.join(self.work, "opencode.db")
        with closing(sqlite3.connect(path)) as conn, conn:
            conn.executescript("""
                CREATE TABLE session_message (id TEXT, session_id TEXT, type TEXT, time_created INTEGER, data TEXT);
                CREATE TABLE message (id TEXT, session_id TEXT, time_created INTEGER, data TEXT);
                CREATE TABLE part (message_id TEXT, time_created INTEGER, data TEXT);
            """)
            conn.executemany("INSERT INTO session_message VALUES (?, 's', 'assistant', ?, ?)",
                             [(k, t0, json.dumps(v)) for k, v in
                              (("m", v2), ("partial", unfinished), ("failed", errored))])
            conn.execute("INSERT INTO message VALUES ('m', 's', ?, ?)", (t0, json.dumps(migrated)))
            conn.executemany("INSERT INTO part VALUES ('m', ?, ?)", [(ms, json.dumps(d)) for ms, d in migrated_parts])
        by_day, seen = opencode.read_database(path, self.book)
        self.assertEqual(sorted(seen), ["failed", "m", "partial"])
        day = next(iter(by_day.values()))
        self.assertEqual(day["out"], 3 * 300)  # 三条 v2 记录各 300 输出，迁移来的旧步骤 999 不重复算
        got = digest(day["perf"])
        self.assertEqual([got[k] for k in ("n", "o", "g", "tps")], [1, 400, 4.0, 100.0])
        self.assertEqual(round(got["ttft"], 1), 1.2)
        self.assertEqual(next(iter(got["models"].values()))["n"], 1)


class AppSideMergeTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_swift_merges_devices_by_recomputing_averages(self):
        sources = [SRC / "Model.swift", SRC / "L10n.swift", SWIFT_TESTS_DIR / "PerfStatMergeCheck.swift"]
        outcome = run_swift_check(sources)
        self.assertIn("perf stat merge checks passed", outcome.stdout)

    def test_every_range_type_with_perf_merges_it_across_devices(self):
        repo = Path(__file__).resolve().parents[1]
        model_src = (repo / "Tokei/Sources/Tokei/Model.swift").read_text(encoding="utf-8")
        sync_src = sync_source_text()
        pattern = r"struct (\w+)Span: Codable \{(?:(?!\nstruct ).)*?var speed: SpeedReading\?"
        carriers = {m.group(1) for m in re.finditer(pattern, model_src, re.S)}
        self.assertTrue({"Claude", "Codex", "Hermes", "TokenUsage"} <= carriers)
        for kind in carriers:
            block = re.search(r"extension " + kind + r"Span: SyncAbsorbing \{.*?\n\}\n", sync_src, re.S)
            self.assertIsNotNone(block, kind)
            self.assertIn("speed = SpeedReading.merged(speed, o.speed)", block.group(0), kind)


class UsageDecodeThreadTests(unittest.TestCase):
    def test_usage_is_only_decoded_on_the_large_stack_thread(self):
        # Usage 的解码栈帧超过 GCD 工作线程的 512 KB 栈：放在后台队列里直接解码会崩
        sources = Path(__file__).resolve().parents[1] / "Tokei/Sources/Tokei"
        bad = sorted(f.name for f in sources.glob("*.swift")
                     if f.name != "Model.swift" and "decode(UsageSnapshot.self" in f.read_text(encoding="utf-8"))
        self.assertEqual(bad, [], "请改用 UsageSnapshot.decode(from:)")


if __name__ == '__main__':
    unittest.main()
