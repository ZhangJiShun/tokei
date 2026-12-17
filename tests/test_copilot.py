"""Copilot CLI 采集（collector.tools.copilot）：镜像去重、数据库与 JSON 取舍、通用用量行、会话汇总优先、账本口径升级。"""
import json, os, sqlite3, sys, unittest
import unittest.mock as mock
from datetime import date, datetime, timedelta
import contextlib
closing = contextlib.closing
HERE = os.path.dirname(os.path.abspath(__file__))
for entry in (os.path.join(HERE, "collector"), os.path.dirname(HERE)):
    if entry not in sys.path:
        sys.path.insert(0, entry)

from collector.commands import daily  # noqa: E402
from collector.commands.inputs import Inputs  # noqa: E402
from collector.core import ledger  # noqa: E402
from collector.core.cache import ToolCache  # noqa: E402
from collector.tools import copilot  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402

NOW = datetime(2026, 12, 15, 9, 0).astimezone()
SCHEMA = """
    CREATE TABLE sessions(id TEXT, cwd TEXT);
    CREATE TABLE assistant_usage_events(
        session_id TEXT, model TEXT, input_tokens INTEGER, output_tokens INTEGER,
        cache_read_tokens INTEGER, cache_write_tokens INTEGER, reasoning_tokens INTEGER, created_at TEXT);
"""
EVENT_INSERT = "INSERT INTO assistant_usage_events VALUES (?, ?, ?, ?, ?, ?, ?, ?)"
SENTINEL = "PRIVATE_COPILOT_TEST_SENTINEL"
ARCHIVED_DAY, LIVE_DAY = "2026-12-12", "2026-12-15"
def stamp(moment):
    return moment.astimezone().isoformat().replace("+00:00", "Z")
def all_tokens(bucket):
    return sum(bucket[k] for k in ("in", "out", "cr", "cw")) + bucket.get("reason", 0)


def dump_json(path, doc):
    with open(path, "w", encoding="utf-8") as out:
        json.dump(doc, out)
def load_json(path):
    with open(path, encoding="utf-8") as src:
        return json.load(src)
def duplicate_file(src, dst):
    with open(src, "rb") as source, open(dst, "wb") as target:
        target.write(source.read())


