"""MiniMax 请求配对、生成速度口径，以及持久缓存升级（collector.tools.minimax）。"""
import copy
import datetime as dt
import json
import os
import sqlite3
import sys
import unittest
from contextlib import closing

HERE = os.path.dirname(os.path.abspath(__file__))
for entry in (os.path.join(HERE, "collector"), os.path.dirname(HERE)):
    if entry not in sys.path:
        sys.path.insert(0, entry)
from collector.core import ledger, perf  # noqa: E402
from collector.core.cache import ToolCache  # noqa: E402
from collector.core.models import display_name  # noqa: E402
from collector.tools import minimax  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402
from test_minimax import MiniMaxHome, fresh_state, minimax_book, total  # noqa: E402

DAY_TEXT = "2026-12-15"
TODAY = dt.date(2026, 12, 15)
DECODE_10S = {"decode_duration_ms": 10000, "request_duration_ms": 12000}
MODEL_KEY = "minimax/minimax-m3"


def sql(db, statement, params=()):
    with closing(sqlite3.connect(db)) as conn, conn:
        conn.execute(statement, params)


class MiniMaxRateAccuracyTests(CollectorTestCase):
    def setUp(self) -> None:
        super().setUp()
        self.book = minimax_book()
        self.mm = MiniMaxHome(self.path("v2"))
        os.environ["TOKEI_MINIMAX_DB"] = str(self.mm.db)
        self.ledger_path = os.path.join(self.work, "ledger.json")
        morning = dt.datetime(2026, 12, 15, 8, 0).astimezone()
        self.start = int(morning.timestamp() * 1000)
        self.day = DAY_TEXT
        sql(self.mm.db, """CREATE TABLE local_runtime_message_rows (
            id INTEGER PRIMARY KEY, session_id TEXT, turn_id TEXT,
            role TEXT, created_at_ms INTEGER, data_json TEXT)""")

    # ---------- 造数据 ----------
    def put_message(self, session="s", turn="t", *, end=12, out=600, usage=None,
                raw=None, role="assistant", **timing) -> None:
        usage = dict(input_tokens=100, output_tokens=out, cache_read=0) if usage is None else usage
        body = raw if raw is not None else json.dumps({"usage": {**usage, **timing}})
        sql(self.mm.db,
            "INSERT INTO local_runtime_message_rows "
            "(session_id, turn_id, role, created_at_ms, data_json) VALUES (?, ?, ?, ?, ?)",
            (session, turn, role, self.start + end * 1000, body))

    def make_call(self, session="s", turn="t", *, start=0, out=600, end=12, usage=None, **timing) -> None:
        self.mm.usage(session, turn, ts=self.start + start * 1000, out=out, model="MiniMax-M3")
        self.put_message(session, turn, out=out, end=end, usage=usage, **timing)

    def lone_usage(self, **extra):
        """只写 token 用量行，不写消息行。"""
        self.mm.usage("s", "t", ts=self.start, model="MiniMax-M3", **{"out": 600, **extra})

    def read_day(self):
        days = minimax.read_database(str(self.mm.db), fresh_state(), self.book)
        day = days[self.day]
        return perf.summary(day.get("perf"), display_name), day

    def speed(self):
        return self.read_day()[0]

    def scan(self, with_ledger=False):
        if not with_ledger:
            day = minimax.scan(self.book, self.ranges, cache_dir=self.cache)["ranges"]["all"]
            return day["perf"], day
        opened = ledger.Ledger(self.ledger_path, today=TODAY).open()
        ledger.activate(opened)
        try:
            day = minimax.scan(self.book, self.ranges, cache_dir=self.cache)["ranges"]["all"]
        finally:
            ledger.deactivate()
        self.assertIsNone(opened.flush())
        return day["perf"], day

    def assertRate(self, row, tokens_per_sec, seconds, includes_wait):
        self.assertEqual((seconds, tokens_per_sec, includes_wait), (row["g"], row["tps"], row["en"]))

    # ---------- 配对与速度 ----------
    def test_each_call_in_a_turn_uses_its_own_timing(self):
        self.make_call(out=100, decode_duration_ms=2000, request_duration_ms=3000)
        # 两次调用之间那一分钟的工具执行时间，不能算进生成时间
        self.make_call(start=72, end=90, out=500, decode_duration_ms=10000, request_duration_ms=12000)
        row, day = self.read_day()
        self.assertIsNotNone(row)
        self.assertEqual((600, 12, 2, 50), (row["o"], row["g"], row["n"], row["tps"]))
        self.assertEqual((0, 2), (row["en"], row["tn"]))
        self.assertEqual(800, total(day))

    def test_same_turn_id_in_different_sessions_stays_separate(self):
        self.make_call(session="a", decode_duration_ms=10000, request_duration_ms=12000)
        self.make_call(session="b", decode_duration_ms=20000, request_duration_ms=22000)
        row = self.speed()
        self.assertIsNotNone(row)
        self.assertEqual((1200, 30, 2), (row["o"], row["g"], row["n"]))

    def test_late_message_write_does_not_stretch_recorded_generation_time(self):
        self.make_call(end=60, **DECODE_10S)
        row = self.speed()
        self.assertRate(row, 60, 10, 0)
        self.assertAlmostEqual(2, row["ttft"], delta=0.05)

    def test_total_without_decode_counts_as_including_wait(self):
        self.make_call(end=60, request_duration_ms=12000)
        row = self.speed()
        self.assertRate(row, 50, 12, 1)
        self.assertIsNone(row["ttft"])

    def test_decode_without_total_still_gives_a_generation_speed(self):
        self.make_call(end=60, decode_duration_ms=10000)
        row = self.speed()
        self.assertRate(row, 60, 10, 0)
        self.assertIsNone(row["ttft"])

    def test_old_records_with_only_timestamps_are_marked_including_wait(self):
        self.make_call(end=30, usage={})
        row = self.speed()
        self.assertRate(row, 20, 30, 1)
        self.assertIsNone(row["ttft"])

    def test_old_multi_call_turn_gives_no_rate_from_persist_times(self):
        self.make_call(out=200, end=10)
        self.make_call(start=100, out=600, end=112)
        row, day = self.read_day()
        self.assertIsNone(row)
        self.assertEqual(1000, total(day))

    def test_request_totals_alone_still_leave_out_tool_time(self):
        self.make_call(out=200, end=90, request_duration_ms=10000)
        self.make_call(start=100, out=600, end=200, request_duration_ms=12000)
        row = self.speed()
        self.assertEqual((800, 22, 2, 2), (row["o"], row["g"], row["n"], row["en"]))

    def test_tool_completion_time_is_not_taken_for_model_end(self):
        self.lone_usage()
        calls = [{"tool_call_id": "fixture", "status": "completed"}]
        self.put_message(end=60, raw=json.dumps({
            "usage": {"input_tokens": 100, "output_tokens": 600}, "tool_calls": calls}))
        row, day = self.read_day()
        self.assertIsNone(row)
        self.assertEqual(700, total(day))

    def test_recorded_timing_holds_even_if_completion_waited_on_tools(self):
        self.lone_usage()
        calls = [{"tool_call_id": "fixture", "status": "completed"}]
        timing = {"input_tokens": 100, "output_tokens": 600, **DECODE_10S}
        self.put_message(end=60, raw=json.dumps({"usage": timing, "tool_calls": calls}))
        self.assertRate(self.speed(), 60, 10, 0)

    def test_turn_level_usage_is_not_matched_to_single_calls(self):
        self.lone_usage(inp=200)
        self.put_message(out=100, decode_duration_ms=2000)
        self.put_message(out=500, end=30, decode_duration_ms=10000)
        row, day = self.read_day()
        self.assertIsNone(row)
        self.assertEqual(800, total(day))

    def test_token_count_mismatch_refuses_to_borrow_another_message(self):
        self.lone_usage()
        self.put_message(out=900, **DECODE_10S)
        self.assertIsNone(self.speed())

    def test_multi_call_turn_without_token_fingerprints_is_not_guessed(self):
        self.make_call(out=100, usage={}, decode_duration_ms=1000)
        self.make_call(out=500, usage={}, decode_duration_ms=10000)
        self.assertIsNone(self.speed())

    def test_equal_token_counts_pair_up_when_request_windows_do_not_overlap(self):
        self.make_call(end=12, **DECODE_10S)
        self.make_call(start=100, end=122, decode_duration_ms=20000, request_duration_ms=22000)
        row = self.speed()
        self.assertIsNotNone(row)
        self.assertEqual((1200, 30, 2), (row["o"], row["g"], row["n"]))

    def test_equal_requests_with_overlapping_windows_are_not_guessed(self):
        self.make_call(end=12, **DECODE_10S)
        self.make_call(start=5, end=17, **DECODE_10S)
        self.assertIsNone(self.speed())

    def test_one_message_cannot_serve_two_usage_rows(self):
        self.make_call(**DECODE_10S)
        self.lone_usage()
        self.assertIsNone(self.speed())

    def test_one_corrupt_json_row_does_not_hide_the_others(self):
        self.make_call(turn="bad", out=100)
        sql(self.mm.db, "UPDATE local_runtime_message_rows SET data_json='{' WHERE turn_id='bad'")
        self.make_call(turn="ok", **DECODE_10S)
        row, day = self.read_day()
        self.assertIsNotNone(row)
        self.assertEqual((1, 600, 10), (row["n"], row["o"], row["g"]))
        self.assertEqual(900, total(day))

    def test_nonsense_decode_values_cannot_inflate_the_speed(self):
        for bogus in (True, -1, 10 ** 400, "10000", {}, []):
            with self.subTest(bogus=bogus):
                sql(self.mm.db, "DELETE FROM local_runtime_token_usage")
                sql(self.mm.db, "DELETE FROM local_runtime_message_rows")
                self.make_call(end=60, decode_duration_ms=bogus, request_duration_ms=12000)
                self.assertRate(self.speed(), 50, 12, 1)

    def test_nan_and_infinity_timings_leave_valid_requests_intact(self):
        self.make_call(turn="nan", decode_duration_ms=float("nan"), request_duration_ms=12000)
        self.make_call(turn="infinity", decode_duration_ms=float("inf"), request_duration_ms=12000)
        self.make_call(turn="ok", **DECODE_10S)
        row = self.speed()
        self.assertEqual((10, 60, 1), (row["g"], row["tps"], row["n"]))

    def test_decode_longer_than_total_falls_back_to_total_with_wait_flag(self):
        self.make_call(end=60, decode_duration_ms=15000, request_duration_ms=12000)
        row = self.speed()
        self.assertEqual((12, 1), (row["g"], row["en"]))
        self.assertIsNone(row["ttft"])

    def test_absurdly_short_decode_is_dropped_not_swapped_for_another_basis(self):
        self.make_call(decode_duration_ms=5, request_duration_ms=12000)
        self.assertIsNone(self.speed())

    def test_long_wait_does_not_drag_down_a_valid_speed(self):
        self.make_call(end=240, decode_duration_ms=10000, request_duration_ms=210000)
        row = self.speed()
        self.assertEqual((10, 60, 0, 0), (row["g"], row["tps"], row["en"], row["tn"]))

    def test_reading_timings_never_writes_to_the_database(self):
        self.make_call(**DECODE_10S)
        snapshot = self.mm.db.read_bytes()
        self.read_day()
        self.assertEqual(snapshot, self.mm.db.read_bytes())

    # ---------- 升级旧缓存 / 账本 ----------
    def test_parser_upgrade_replaces_stale_cached_and_stored_rates_once(self):
        self.make_call(out=100, decode_duration_ms=2000, request_duration_ms=3000)
        self.make_call(start=72, end=90, out=500, decode_duration_ms=10000, request_duration_ms=12000)
        # 旧口径留下的账：第二次请求的速度被记成了别的值，口径版本也更老
        outdated = {"in": 200, "out": 600, "cr": 0, "cw": 0, "reason": 0, "cost": 0,
                    "models": {}, "hours": [0] * 24, "sessions": ["s"],
                    "_cost_version": minimax.LEDGER_VERSION - 1,
                    "perf": {MODEL_KEY: {"o": 100, "g": 90, "n": 1}}}
        old_cache = ToolCache(minimax.TOOL, minimax.RULES_VERSION - 1, self.cache,
                              valid_entry=minimax.valid_entry).load()
        db_key = os.path.realpath(self.mm.db)
        old_cache.put(db_key, {"logs": {}, "pending": {}, "runs": [[1, "MiniMax-M3"]], "through": 2,
                               "days": {self.day: copy.deepcopy(outdated)}, "sig": "stale"})
        old_cache.save()
        opened = ledger.Ledger(self.ledger_path, today=TODAY).open()
        opened.reconcile("minimax", {self.day: outdated})
        self.assertIsNone(opened.flush())
        row, result = self.scan(with_ledger=True)
        self.assertEqual((50, 600, 12, 2), (row["tps"], row["o"], row["g"], row["n"]))
        self.assertEqual(800, total(result))
        current = ToolCache(minimax.TOOL, minimax.RULES_VERSION, self.cache,
                            valid_entry=minimax.valid_entry).load()
        self.assertEqual([[1, "MiniMax-M3"]], current.files[db_key]["runs"])
        self.assertEqual(row, self.scan(with_ledger=True)[0])

    def test_upgrade_keeps_archived_tokens_when_the_source_was_partly_cleaned(self):
        self.make_call(**DECODE_10S)
        shelved = {"in": 1000, "out": 6000, "cr": 0, "cw": 0, "reason": 0, "cost": 1,
                   "_cost_version": minimax.LEDGER_VERSION, "sessions": ["old"],
                   "hours": [0] * 24,
                   "models": {MODEL_KEY: {"in": 1000, "out": 6000, "cr": 0, "cw": 0,
                                          "reason": 0, "cost": 1}}}
        opened = ledger.Ledger(self.ledger_path, today=TODAY).open()
        opened.reconcile("minimax", {self.day: shelved})
        self.assertIsNone(opened.flush())
        _, result = self.scan(with_ledger=True)
        self.assertEqual(7000, total(result))
        # 成本按这次的价格表对各模型行重算，不再沿用账本里当时记的 1 美元
        self.assertAlmostEqual((1000 * 0.3 + 6000 * 1.2) / 1e6, result["cost"], places=9)
