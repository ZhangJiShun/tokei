"""MiniMax 请求配对、生成速度口径与持久缓存升级（新采集器 collector.tools.minimax）。"""
import copy
import json
import os
import sqlite3
import sys
import unittest
from contextlib import closing
from datetime import date, datetime

_HERE = os.path.dirname(os.path.abspath(__file__))
for _path in (os.path.join(_HERE, "collector"), os.path.dirname(_HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)

from collector.core import ledger, perf  # noqa: E402
from collector.core.cache import ToolCache  # noqa: E402
from collector.core.models import display_name  # noqa: E402
from collector.tools import minimax  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402
from test_minimax import MiniMaxHome, fresh_state, minimax_book, total  # noqa: E402


class MiniMaxRateAccuracyTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.book = minimax_book()
        self.mm = MiniMaxHome(self.path("v2"))
        os.environ["TOKEI_MINIMAX_DB"] = str(self.mm.db)
        self.ledger_path = os.path.join(self.work, "ledger.json")
        self.start = int(datetime(2026, 12, 15, 8, 0).astimezone().timestamp() * 1000)
        self.day = "2026-12-15"
        with closing(sqlite3.connect(self.mm.db)) as connection, connection:
            connection.execute("""CREATE TABLE local_runtime_message_rows (
                id INTEGER PRIMARY KEY, session_id TEXT, turn_id TEXT,
                role TEXT, created_at_ms INTEGER, data_json TEXT)""")

    def message(self, session="s", turn="t", *, end=12, out=600, usage=None,
                raw=None, role="assistant", **timing):
        if usage is None:
            usage = {"input_tokens": 100, "output_tokens": out, "cache_read": 0}
        usage = dict(usage, **timing)
        data = json.dumps({"usage": usage}) if raw is None else raw
        with closing(sqlite3.connect(self.mm.db)) as connection, connection:
            connection.execute("INSERT INTO local_runtime_message_rows "
                               "(session_id, turn_id, role, created_at_ms, data_json) "
                               "VALUES (?, ?, ?, ?, ?)",
                               (session, turn, role, self.start + end * 1000, data))

    def request(self, session="s", turn="t", *, start=0, out=600, end=12,
                usage=None, **timing):
        self.mm.usage(session, turn, ts=self.start + start * 1000, out=out,
                        model="MiniMax-M3")
        self.message(session, turn, out=out, end=end, usage=usage, **timing)

    def raw(self):
        day = minimax.read_database(str(self.mm.db), fresh_state(), self.book)[self.day]
        return perf.summary(day.get("perf"), display_name), day

    def scan(self, with_ledger=False):
        if not with_ledger:
            day = minimax.scan(self.book, self.ranges, cache_dir=self.cache)["ranges"]["all"]
            return day["perf"], day
        book = ledger.Ledger(self.ledger_path, today=date(2026, 12, 15)).open()
        ledger.activate(book)
        try:
            day = minimax.scan(self.book, self.ranges, cache_dir=self.cache)["ranges"]["all"]
        finally:
            ledger.deactivate()
        self.assertIsNone(book.flush())
        return day["perf"], day

    def test_multiple_model_calls_in_one_turn_use_their_own_timing(self):
        self.request(out=100, decode_duration_ms=2000, request_duration_ms=3000)
        # A minute of tool execution between calls must not enter generation time.
        self.request(start=72, end=90, out=500,
                     decode_duration_ms=10000, request_duration_ms=12000)
        perf, day = self.raw()
        self.assertIsNotNone(perf)
        self.assertEqual((perf["o"], perf["g"], perf["n"], perf["tps"]), (600, 12, 2, 50))
        self.assertEqual((perf["en"], perf["tn"]), (0, 2))
        self.assertEqual(total(day), 800)

    def test_session_identity_prevents_turn_id_collisions(self):
        self.request(session="a", decode_duration_ms=10000, request_duration_ms=12000)
        self.request(session="b", decode_duration_ms=20000, request_duration_ms=22000)
        perf, _ = self.raw()
        self.assertIsNotNone(perf)
        self.assertEqual((perf["o"], perf["g"], perf["n"]), (1200, 30, 2))

    def test_recorded_generation_time_ignores_delayed_message_persistence(self):
        self.request(end=60, decode_duration_ms=10000, request_duration_ms=12000)
        perf, _ = self.raw()
        self.assertEqual((perf["g"], perf["tps"], perf["en"]), (10, 60, 0))
        self.assertAlmostEqual(perf["ttft"], 2, delta=0.05)

    def test_recorded_total_without_decode_time_is_marked_including_wait(self):
        self.request(end=60, request_duration_ms=12000)
        perf, _ = self.raw()
        self.assertEqual((perf["g"], perf["tps"], perf["en"]), (12, 50, 1))
        self.assertIsNone(perf["ttft"])

    def test_decode_time_without_total_still_supports_generation_speed(self):
        self.request(end=60, decode_duration_ms=10000)
        perf, _ = self.raw()
        self.assertEqual((perf["g"], perf["tps"], perf["en"]), (10, 60, 0))
        self.assertIsNone(perf["ttft"])

    def test_legacy_timestamps_are_marked_including_wait(self):
        self.request(end=30, usage={})
        perf, _ = self.raw()
        self.assertEqual((perf["g"], perf["tps"], perf["en"]), (30, 20, 1))
        self.assertIsNone(perf["ttft"])

    def test_legacy_multi_call_persistence_is_not_mistaken_for_model_completion(self):
        self.request(out=200, end=10)
        self.request(start=100, out=600, end=112)
        perf, day = self.raw()
        self.assertIsNone(perf)
        self.assertEqual(total(day), 1000)

    def test_multiple_calls_with_only_request_totals_still_exclude_tool_time(self):
        self.request(out=200, end=90, request_duration_ms=10000)
        self.request(start=100, out=600, end=200, request_duration_ms=12000)
        perf, _ = self.raw()
        self.assertEqual((perf["o"], perf["g"], perf["n"], perf["en"]), (800, 22, 2, 2))

    def test_legacy_tool_completion_is_not_used_as_model_end_time(self):
        self.mm.usage("s", "t", ts=self.start, out=600, model="MiniMax-M3")
        self.message(end=60, raw=json.dumps({
            "usage": {"input_tokens": 100, "output_tokens": 600},
            "tool_calls": [{"tool_call_id": "fixture", "status": "completed"}],
        }))
        perf, day = self.raw()
        self.assertIsNone(perf)
        self.assertEqual(total(day), 700)

    def test_recorded_timing_remains_valid_when_completion_waited_for_tools(self):
        self.mm.usage("s", "t", ts=self.start, out=600, model="MiniMax-M3")
        self.message(end=60, raw=json.dumps({
            "usage": {"input_tokens": 100, "output_tokens": 600,
                      "decode_duration_ms": 10000, "request_duration_ms": 12000},
            "tool_calls": [{"tool_call_id": "fixture", "status": "completed"}],
        }))
        perf, _ = self.raw()
        self.assertEqual((perf["g"], perf["tps"], perf["en"]), (10, 60, 0))

    def test_aggregate_turn_usage_is_not_paired_with_individual_calls(self):
        self.mm.usage("s", "t", ts=self.start, inp=200, out=600, model="MiniMax-M3")
        self.message(out=100, decode_duration_ms=2000)
        self.message(out=500, end=30, decode_duration_ms=10000)
        perf, day = self.raw()
        self.assertIsNone(perf)
        self.assertEqual(total(day), 800)

    def test_token_mismatch_does_not_fall_back_to_an_unrelated_message(self):
        self.mm.usage("s", "t", ts=self.start, out=600, model="MiniMax-M3")
        self.message(out=900, decode_duration_ms=10000, request_duration_ms=12000)
        self.assertIsNone(self.raw()[0])

    def test_legacy_messages_without_token_fingerprints_are_not_guessed_in_multi_call_turns(self):
        self.request(out=100, usage={}, decode_duration_ms=1000)
        self.request(out=500, usage={}, decode_duration_ms=10000)
        self.assertIsNone(self.raw()[0])

    def test_repeated_token_counts_can_use_non_overlapping_request_windows(self):
        self.request(end=12, decode_duration_ms=10000, request_duration_ms=12000)
        self.request(start=100, end=122, decode_duration_ms=20000, request_duration_ms=22000)
        perf, _ = self.raw()
        self.assertIsNotNone(perf)
        self.assertEqual((perf["o"], perf["g"], perf["n"]), (1200, 30, 2))

    def test_overlapping_identical_requests_are_not_guessed(self):
        self.request(end=12, decode_duration_ms=10000, request_duration_ms=12000)
        self.request(start=5, end=17, decode_duration_ms=10000, request_duration_ms=12000)
        self.assertIsNone(self.raw()[0])

    def test_a_message_is_never_reused_for_duplicate_usage_rows(self):
        self.request(decode_duration_ms=10000, request_duration_ms=12000)
        self.mm.usage("s", "t", ts=self.start, out=600, model="MiniMax-M3")
        self.assertIsNone(self.raw()[0])

    def test_malformed_json_does_not_discard_other_valid_request_timings(self):
        self.request(turn="bad", out=100)
        with closing(sqlite3.connect(self.mm.db)) as connection, connection:
            connection.execute("UPDATE local_runtime_message_rows SET data_json='{' WHERE turn_id='bad'")
        self.request(turn="ok", decode_duration_ms=10000, request_duration_ms=12000)
        perf, day = self.raw()
        self.assertIsNotNone(perf)
        self.assertEqual((perf["n"], perf["o"], perf["g"]), (1, 600, 10))
        self.assertEqual(total(day), 900)

    def test_invalid_timing_values_cannot_inflate_generation_speed(self):
        for value in (True, -1, 10 ** 400, "10000", {}, []):
            with self.subTest(value=value):
                with closing(sqlite3.connect(self.mm.db)) as connection, connection:
                    connection.execute("DELETE FROM local_runtime_token_usage")
                    connection.execute("DELETE FROM local_runtime_message_rows")
                self.request(end=60, decode_duration_ms=value, request_duration_ms=12000)
                perf, _ = self.raw()
                self.assertEqual((perf["g"], perf["tps"], perf["en"]), (12, 50, 1))

    def test_non_finite_json_timing_does_not_discard_other_valid_requests(self):
        self.request(turn="nan", decode_duration_ms=float("nan"), request_duration_ms=12000)
        self.request(turn="infinity", decode_duration_ms=float("inf"), request_duration_ms=12000)
        self.request(turn="ok", decode_duration_ms=10000, request_duration_ms=12000)
        perf, _ = self.raw()
        self.assertEqual((perf["g"], perf["tps"], perf["n"]), (10, 60, 1))

    def test_inconsistent_durations_use_total_and_mark_wait(self):
        self.request(end=60, decode_duration_ms=15000, request_duration_ms=12000)
        perf, _ = self.raw()
        self.assertEqual((perf["g"], perf["en"]), (12, 1))
        self.assertIsNone(perf["ttft"])

    def test_outlier_generation_timing_is_filtered_without_switching_basis(self):
        self.request(decode_duration_ms=5, request_duration_ms=12000)
        self.assertIsNone(self.raw()[0])

    def test_long_wait_does_not_reduce_valid_generation_speed(self):
        self.request(end=240, decode_duration_ms=10000, request_duration_ms=210000)
        perf, _ = self.raw()
        self.assertEqual((perf["g"], perf["tps"], perf["en"], perf["tn"]), (10, 60, 0, 0))

    def test_reading_timings_does_not_modify_the_database(self):
        self.request(decode_duration_ms=10000, request_duration_ms=12000)
        before = self.mm.db.read_bytes()
        self.raw()
        self.assertEqual(self.mm.db.read_bytes(), before)

    def test_parser_upgrade_replaces_cached_and_persisted_rates_once(self):
        self.request(out=100, decode_duration_ms=2000, request_duration_ms=3000)
        self.request(start=72, end=90, out=500, decode_duration_ms=10000, request_duration_ms=12000)
        # 旧口径记账：第二次请求的速度被记成了别的值，口径版本更老
        old_day = {"in": 200, "out": 600, "cr": 0, "cw": 0, "reason": 0, "cost": 0, "models": {},
                   "hours": [0] * 24, "sessions": ["s"], "_cost_version": minimax.LEDGER_VERSION - 1,
                   "perf": {"minimax/minimax-m3": {"o": 100, "g": 90, "n": 1}}}
        stale = ToolCache(minimax.TOOL, minimax.RULES_VERSION - 1, self.cache, valid_entry=minimax.valid_entry).load()
        stale.put(os.path.realpath(self.mm.db), {"logs": {}, "pending": {}, "runs": [[1, "MiniMax-M3"]],
                                                  "through": 2, "days": {self.day: copy.deepcopy(old_day)},
                                                  "sig": "stale"})
        stale.save()
        book = ledger.Ledger(self.ledger_path, today=date(2026, 12, 15)).open()
        book.reconcile("minimax", {self.day: old_day})
        self.assertIsNone(book.flush())
        perf_row, result = self.scan(with_ledger=True)
        self.assertEqual((perf_row["tps"], perf_row["o"], perf_row["g"], perf_row["n"]), (50, 600, 12, 2))
        self.assertEqual(total(result), 800)
        entry = ToolCache(minimax.TOOL, minimax.RULES_VERSION, self.cache, valid_entry=minimax.valid_entry).load()
        self.assertEqual(entry.files[os.path.realpath(self.mm.db)]["runs"], [[1, "MiniMax-M3"]])
        self.assertEqual(self.scan(with_ledger=True)[0], perf_row)

    def test_rate_parser_upgrade_preserves_archived_tokens_after_partial_cleanup(self):
        self.request(decode_duration_ms=10000, request_duration_ms=12000)
        archived = {"in": 1000, "out": 6000, "cr": 0, "cw": 0, "reason": 0, "cost": 1,
                    "_cost_version": minimax.LEDGER_VERSION, "sessions": ["old"], "hours": [0] * 24,
                    "models": {"minimax/minimax-m3": {"in": 1000, "out": 6000, "cr": 0, "cw": 0, "reason": 0,
                                                       "cost": 1}}}
        book = ledger.Ledger(self.ledger_path, today=date(2026, 12, 15)).open()
        book.reconcile("minimax", {self.day: archived})
        self.assertIsNone(book.flush())
        _, result = self.scan(with_ledger=True)
        self.assertEqual(total(result), 7000)
        # 成本按本次价格表对模型行重算（新采集器的口径），不再沿用账本里当时记的 1 美元
        self.assertAlmostEqual(result["cost"], (1000 * 0.3 + 6000 * 1.2) / 1e6, places=9)


if __name__ == "__main__":
    unittest.main()