class CopilotCase(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.root = self.path("copilot-root")
        os.makedirs(self.root)
        os.environ["TOKEI_COPILOT_DIR"] = self.root

    def scan(self):
        return copilot.scan(self.book, self.ranges, cache_dir=self.cache)

    def cached(self):
        store = ToolCache(copilot.TOOL, copilot.RULES_VERSION, self.cache, valid_entry=copilot.valid_entry)
        return store.load().files

    @staticmethod
    def session_ids(result):
        return {sid for day in result["days"].values() for sid in day["sessions"]}

    @staticmethod
    def by_project(result):
        """{项目路径: 各天 token 合计}。"""
        sums = {}
        for per_day in result["project_usage_days"].values():
            for where, entry in per_day.items():
                sums[where] = sums.get(where, 0) + entry["tokens"]
        return sums

    def project_sum(self, result):
        return sum(self.by_project(result).values())

    def make_db(self, name="usage.db", events=(), sessions=()):
        path = os.path.join(self.root, name)
        with closing(sqlite3.connect(path)) as conn:
            conn.executescript(SCHEMA)
            conn.executemany("INSERT INTO sessions VALUES (?, ?)", sessions)
            conn.executemany(EVENT_INSERT, events)
            conn.commit()
        return path

    def put_lines(self, name, records):
        path = os.path.join(self.root, name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as out:
            out.write("".join(json.dumps(r) + "\n" for r in records))
        return os.path.abspath(path)

    def put_session(self, sid, started, closing_data):
        start = {"type": "session.start", "data": {"sessionId": sid, "startTime": started,
                                                   "context": {"cwd": "/tmp/copilot-project"}}}
        chatter = {"type": "assistant.message", "data": {"content": SENTINEL}}
        end = {"type": "session.shutdown", "data": closing_data}
        return self.put_lines(os.path.join("session-state", sid, "events.jsonl"), [start, chatter, end])

    def closing_summary(self, premium=2):
        usage = {"inputTokens": 100, "outputTokens": 20, "reasoningTokens": 7}
        return {"sessionStartTime": stamp(NOW), "totalPremiumRequests": premium,
                "modelMetrics": {"gpt-5-mini": {"usage": usage}}}

    def plain_row(self, identity=None, timestamp=None, **extra):
        row = {"type": "assistant.usage", "sessionId": "generic-session", "timestamp": timestamp or stamp(NOW),
               "cwd": "/synthetic/generic", "model": "gpt-5-mini",
               "usage": {"inputTokens": 100, "outputTokens": 20, "reasoningTokens": 7}}
        if identity is not None:
            row["id"] = identity
        row.update(extra)
        return row

    def scan_with_ledger(self, path, today=date(2026, 12, 15)):
        """带账本扫一遍并落盘，返回扫描结果。"""
        book = ledger.Ledger(path, today=today).open()
        ledger.activate(book)
        try:
            return self.scan()
        finally:
            ledger.deactivate()
            with mock.patch.object(ledger, "TODAY_FLUSH_INTERVAL", 0):
                self.assertIsNone(book.flush())

    def reset_root(self):
        """子测试之间清空环境：重新跑一遍 setUp。"""
        self.setUp()


class ScanBehaviourTests(CopilotCase):
    def test_mirrored_jsonl_is_counted_once_everywhere(self):
        summary = self.closing_summary()
        original = self.put_session("same", summary["sessionStartTime"], summary)
        duplicate_file(original, os.path.join(self.root, "mirror.jsonl"))
        got = self.scan()
        self.assertEqual(got["ranges"]["all"]["out"], 13)
        self.assertEqual(self.session_ids(got), {"same"})
        self.assertEqual(self.project_sum(got), 20)
        self.assertEqual(got["ranges"]["all"]["credits"], 2)
        for name in os.listdir(self.cache):
            with open(os.path.join(self.cache, name), encoding="utf-8", errors="ignore") as src:
                self.assertNotIn(SENTINEL, src.read())
        self.assertEqual(self.scan()["ranges"]["all"]["out"], 13)
    def test_partial_mirrors_with_ids_union_the_distinct_requests(self):
        summary = self.closing_summary()
        main = self.put_session("same", summary["sessionStartTime"], summary)
        with open(main, encoding="utf-8") as src:
            opener = json.loads(src.readline())

        def rewrite(file, ids):
            body = [opener] + [{"id": i, "type": "session.shutdown", "data": summary} for i in ids]
            with open(file, "w", encoding="utf-8") as out:
                out.write("".join(json.dumps(r) + "\n" for r in body))

        rewrite(main, ["request-1", "request-2", "request-2"])
        rewrite(os.path.join(self.root, "mirror.jsonl"), ["request-1", "request-3"])
        got = self.scan()
        total = got["ranges"]["all"]
        self.assertEqual([total["out"], total["reason"], total["credits"]], [39, 21, 6])
        self.assertEqual(self.project_sum(got), 60)

    def test_main_session_without_ids_keeps_repeated_identical_calls(self):
        summary = self.closing_summary()
        main = self.put_session("same", summary["sessionStartTime"], summary)
        duplicate_file(main, os.path.join(self.root, "short-mirror.jsonl"))
        with open(main, "a", encoding="utf-8") as out:
            out.write(json.dumps({"type": "session.shutdown", "data": summary}) + "\n")
        got = self.scan()
        self.assertEqual([got["ranges"]["all"]["out"], got["ranges"]["all"]["credits"]], [26, 4])
        self.assertEqual(self.project_sum(got), 40)

    def test_event_ids_only_dedupe_within_their_own_session(self):
        summary = self.closing_summary()
        for sid in ("one", "two"):
            path = self.put_session(sid, summary["sessionStartTime"], summary)
            with open(path, encoding="utf-8") as src:
                rows = [json.loads(row) for row in src.read().splitlines()]
            rows[-1]["id"] = "same-id-different-session"
            with open(path, "w", encoding="utf-8") as out:
                out.write("".join(json.dumps(r) + "\n" for r in rows))
        got = self.scan()
        self.assertEqual(got["ranges"]["all"]["out"], 26)
        self.assertEqual(self.session_ids(got), {"one", "two"})

    def test_bad_premium_counts_become_zero_and_reasoning_is_split_out(self):
        for premium in ("NaN", "Infinity", -2, 10 ** 1000):  # 非法的高级请求数
            with self.subTest(premium=str(premium)[:20]):
                self.reset_root()
                summary = self.closing_summary(premium)
                self.put_session("one", summary["sessionStartTime"], summary)
                bucket = self.scan()["ranges"]["all"]
                self.assertEqual(bucket["credits"], 0)
                self.assertEqual((bucket["out"], bucket["reason"]), (13, 7))
                json.dumps(bucket["credits"], allow_nan=False)

    def test_sqlite_keeps_per_session_projects_and_sees_wal_only_rows(self):
        path = os.path.join(self.root, "usage.db")
        with closing(sqlite3.connect(path)) as conn:
            conn.executescript(SCHEMA)
            conn.execute("PRAGMA journal_mode=WAL")
            conn.execute("PRAGMA wal_autocheckpoint=0")
            when = stamp(NOW)
            conn.executemany("INSERT INTO sessions VALUES (?, ?)", [("a", "/synthetic/a"), ("b", "/synthetic/b")])
            conn.executemany(EVENT_INSERT, [(sid, "gpt-5-mini", 999, n, 4, 5, 0, when)
                                            for sid, n in (("a", 100), ("b", 200))])
            conn.commit()
            first = self.scan()
            self.assertEqual(self.session_ids(first), {"a", "b"})
            self.assertEqual(self.by_project(first), {"/synthetic/a": 100, "/synthetic/b": 200})
            before = (os.stat(path).st_mtime_ns, os.stat(path).st_size)
            conn.execute(EVENT_INSERT, ("b", "gpt-5-mini", 999, 300, 4, 5, 0, when))
            conn.commit()
            self.assertEqual(before, (os.stat(path).st_mtime_ns, os.stat(path).st_size))  # 新行只在 -wal 里
            self.assertEqual(self.scan()["ranges"]["all"]["out"], 600)
    def test_database_sessions_beat_json_mirrors_but_json_still_backs_up_the_rest(self):
        yesterday = NOW - timedelta(days=1)
        self.make_db("session-store.db", sessions=[(s, "/synthetic/" + s) for s in "ABC"], events=[
            ("A", "model-a", 100, 20, 50, 10, 7, stamp(NOW)),
            ("B", "model-b", 200, 50, 60, 20, 10, stamp(yesterday)),
            # 无效的库记录不能占住 JSON 兜底的 C
            ("C", "invalid-model", 999, 999, 999, 999, 0, "invalid-timestamp")])
        for sid, model, out, think in (("A", "model-a", 20, 7), ("B", "model-b", 50, 10), ("C", "model-c", 40, 8)):
            usage = {"inputTokens": 300, "outputTokens": out, "reasoningTokens": think}
            self.put_lines(os.path.join("session-state", sid, "events.jsonl"),
                           [self.plain_row("json-" + sid, stamp(NOW), sessionId=sid, cwd="/synthetic/" + sid,
                                           model=model, usage=usage)])
        # 旧版本可能已把库和 JSON 重复的数写进账本
        file = os.path.join(self.work, "ledger.json")
        dump_json(file, {"v": 1, "tools": {"copilot": {LIVE_DAY: {
            "in": 0, "out": 999, "cr": 0, "cw": 0, "reason": 0, "cost": 0, "models": {}, "_ledger_version": 6}}}})

        def verify(got):
            bucket = got["ranges"]["all"]
            self.assertEqual(self.session_ids(got), {"A", "B", "C"})
            self.assertEqual([bucket["out"], bucket["reason"], all_tokens(bucket)], [85, 25, 110])
            self.assertEqual(bucket["coverage"], "output_only")
            self.assertEqual({r["model_id"]: all_tokens(r) for r in bucket["models"]},
                             {"model-a": 20, "model-b": 50, "model-c": 40})
            self.assertEqual(self.by_project(got), {"/synthetic/A": 20, "/synthetic/B": 50, "/synthetic/C": 40})
            money = [e["cost"] for per_day in got["project_usage_days"].values() for e in per_day.values()]
            self.assertEqual(sum(money), 0)

        verify(self.scan_with_ledger(file))
        retained = load_json(file)["tools"]["copilot"][LIVE_DAY]
        self.assertEqual([all_tokens(retained), retained["_ledger_version"]], [60, copilot.LEDGER_VERSION])
        with mock.patch.object(copilot, "read_events", side_effect=AssertionError("warm source was rescanned")), \
             mock.patch.object(copilot, "read_database", side_effect=AssertionError("warm source was rescanned")):
            verify(self.scan_with_ledger(file))
    def test_two_names_for_one_database_count_once(self):
        db = os.path.join(self.root, "session-store.db")
        open(db, "w").close()
        os.symlink(db, os.path.join(self.root, "alias.sqlite"))
        os.environ["COPILOT_HOME"] = os.path.join(self.root, ".")  # 同一个目录换个写法
        self.assertEqual(copilot.log_files(), [os.path.realpath(db)])
    def test_assorted_usage_key_spellings_all_read_the_same(self):
        spellings = [{"inputTokens": 100, "outputTokens": 20, "reasoningTokens": 7},
                     {"input_tokens": 100, "output_tokens": 20, "reasoning_tokens": 7},
                     {"prompt_tokens": 100, "completion_tokens": 20, "reasoning_tokens": 7},
                     {"input": 100, "output": 20, "reasoningTokens": 7},
                     {"input": {"inputTokens": 100, "outputTokens": 20, "reasoningTokens": 7}}]
        for usage in spellings:
            with self.subTest(usage=usage):
                self.reset_root()
                self.put_lines("generic.jsonl", [self.plain_row("request", usage=usage)])
                got = self.scan()
                bucket = got["ranges"]["all"]
                self.assertEqual([bucket["in"], bucket["out"], bucket["reason"]], [0, 13, 7])
                self.assertEqual(bucket["cost"], 0)  # 即便有价也不估算：输入不可信
                self.assertEqual(self.session_ids(got), {"generic-session"})
                self.assertEqual(self.project_sum(got), 20)

    def test_data_wrapper_rows_keep_time_project_and_session(self):
        moment = "2026-10-10T23:30:00-05:00"
        usage = {"input_tokens": 100, "output_tokens": 20, "reasoning_tokens": 7,
                 "cache_read_tokens": 3, "cache_write_tokens": 2}
        row = {"type": "assistant.usage", "data": {"requestId": "data-request", "session_id": "data-session",
                                                    "created_at": moment, "workspace": "/synthetic/data",
                                                    "modelId": "gpt-5-mini", "usage": usage}}
        path = self.put_lines("data.jsonl", [row])
        got = self.scan()
        bucket = got["ranges"]["all"]
        self.assertEqual([bucket[k] for k in ("in", "out", "reason", "cr", "cw")], [0, 13, 7, 0, 0])
        self.assertEqual(self.session_ids(got), {"data-session"})
        local_day = datetime.fromisoformat(moment).astimezone().date().isoformat()
        stored = self.cached()[os.path.realpath(path)]["days"][local_day]
        self.assertEqual([stored["_reported_in"], stored["_reported_cr"], stored["_reported_cw"]], [100, 3, 2])
        self.assertEqual(bucket["coverage"], "output_only")
        self.assertEqual(self.by_project(got), {"/synthetic/data": 20})

    def test_top_level_fields_survive_a_missing_or_malformed_data_field(self):
        for junk in (None, [], "not-an-object"):
            with self.subTest(data=junk):
                self.reset_root()
                row = {"type": "usage", "data": junk, "createdAt": stamp(NOW), "session_id": "top-session",
                       "gitRoot": "/synthetic/top", "model_id": "gpt-5-mini", "request_id": "top-request",
                       "input_tokens": 100, "output_tokens": 20, "reasoning_tokens": 7}
                self.put_lines("top.jsonl", [row])
                got = self.scan()
                bucket = got["ranges"]["all"]
                self.assertEqual([bucket["in"], bucket["out"], bucket["reason"]], [0, 13, 7])
                self.assertEqual(self.session_ids(got), {"top-session"})
                self.assertEqual(list(self.by_project(got)), ["/synthetic/top"])

    def test_stable_ids_collapse_mirrors_yet_equal_looking_rows_stay_distinct(self):
        when = stamp(NOW)
        a, b, c = (self.plain_row(i, when) for i in ("one", "two", "three"))
        self.put_lines("a.jsonl", [a, b, b])
        self.put_lines("b.jsonl", [a, c])
        got = self.scan()
        bucket = got["ranges"]["all"]
        self.assertEqual(bucket["out"], 39)
        self.assertEqual(bucket["out"] + bucket["reason"], 60)
        self.assertEqual(self.project_sum(got), 60)

    def test_timestamped_rows_without_ids_union_and_exact_mirrors_keep_multiplicity(self):
        origin = NOW.replace(microsecond=0)
        first = self.plain_row(timestamp=stamp(origin))
        second = self.plain_row(timestamp=stamp(origin + timedelta(seconds=1)))
        # 同一文件里两条无法区分的合法记录仍然是两条
        main = self.put_lines("a.jsonl", [first, first])
        duplicate_file(main, os.path.join(self.root, "mirror.jsonl"))
        self.put_lines("disjoint.jsonl", [second])
        got = self.scan()
        self.assertEqual(got["ranges"]["all"]["out"], 39)
        self.assertEqual(self.project_sum(got), 60)
        self.assertEqual(self.scan()["ranges"]["all"]["out"], 39)
    def test_each_row_keeps_its_own_session_and_project(self):
        rows = [self.plain_row("same-id", sessionId=s, cwd="/synthetic/" + s) for s in ("session-a", "session-b")]
        self.put_lines("multi.jsonl", rows)
        got = self.scan()
        self.assertEqual(self.session_ids(got), {"session-a", "session-b"})
        self.assertEqual(self.by_project(got), {"/synthetic/session-a": 20, "/synthetic/session-b": 20})

    def test_shutdown_summary_overrides_plain_rows_in_its_own_file(self):
        summary = self.closing_summary()
        path = self.put_session("generic-session", summary["sessionStartTime"], summary)
        with open(path, "a", encoding="utf-8") as out:
            out.write(json.dumps(self.plain_row("detail")) + "\n")
        bucket = self.scan()["ranges"]["all"]
        self.assertEqual([bucket[k] for k in ("in", "out", "reason", "credits")], [0, 13, 7, 2])

    def test_shutdown_summary_overrides_other_files_and_other_days_of_the_session(self):
        summary = self.closing_summary()
        self.put_session("generic-session", summary["sessionStartTime"], summary)
        self.put_lines("request-segment.jsonl", [self.plain_row("detail", stamp(NOW - timedelta(days=1)))])
        got = self.scan()
        self.assertEqual(got["ranges"]["all"]["out"], 13)
        self.assertEqual(self.project_sum(got), 20)

    def test_shutdown_lacking_usable_metrics_leaves_the_fallback_visible(self):
        useless = ({}, {"gpt-5-mini": {"usage": {}}}, {"gpt-5-mini": {"usage": {"inputTokens": 999}}},
                   {"gpt-5-mini": {"usage": {"inputTokens": None, "outputTokens": "unavailable"}}})
        for metrics in useless:
            with self.subTest(metrics=metrics):
                self.reset_root()
                closing_row = {"type": "session.shutdown", "data": {
                    "sessionId": "generic-session", "modelMetrics": metrics, "totalPremiumRequests": 2,
                    "sessionStartTime": stamp(NOW)}}
                self.put_lines("usage.jsonl", [self.plain_row("detail"), closing_row])
                bucket = self.scan()["ranges"]["all"]
                self.assertEqual([bucket[k] for k in ("in", "out", "reason", "credits")], [0, 13, 7, 2])

    def test_an_explicit_all_zero_shutdown_is_final(self):
        summary = self.closing_summary()
        summary["modelMetrics"]["gpt-5-mini"]["usage"] = {"inputTokens": 0, "outputTokens": 0}
        self.put_session("generic-session", summary["sessionStartTime"], summary)
        self.put_lines("details.jsonl", [self.plain_row("detail")])
        bucket = self.scan()["ranges"]["all"]
        self.assertEqual([bucket["in"], bucket["out"]], [0, 0])

    def test_reasoning_is_clamped_to_output_and_cost_stays_unpriced(self):
        for reasoning, want in ((7, (13, 7)), (30, (0, 20)), (-1, (20, 0))):
            with self.subTest(reasoning=reasoning):
                self.reset_root()
                summary = self.closing_summary()
                summary["modelMetrics"]["gpt-5-mini"]["usage"]["reasoningTokens"] = reasoning
                self.put_session("one", summary["sessionStartTime"], summary)
                bucket = self.scan()["ranges"]["all"]
                self.assertEqual((bucket["out"], bucket["reason"]), want)
                self.assertEqual(bucket["out"] + bucket["reason"], 20)
                self.assertEqual(bucket["cost"], 0)

    def test_new_accounting_version_fixes_the_live_day_and_spares_archived_days(self):
        summary = self.closing_summary()
        self.put_session("one", summary["sessionStartTime"], summary)
        stale_live = {"in": 100, "out": 20, "cr": 0, "cw": 0, "reason": 7, "cost": 0, "models": {}}
        stale_old = {"in": 999, "cr": 50, "cw": 10, "cost": 4, "out": 500, "reason": 30, "models": {}}
        file = os.path.join(self.work, "ledger.json")
        dump_json(file, {"v": 1, "tools": {"copilot": {LIVE_DAY: stale_live, ARCHIVED_DAY: stale_old}}})
        today = self.scan_with_ledger(file)["ranges"]["today"]
        self.assertEqual((today["out"], today["reason"]), (13, 7))
        kept = load_json(file)["tools"]["copilot"]
        self.assertEqual(kept[LIVE_DAY]["_ledger_version"], copilot.LEDGER_VERSION)
        old = kept[ARCHIVED_DAY]
        self.assertEqual([old["in"], old["cr"], old["cw"], old["cost"]], [0, 0, 0, 0])
        self.assertEqual([old["out"], old["reason"]], [470, 30])
        self.assertEqual(old["out"] + old["reason"], 500)

    def test_sqlite_output_is_split_and_cost_is_left_unpriced(self):
        self.make_db(sessions=[("db-session", "/synthetic/db")],
                     events=[("db-session", "gpt-5-mini", 100, 20, 0, 0, 7, stamp(NOW))])
        got = self.scan()
        bucket = got["ranges"]["all"]
        self.assertEqual([bucket["out"], bucket["reason"], bucket["cost"]], [13, 7, 0])
        self.assertEqual(self.project_sum(got), 20)

    def test_shutdown_metrics_and_premium_requests_feed_the_totals(self):
        began = stamp(NOW)
        usage = {"inputTokens": 1000, "outputTokens": 200, "cacheReadTokens": 50, "cacheWriteTokens": 10,
                 "reasoningTokens": 30}
        path = self.put_session("sess-1", began, {"sessionStartTime": began, "totalPremiumRequests": 2,
                                                  "modelMetrics": {"gpt-5-mini": {"usage": usage}}})
        got = self.scan()
        bucket = got["ranges"]["all"]
        self.assertEqual(self.session_ids(got), {"sess-1"})
        self.assertEqual([bucket[k] for k in ("in", "out", "cr", "cw", "reason")], [0, 170, 0, 0, 30])
        self.assertAlmostEqual(bucket["credits"], 2.0)
        self.assertEqual(len(bucket["models"]), 1)
        self.assertEqual((bucket["coverage"], all_tokens(bucket), bucket["cost"]), ("output_only", 200, 0))
        self.assertEqual(all_tokens(bucket["models"][0]), 200)
        stored = next(iter(self.cached()[os.path.realpath(path)]["days"].values()))
        self.assertEqual([stored["_reported_in"], stored["_reported_cr"], stored["_reported_cw"]], [1000, 50, 10])
        self.assertEqual(list(self.by_project(got)), ["/tmp/copilot-project"])
        with mock.patch.object(copilot, "read_events", side_effect=AssertionError("unchanged session was rescanned")):
            self.scan()
    def test_cache_entry_is_dropped_once_its_file_is_gone(self):
        summary = self.closing_summary()
        path = self.put_session("one", summary["sessionStartTime"], summary)
        self.scan()
        os.unlink(path)
        self.scan()
        self.assertEqual(self.cached(), {})
    def test_public_numbers_carry_output_only_without_raw_fields_or_prices(self):
        summary = self.closing_summary()
        summary["modelMetrics"]["gpt-5-mini"]["usage"].update({"cacheReadTokens": 50, "cacheWriteTokens": 10})
        self.put_session("known", summary["sessionStartTime"], summary)
        shown = self.scan()["ranges"]["all"]
        self.assertEqual(shown["coverage"], "output_only")
        self.assertEqual([shown[k] for k in ("out", "reason", "credits", "sessions")], [13, 7, 2, 1])
        self.assertEqual(all_tokens(shown), 20)
        self.assertEqual([shown[k] for k in ("in", "cr", "cw", "cost")], [0, 0, 0, 0])
        self.assertNotIn("_reported", json.dumps(shown))
        row = shown["models"][0]
        self.assertEqual(all_tokens(row), 20)
        self.assertEqual([row[k] for k in ("pin", "pout", "pcr", "cost")], [0, 0, 0, 0])

    def test_output_only_top_level_event_needs_no_input_count(self):
        self.put_lines("output.jsonl", [{"id": "output-only", "sessionId": "known", "timestamp": stamp(NOW),
                                         "outputTokens": 20, "reasoningTokens": 7, "model": "gpt-5-mini"}])
        bucket = self.scan()["ranges"]["all"]
        self.assertEqual([bucket["out"], bucket["reason"]], [13, 7])

    def test_archived_output_migration_holds_even_against_the_disk_high_water_mark(self):
        history = {}
        for age, version, out in ((2, 0, 20), (3, 5, 13)):
            label = (date(2026, 12, 15) - timedelta(days=age)).isoformat()
            entry = {"in": 100, "cr": 50, "cw": 10, "out": out, "reason": 7, "cost": 0.5,
                     "sessions": ["archived-%d" % age], "_ledger_version": version}
            entry["models"] = {"gpt-5-mini": {k: entry[k] for k in ("in", "cr", "cw", "out", "reason", "cost")}}
            history[label] = entry
        file = os.path.join(self.work, "ledger.json")
        dump_json(file, {"v": 1, "tools": {"copilot": history}})
        got = self.scan_with_ledger(file)  # 没有任何源日志
        self.assertEqual(all_tokens(got["ranges"]["all"]), 40)
        self.assertEqual(got["ranges"]["all"]["sessions"], 2)
        for entry in load_json(file)["tools"]["copilot"].values():
            self.assertEqual([entry[k] for k in ("out", "reason", "in", "cr", "cw", "cost")], [13, 7, 0, 0, 0, 0])
            self.assertEqual(all_tokens(entry["models"]["gpt-5-mini"]), 20)


class DailyCostTests(CopilotCase):
    def rows_for(self, ledger_tools, tools=None):
        feed = Inputs(tools or {}, {"tools": ledger_tools}, {}, date(2026, 12, 15))
        return daily.build_daily_costs(feed, "all")["daily"]

    def test_free_copilot_days_still_show_up(self):
        for activity, tokens in (({"out": 13, "reason": 7}, 20), ({"credits": 2}, 0)):
            with self.subTest(activity=sorted(activity)):
                rows = self.rows_for({"copilot": {LIVE_DAY: {"cost": 0, **activity}}})
                self.assertEqual(len(rows), 1)
                self.assertEqual([rows[0]["copilot"], rows[0]["total"], rows[0]["tokens"]], [0, 0, tokens])
    def test_copilot_spend_joins_the_mixed_total(self):
        claude_days = {"days": {LIVE_DAY: {"in": 100, "out": 50, "cost": 2.5}}}
        rows = self.rows_for({"copilot": {LIVE_DAY: {"out": 20, "cost": 1.25}}}, {"claude": claude_days})
        self.assertEqual(len(rows), 1)
        self.assertEqual([rows[0][k] for k in ("copilot", "claude", "total", "tokens")], [1.25, 2.5, 3.75, 170])
    def test_days_without_copilot_show_zero_for_it(self):
        rows = self.rows_for({"claude": {LIVE_DAY: {"out": 20, "cost": 2.5}}})
        self.assertEqual(len(rows), 1)
        self.assertEqual([rows[0]["copilot"], rows[0]["total"]], [0, 2.5])
    def test_checkpointed_wal_and_odd_path_characters_still_read(self):
        folder = os.path.join(self.root, "dir#with?special")
        os.makedirs(folder)
        db = os.path.join(folder, "session#1?v=2.db")
        conn = sqlite3.connect(db)
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute("CREATE TABLE sessions (id TEXT PRIMARY KEY, cwd TEXT)")
        conn.execute("""CREATE TABLE assistant_usage_events (
            session_id TEXT, model TEXT, input_tokens INTEGER, output_tokens INTEGER,
            cache_read_tokens INTEGER, cache_write_tokens INTEGER, reasoning_tokens INTEGER, created_at TEXT)""")
        conn.execute("INSERT INTO sessions VALUES ('s1', '/synthetic/proj')")
        conn.execute(EVENT_INSERT, ("s1", "gpt-5-mini", 100, 20, 0, 0, 7, "2026-10-10T12:00:00Z"))
        conn.commit()
        conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        conn.close()
        for side in (db + "-wal", db + "-shm"):
            if os.path.exists(side):
                os.unlink(side)
        # 目录只读：普通 mode=ro 打开会想建 -shm 而失败
        os.chmod(folder, 0o500)
        try:
            by_day, sid = copilot.read_database(db)
        finally:
            os.chmod(folder, 0o700)
        self.assertEqual(sid, "s1")
        self.assertEqual(list(next(iter(by_day.values()))["projects"]), ["/synthetic/proj"])
        self.assertEqual(sum(all_tokens(d) for d in by_day.values()), 20)
if __name__ == '__main__':
    raise SystemExit(unittest.main())
