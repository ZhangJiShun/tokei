"""Copilot CLI 采集（新采集器 collector.tools.copilot）：镜像去重、数据库与 JSON 的取舍、通用用量行、会话汇总优先、账本口径升级。"""

import json
import os
import sqlite3
import sys
import unittest
from contextlib import closing
from datetime import date, datetime, timedelta, timezone
from unittest import mock

_HERE = os.path.dirname(os.path.abspath(__file__))
for _path in (os.path.join(_HERE, "collector"), os.path.dirname(_HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)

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


def _ts(dt):
    return dt.astimezone().isoformat().replace("+00:00", "Z")


def total(usage):
    return usage["in"] + usage["out"] + usage["cr"] + usage["cw"] + usage.get("reason", 0)


class CopilotBase(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.root = self.path("copilot-root")
        os.makedirs(self.root)
        os.environ["TOKEI_COPILOT_DIR"] = self.root

    def scan(self):
        return copilot.scan(self.book, self.ranges, cache_dir=self.cache)

    def cached(self):
        return ToolCache(copilot.TOOL, copilot.RULES_VERSION, self.cache, valid_entry=copilot.valid_entry).load().files

    @staticmethod
    def sessions(result):
        return {sid for day in result["days"].values() for sid in day["sessions"]}

    @staticmethod
    def projects(result):
        """{项目路径: 全部天的 token 合计}。"""
        found = {}
        for projects in result["project_usage_days"].values():
            for path, value in projects.items():
                found[path] = found.get(path, 0) + value["tokens"]
        return found

    def project_total(self, result):
        return sum(self.projects(result).values())

    def make_db(self, name="usage.db", events=(), sessions=()):
        path = os.path.join(self.root, name)
        with closing(sqlite3.connect(path)) as connection:
            connection.executescript(SCHEMA)
            connection.executemany("INSERT INTO sessions VALUES (?, ?)", sessions)
            connection.executemany("INSERT INTO assistant_usage_events VALUES (?, ?, ?, ?, ?, ?, ?, ?)", events)
            connection.commit()
        return path

    def write_records(self, name, records):
        path = os.path.join(self.root, name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as handle:
            handle.write("\n".join(json.dumps(row) for row in records) + "\n")
        return path

    def write_session(self, sid, start_iso, shutdown_data):
        events = [{"type": "session.start", "data": {"sessionId": sid, "startTime": start_iso,
                                                      "context": {"cwd": "/tmp/copilot-project"}}},
                  {"type": "assistant.message", "data": {"content": "PRIVATE_COPILOT_TEST_SENTINEL"}},
                  {"type": "session.shutdown", "data": shutdown_data}]
        return self.write_records(os.path.join("session-state", sid, "events.jsonl"), events)

    def shutdown(self, premium=2):
        return {"sessionStartTime": _ts(NOW), "totalPremiumRequests": premium,
                "modelMetrics": {"gpt-5-mini": {"usage": {"inputTokens": 100, "outputTokens": 20,
                                                          "reasoningTokens": 7}}}}

    def generic(self, identity=None, timestamp=None, **extra):
        row = {"type": "assistant.usage", "sessionId": "generic-session", "timestamp": timestamp or _ts(NOW),
               "cwd": "/synthetic/generic", "model": "gpt-5-mini",
               "usage": {"inputTokens": 100, "outputTokens": 20, "reasoningTokens": 7}}
        if identity is not None:
            row["id"] = identity
        row.update(extra)
        return row

    def run_with_ledger(self, path, today=date(2026, 12, 15)):
        """带账本扫一遍并落盘，返回扫描结果。"""
        book = ledger.Ledger(path, today=today).open()
        ledger.activate(book)
        try:
            return self.scan()
        finally:
            ledger.deactivate()
            with mock.patch.object(ledger, "TODAY_FLUSH_INTERVAL", 0):
                self.assertIsNone(book.flush())


class CopilotScanTests(CopilotBase):
    def test_mirrored_jsonl_counts_once_in_ranges_and_projects(self):
        data = self.shutdown()
        path = self.write_session("same", data["sessionStartTime"], data)
        with open(path, "rb") as source, open(os.path.join(self.root, "mirror.jsonl"), "wb") as target:
            target.write(source.read())
        result = self.scan()
        self.assertEqual(result["ranges"]["all"]["out"], 13)
        self.assertEqual(self.sessions(result), {"same"})
        self.assertEqual(self.project_total(result), 20)
        self.assertEqual(result["ranges"]["all"]["credits"], 2)
        for name in os.listdir(self.cache):
            with open(os.path.join(self.cache, name), encoding="utf-8", errors="ignore") as handle:
                self.assertNotIn("PRIVATE_COPILOT_TEST_SENTINEL", handle.read())
        self.assertEqual(self.scan()["ranges"]["all"]["out"], 13)

    def test_identified_partial_mirrors_union_distinct_equal_requests(self):
        data = self.shutdown()
        path = self.write_session("same", data["sessionStartTime"], data)
        with open(path, encoding="utf-8") as handle:
            start = json.loads(handle.readline())

        def write(file, ids):
            records = [start] + [{"id": event_id, "type": "session.shutdown", "data": data} for event_id in ids]
            with open(file, "w", encoding="utf-8") as handle:
                handle.write("\n".join(json.dumps(item) for item in records) + "\n")
        write(path, ["request-1", "request-2", "request-2"])
        write(os.path.join(self.root, "mirror.jsonl"), ["request-1", "request-3"])
        result = self.scan()
        usage = result["ranges"]["all"]
        self.assertEqual((usage["out"], usage["reason"], usage["credits"]), (39, 21, 6))
        self.assertEqual(self.project_total(result), 60)

    def test_idless_canonical_session_preserves_repeated_equal_calls(self):
        data = self.shutdown()
        path = self.write_session("same", data["sessionStartTime"], data)
        with open(path, "rb") as source, open(os.path.join(self.root, "short-mirror.jsonl"), "wb") as target:
            target.write(source.read())
        with open(path, "a", encoding="utf-8") as handle:
            handle.write(json.dumps({"type": "session.shutdown", "data": data}) + "\n")
        result = self.scan()
        self.assertEqual(result["ranges"]["all"]["out"], 26)
        self.assertEqual(result["ranges"]["all"]["credits"], 4)
        self.assertEqual(self.project_total(result), 40)

    def test_event_identity_is_scoped_to_session(self):
        data = self.shutdown()
        for sid in ("one", "two"):
            path = self.write_session(sid, data["sessionStartTime"], data)
            with open(path, encoding="utf-8") as handle:
                records = [json.loads(line) for line in handle.read().splitlines()]
            records[-1]["id"] = "same-id-different-session"
            with open(path, "w", encoding="utf-8") as handle:
                handle.write("\n".join(json.dumps(item) for item in records) + "\n")
        result = self.scan()
        self.assertEqual(result["ranges"]["all"]["out"], 26)
        self.assertEqual(self.sessions(result), {"one", "two"})

    def test_invalid_premium_is_finite_nonnegative_and_raw_reasoning_is_normalized(self):
        for premium in ("NaN", "Infinity", -2, 10 ** 1000):
            with self.subTest(premium=str(premium)[:20]):
                self.setUp()
                data = self.shutdown(premium)
                self.write_session("one", data["sessionStartTime"], data)
                day = self.scan()["ranges"]["all"]
                self.assertEqual(day["credits"], 0)
                self.assertEqual((day["out"], day["reason"]), (13, 7))
                json.dumps(day["credits"], allow_nan=False)

    def test_sqlite_keeps_each_session_project_and_observes_wal(self):
        path = os.path.join(self.root, "usage.db")
        with closing(sqlite3.connect(path)) as connection:
            connection.executescript(SCHEMA)
            connection.execute("PRAGMA journal_mode=WAL")
            connection.execute("PRAGMA wal_autocheckpoint=0")
            ts = _ts(NOW)
            connection.executemany("INSERT INTO sessions VALUES (?, ?)", [("a", "/synthetic/a"), ("b", "/synthetic/b")])
            connection.executemany("INSERT INTO assistant_usage_events VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                                   [(sid, "gpt-5-mini", 999, count, 4, 5, 0, ts) for sid, count in (("a", 100), ("b", 200))])
            connection.commit()
            result = self.scan()
            self.assertEqual(self.sessions(result), {"a", "b"})
            self.assertEqual(self.projects(result), {"/synthetic/a": 100, "/synthetic/b": 200})
            signature = (os.stat(path).st_mtime_ns, os.stat(path).st_size)
            connection.execute("INSERT INTO assistant_usage_events VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                               ("b", "gpt-5-mini", 999, 300, 4, 5, 0, ts))
            connection.commit()
            self.assertEqual(signature, (os.stat(path).st_mtime_ns, os.stat(path).st_size))   # 新数据只在 -wal 里
            self.assertEqual(self.scan()["ranges"]["all"]["out"], 600)

    def test_database_sessions_override_json_mirrors_but_keep_independent_fallback(self):
        yesterday = NOW - timedelta(days=1)
        self.make_db("session-store.db", sessions=[(sid, "/synthetic/" + sid) for sid in ("A", "B", "C")], events=[
            ("A", "model-a", 100, 20, 50, 10, 7, _ts(NOW)),
            ("B", "model-b", 200, 50, 60, 20, 10, _ts(yesterday)),
            # 无效的库记录不能占住 JSON 兜底的 C
            ("C", "invalid-model", 999, 999, 999, 999, 0, "invalid-timestamp")])
        for sid, model, output, reason in (("A", "model-a", 20, 7), ("B", "model-b", 50, 10), ("C", "model-c", 40, 8)):
            self.write_records(os.path.join("session-state", sid, "events.jsonl"), [self.generic(
                "json-" + sid, _ts(NOW), sessionId=sid, cwd="/synthetic/" + sid, model=model,
                usage={"inputTokens": 300, "outputTokens": output, "reasoningTokens": reason})])
        # 旧版本可能已经把库和 JSON 重复的数写进了账本
        ledger_path = os.path.join(self.work, "ledger.json")
        old = {"in": 0, "out": 999, "cr": 0, "cw": 0, "reason": 0, "cost": 0, "models": {}, "_ledger_version": 6}
        with open(ledger_path, "w", encoding="utf-8") as handle:
            json.dump({"v": 1, "tools": {"copilot": {"2026-12-15": old}}}, handle)

        def check(result):
            day = result["ranges"]["all"]
            self.assertEqual(self.sessions(result), {"A", "B", "C"})
            self.assertEqual((day["out"], day["reason"], total(day)), (85, 25, 110))
            self.assertEqual(day["coverage"], "output_only")
            self.assertEqual({row["model_id"]: total(row) for row in day["models"]},
                             {"model-a": 20, "model-b": 50, "model-c": 40})
            self.assertEqual(self.projects(result), {"/synthetic/A": 20, "/synthetic/B": 50, "/synthetic/C": 40})
            self.assertEqual(sum(value["cost"] for projects in result["project_usage_days"].values()
                                 for value in projects.values()), 0)

        check(self.run_with_ledger(ledger_path))
        with open(ledger_path, encoding="utf-8") as handle:
            kept = json.load(handle)["tools"]["copilot"]["2026-12-15"]
        self.assertEqual((total(kept), kept["_ledger_version"]), (60, copilot.LEDGER_VERSION))
        with mock.patch.object(copilot, "read_events", side_effect=AssertionError("warm source was rescanned")), \
             mock.patch.object(copilot, "read_database", side_effect=AssertionError("warm source was rescanned")):
            check(self.run_with_ledger(ledger_path))

    def test_physical_database_aliases_are_counted_once(self):
        db = os.path.join(self.root, "session-store.db")
        open(db, "w").close()
        alias = os.path.join(self.root, "alias.sqlite")
        os.symlink(db, alias)
        os.environ["COPILOT_HOME"] = os.path.join(self.root, ".")   # 同一目录换个写法
        self.assertEqual(copilot.log_files(), [os.path.realpath(db)])

    def test_generic_nested_usage_aliases_without_shutdown(self):
        variants = [{"inputTokens": 100, "outputTokens": 20, "reasoningTokens": 7},
                    {"input_tokens": 100, "output_tokens": 20, "reasoning_tokens": 7},
                    {"prompt_tokens": 100, "completion_tokens": 20, "reasoning_tokens": 7},
                    {"input": 100, "output": 20, "reasoningTokens": 7},
                    {"input": {"inputTokens": 100, "outputTokens": 20, "reasoningTokens": 7}}]
        for usage in variants:
            with self.subTest(usage=usage):
                self.setUp()
                self.write_records("generic.jsonl", [self.generic("request", usage=usage)])
                result = self.scan()
                day = result["ranges"]["all"]
                self.assertEqual((day["in"], day["out"], day["reason"]), (0, 13, 7))
                self.assertEqual(day["cost"], 0)    # 即使有价也不估算（输入不可信）
                self.assertEqual(self.sessions(result), {"generic-session"})
                self.assertEqual(self.project_total(result), 20)

    def test_generic_data_usage_keeps_timestamp_project_and_session(self):
        ts = "2026-10-10T23:30:00-05:00"
        row = {"type": "assistant.usage", "data": {
            "requestId": "data-request", "session_id": "data-session", "created_at": ts,
            "workspace": "/synthetic/data", "modelId": "gpt-5-mini",
            "usage": {"input_tokens": 100, "output_tokens": 20, "reasoning_tokens": 7, "cache_read_tokens": 3,
                      "cache_write_tokens": 2}}}
        path = self.write_records("data.jsonl", [row])
        result = self.scan()
        day = result["ranges"]["all"]
        self.assertEqual((day["in"], day["out"], day["reason"], day["cr"], day["cw"]), (0, 13, 7, 0, 0))
        self.assertEqual(self.sessions(result), {"data-session"})
        expected_day = datetime.fromisoformat(ts).astimezone().date().isoformat()
        cached_day = self.cached()[os.path.realpath(path)]["days"][expected_day]
        self.assertEqual((cached_day["_reported_in"], cached_day["_reported_cr"], cached_day["_reported_cw"]), (100, 3, 2))
        self.assertEqual(day["coverage"], "output_only")
        self.assertEqual(self.projects(result), {"/synthetic/data": 20})

    def test_generic_top_level_fields_survive_missing_or_non_dict_data(self):
        for malformed_data in (None, [], "not-an-object"):
            with self.subTest(data=malformed_data):
                self.setUp()
                row = {"type": "usage", "data": malformed_data, "createdAt": _ts(NOW), "session_id": "top-session",
                       "gitRoot": "/synthetic/top", "model_id": "gpt-5-mini", "request_id": "top-request",
                       "input_tokens": 100, "output_tokens": 20, "reasoning_tokens": 7}
                self.write_records("top.jsonl", [row])
                result = self.scan()
                day = result["ranges"]["all"]
                self.assertEqual((day["in"], day["out"], day["reason"]), (0, 13, 7))
                self.assertEqual(self.sessions(result), {"top-session"})
                self.assertEqual(list(self.projects(result)), ["/synthetic/top"])

    def test_generic_stable_ids_deduplicate_mirrors_but_keep_equal_distinct_rows(self):
        ts = _ts(NOW)
        one, two, three = [self.generic(identity, ts) for identity in ("one", "two", "three")]
        self.write_records("a.jsonl", [one, two, two])
        self.write_records("b.jsonl", [one, three])
        result = self.scan()
        usage = result["ranges"]["all"]
        self.assertEqual(usage["out"], 39)
        self.assertEqual(usage["out"] + usage["reason"], 60)
        self.assertEqual(self.project_total(result), 60)

    def test_idless_timestamped_segments_union_and_exact_mirror_multiplicity_is_preserved(self):
        base = NOW.replace(microsecond=0)
        one = self.generic(timestamp=_ts(base))
        two = self.generic(timestamp=_ts(base + timedelta(seconds=1)))
        # 同一个文件里两条无法区分的合法记录仍是两条
        a = self.write_records("a.jsonl", [one, one])
        with open(a, "rb") as source, open(os.path.join(self.root, "mirror.jsonl"), "wb") as target:
            target.write(source.read())
        self.write_records("disjoint.jsonl", [two])
        result = self.scan()
        self.assertEqual(result["ranges"]["all"]["out"], 39)
        self.assertEqual(self.project_total(result), 60)
        self.assertEqual(self.scan()["ranges"]["all"]["out"], 39)

    def test_generic_records_keep_per_row_session_and_project(self):
        rows = [self.generic("same-id", sessionId=sid, cwd="/synthetic/" + sid) for sid in ("session-a", "session-b")]
        self.write_records("multi.jsonl", rows)
        result = self.scan()
        self.assertEqual(self.sessions(result), {"session-a", "session-b"})
        self.assertEqual(self.projects(result), {"/synthetic/session-a": 20, "/synthetic/session-b": 20})

    def test_authoritative_shutdown_wins_over_generic_rows_in_same_file(self):
        data = self.shutdown()
        path = self.write_session("generic-session", data["sessionStartTime"], data)
        with open(path, "a", encoding="utf-8") as handle:
            handle.write(json.dumps(self.generic("detail")) + "\n")
        day = self.scan()["ranges"]["all"]
        self.assertEqual((day["in"], day["out"], day["reason"], day["credits"]), (0, 13, 7, 2))

    def test_authoritative_shutdown_wins_across_files_and_all_days_of_session(self):
        data = self.shutdown()
        self.write_session("generic-session", data["sessionStartTime"], data)
        self.write_records("request-segment.jsonl", [self.generic("detail", _ts(NOW - timedelta(days=1)))])
        result = self.scan()
        self.assertEqual(result["ranges"]["all"]["out"], 13)
        self.assertEqual(self.project_total(result), 20)

    def test_shutdown_without_usable_model_metrics_does_not_hide_fallback(self):
        for metrics in ({}, {"gpt-5-mini": {"usage": {}}}, {"gpt-5-mini": {"usage": {"inputTokens": 999}}},
                        {"gpt-5-mini": {"usage": {"inputTokens": None, "outputTokens": "unavailable"}}}):
            with self.subTest(metrics=metrics):
                self.setUp()
                self.write_records("usage.jsonl", [
                    self.generic("detail"),
                    {"type": "session.shutdown", "data": {"sessionId": "generic-session", "modelMetrics": metrics,
                                                          "totalPremiumRequests": 2, "sessionStartTime": _ts(NOW)}}])
                day = self.scan()["ranges"]["all"]
                self.assertEqual((day["in"], day["out"], day["reason"], day["credits"]), (0, 13, 7, 2))

    def test_explicit_zero_shutdown_is_authoritative(self):
        data = self.shutdown()
        data["modelMetrics"]["gpt-5-mini"]["usage"] = {"inputTokens": 0, "outputTokens": 0}
        self.write_session("generic-session", data["sessionStartTime"], data)
        self.write_records("details.jsonl", [self.generic("detail")])
        usage = self.scan()["ranges"]["all"]
        self.assertEqual((usage["in"], usage["out"]), (0, 0))

    def test_raw_reasoning_is_clamped_and_ambiguous_cost_is_deferred(self):
        for reasoning, expected in ((7, (13, 7)), (30, (0, 20)), (-1, (20, 0))):
            with self.subTest(reasoning=reasoning):
                self.setUp()
                data = self.shutdown()
                data["modelMetrics"]["gpt-5-mini"]["usage"]["reasoningTokens"] = reasoning
                self.write_session("one", data["sessionStartTime"], data)
                day = self.scan()["ranges"]["all"]
                self.assertEqual((day["out"], day["reason"]), expected)
                self.assertEqual(day["out"] + day["reason"], 20)
                self.assertEqual(day["cost"], 0)

    def test_accounting_version_corrects_old_live_day_but_keeps_archived_days(self):
        data = self.shutdown()
        self.write_session("one", data["sessionStartTime"], data)
        current, archived = "2026-12-15", "2026-12-12"
        old = {"in": 100, "out": 20, "cr": 0, "cw": 0, "reason": 7, "cost": 0, "models": {}}
        history = {"in": 999, "cr": 50, "cw": 10, "cost": 4, "out": 500, "reason": 30, "models": {}}
        ledger_path = os.path.join(self.work, "ledger.json")
        with open(ledger_path, "w", encoding="utf-8") as handle:
            json.dump({"v": 1, "tools": {"copilot": {current: old, archived: history}}}, handle)
        result = self.run_with_ledger(ledger_path)
        day = result["ranges"]["today"]
        self.assertEqual((day["out"], day["reason"]), (13, 7))
        with open(ledger_path, encoding="utf-8") as handle:
            stored = json.load(handle)["tools"]["copilot"]
        self.assertEqual(stored[current]["_ledger_version"], copilot.LEDGER_VERSION)
        archived_day = stored[archived]
        self.assertEqual((archived_day["in"], archived_day["cr"], archived_day["cw"], archived_day["cost"]), (0, 0, 0, 0))
        self.assertEqual((archived_day["out"], archived_day["reason"]), (470, 30))
        self.assertEqual(archived_day["out"] + archived_day["reason"], 500)

    def test_sqlite_raw_output_reasoning_normalization_and_deferred_cost(self):
        self.make_db(sessions=[("db-session", "/synthetic/db")],
                     events=[("db-session", "gpt-5-mini", 100, 20, 0, 0, 7, _ts(NOW))])
        result = self.scan()
        day = result["ranges"]["all"]
        self.assertEqual((day["out"], day["reason"]), (13, 7))
        self.assertEqual(day["cost"], 0)
        self.assertEqual(self.project_total(result), 20)

    def test_shutdown_model_metrics_and_premium_requests(self):
        start = _ts(NOW)
        shutdown = {"sessionStartTime": start, "totalPremiumRequests": 2,
                    "modelMetrics": {"gpt-5-mini": {"usage": {"inputTokens": 1000, "outputTokens": 200,
                                                              "cacheReadTokens": 50, "cacheWriteTokens": 10,
                                                              "reasoningTokens": 30}}}}
        path = self.write_session("sess-1", start, shutdown)
        result = self.scan()
        usage = result["ranges"]["all"]
        self.assertEqual(self.sessions(result), {"sess-1"})
        self.assertEqual((usage["in"], usage["out"], usage["cr"], usage["cw"], usage["reason"]), (0, 170, 0, 0, 30))
        self.assertAlmostEqual(usage["credits"], 2.0)
        self.assertEqual(len(usage["models"]), 1)
        self.assertEqual(usage["coverage"], "output_only")
        self.assertEqual(total(usage), 200)
        self.assertEqual(usage["cost"], 0)
        self.assertEqual(total(usage["models"][0]), 200)
        cached_day = next(iter(self.cached()[os.path.realpath(path)]["days"].values()))
        self.assertEqual((cached_day["_reported_in"], cached_day["_reported_cr"], cached_day["_reported_cw"]), (1000, 50, 10))
        self.assertEqual(list(self.projects(result)), ["/tmp/copilot-project"])
        with mock.patch.object(copilot, "read_events", side_effect=AssertionError("unchanged session was rescanned")):
            self.scan()

    def test_stale_cache_entry_removed_when_file_gone(self):
        data = self.shutdown()
        path = self.write_session("one", data["sessionStartTime"], data)
        self.scan()
        os.unlink(path)
        self.scan()
        self.assertEqual(self.cached(), {})

    def test_public_range_is_output_only_without_raw_metadata_or_prices(self):
        data = self.shutdown()
        data["modelMetrics"]["gpt-5-mini"]["usage"].update({"cacheReadTokens": 50, "cacheWriteTokens": 10})
        self.write_session("known", data["sessionStartTime"], data)
        public = self.scan()["ranges"]["all"]
        self.assertEqual(public["coverage"], "output_only")
        self.assertEqual((public["out"], public["reason"], public["credits"], public["sessions"]), (13, 7, 2, 1))
        self.assertEqual(total(public), 20)
        self.assertEqual((public["in"], public["cr"], public["cw"], public["cost"]), (0, 0, 0, 0))
        self.assertNotIn("_reported", json.dumps(public))
        model = public["models"][0]
        self.assertEqual(total(model), 20)
        self.assertEqual((model["pin"], model["pout"], model["pcr"], model["cost"]), (0, 0, 0, 0))

    def test_output_only_top_level_event_needs_no_input_field(self):
        self.write_records("output.jsonl", [{"id": "output-only", "sessionId": "known", "timestamp": _ts(NOW),
                                             "outputTokens": 20, "reasoningTokens": 7, "model": "gpt-5-mini"}])
        usage = self.scan()["ranges"]["all"]
        self.assertEqual((usage["out"], usage["reason"]), (13, 7))

    def test_archived_output_scope_migration_survives_disk_high_water(self):
        days = {}
        for age, version, output in ((2, 0, 20), (3, 5, 13)):
            key = (date(2026, 12, 15) - timedelta(days=age)).isoformat()
            day = {"in": 100, "cr": 50, "cw": 10, "out": output, "reason": 7, "cost": 0.5,
                   "sessions": ["archived-" + str(age)], "_ledger_version": version}
            day["models"] = {"gpt-5-mini": {name: day[name] for name in ("in", "cr", "cw", "out", "reason", "cost")}}
            days[key] = day
        ledger_path = os.path.join(self.work, "ledger.json")
        with open(ledger_path, "w", encoding="utf-8") as handle:
            json.dump({"v": 1, "tools": {"copilot": days}}, handle)
        result = self.run_with_ledger(ledger_path)    # 没有任何源日志
        self.assertEqual(total(result["ranges"]["all"]), 40)
        self.assertEqual(result["ranges"]["all"]["sessions"], 2)
        with open(ledger_path, encoding="utf-8") as handle:
            stored = json.load(handle)["tools"]["copilot"]
        for day in stored.values():
            self.assertEqual((day["out"], day["reason"], day["in"], day["cr"], day["cw"], day["cost"]), (13, 7, 0, 0, 0, 0))
            self.assertEqual(total(day["models"]["gpt-5-mini"]), 20)


class CopilotDailyCostsTests(CopilotBase):
    def daily_rows(self, ledger_tools, tools=None):
        inputs = Inputs(tools or {}, {"tools": ledger_tools}, {}, date(2026, 12, 15))
        return daily.build_daily_costs(inputs, "all")["daily"]

    def test_zero_cost_copilot_activity_is_included(self):
        for activity, tokens in (({"out": 13, "reason": 7}, 20), ({"credits": 2}, 0)):
            with self.subTest(activity=activity):
                rows = self.daily_rows({"copilot": {"2026-12-15": {"cost": 0, **activity}}})
                self.assertEqual(len(rows), 1)
                self.assertEqual((rows[0]["copilot"], rows[0]["total"], rows[0]["tokens"]), (0, 0, tokens))

    def test_copilot_cost_is_included_in_mixed_tool_total(self):
        claude = {"days": {"2026-12-15": {"in": 100, "out": 50, "cost": 2.5}}}
        rows = self.daily_rows({"copilot": {"2026-12-15": {"out": 20, "cost": 1.25}}}, {"claude": claude})
        self.assertEqual(len(rows), 1)
        self.assertEqual((rows[0]["copilot"], rows[0]["claude"], rows[0]["total"], rows[0]["tokens"]),
                         (1.25, 2.5, 3.75, 170))

    def test_day_without_copilot_has_zero_copilot_cost(self):
        rows = self.daily_rows({"claude": {"2026-12-15": {"out": 20, "cost": 2.5}}})
        self.assertEqual(len(rows), 1)
        self.assertEqual((rows[0]["copilot"], rows[0]["total"]), (0, 2.5))

    def test_scan_copilot_db_reads_checkpointed_wal_and_special_characters(self):
        special_dir = os.path.join(self.root, "dir#with?special")
        os.makedirs(special_dir)
        db_path = os.path.join(special_dir, "session#1?v=2.db")
        conn = sqlite3.connect(db_path)
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute("CREATE TABLE sessions (id TEXT PRIMARY KEY, cwd TEXT)")
        conn.execute("""CREATE TABLE assistant_usage_events (
            session_id TEXT, model TEXT, input_tokens INTEGER, output_tokens INTEGER,
            cache_read_tokens INTEGER, cache_write_tokens INTEGER, reasoning_tokens INTEGER, created_at TEXT)""")
        conn.execute("INSERT INTO sessions VALUES ('s1', '/synthetic/proj')")
        conn.execute("INSERT INTO assistant_usage_events VALUES ('s1', 'gpt-5-mini', 100, 20, 0, 0, 7, '2026-10-10T12:00:00Z')")
        conn.commit()
        conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        conn.close()
        for sidecar in (db_path + "-wal", db_path + "-shm"):
            if os.path.exists(sidecar):
                os.unlink(sidecar)
        # 目录只读：普通 mode=ro 打开会想建 -shm 而失败
        os.chmod(special_dir, 0o500)
        try:
            days, sid = copilot.read_database(db_path)
        finally:
            os.chmod(special_dir, 0o700)
        self.assertEqual(sid, "s1")
        self.assertEqual(list(next(iter(days.values()))["projects"]), ["/synthetic/proj"])
        self.assertEqual(sum(total(day) for day in days.values()), 20)


if __name__ == "__main__":
    unittest.main()
