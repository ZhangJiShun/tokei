"""Pi 兼容会话的请求计时、加权速度和账本里的口径升级（新采集器 collector.tools.pi）。"""

import json, os, sys, unittest
from datetime import date, datetime, timedelta, timezone
import unittest.mock as mock
_HERE = os.path.dirname(os.path.abspath(__file__))
for _path in (os.path.join(_HERE, "collector"), os.path.dirname(_HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)

from collector.core import ledger  # noqa: E402
from collector.tools import pi  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402
class PiRateAccuracyTests(CollectorTestCase):
    def setUp(self) -> None:
        super().setUp()
        self.sessions = self.path("sessions")
        os.makedirs(self.sessions)
        os.environ["PI_CODING_AGENT_SESSION_DIR"] = self.sessions
        self.started = datetime(2026, 12, 15, 0, 0, tzinfo=timezone.utc) + timedelta(hours=8)
        self.ledger_path = os.path.join(self.work, "ledger.json")
        flush_always = mock.patch.object(ledger, "TODAY_FLUSH_INTERVAL", 0)
        flush_always.start()
        self.addCleanup(flush_always.stop)
        self.addCleanup(ledger.deactivate)
    def reply(self, *, output=600, elapsed=30, **timing):
        """一条助手回复：请求在 started 发出，elapsed 秒后才落盘；timing 里可带 duration / ttft（毫秒）。"""
        stamp = (self.started + timedelta(seconds=elapsed)).isoformat()
        message = {"role": "assistant", "provider": "fixture", "model": "m",
                   "timestamp": int(self.started.timestamp() * 1000),
                   "usage": {"input": 100, "output": output}, **timing}
        return {"type": "message", "timestamp": stamp, "message": message}
    def write_log(self, *replies):
        path = os.path.join(self.sessions, "s.jsonl")
        lines = [{"type": "session", "id": "s", "cwd": "/fixture"}, *replies]
        with open(path, "w", encoding="utf-8") as handle:
            handle.write("".join(json.dumps(line) + "\n" for line in lines))
    def scan(self, with_ledger=False):
        if not with_ledger:
            result = pi.scan(self.book, self.ranges, cache_dir=self.cache)["ranges"]["all"]
            return result["perf"], result
        book = ledger.Ledger(self.ledger_path, today=date(2026, 12, 15)).open()
        ledger.activate(book)
        try:
            result = pi.scan(self.book, self.ranges, cache_dir=self.cache)["ranges"]["all"]
        finally:
            ledger.deactivate()
        self.assertIsNone(book.flush())
        return result["perf"], result
    def pick(self, perf, *keys):
        return tuple(perf[key] for key in keys)
    def test_plain_pi_speed_is_measured_end_to_end_with_no_made_up_first_token_time(self):
        self.write_log(self.reply(elapsed=30))
        perf, counted = self.scan()
        self.assertEqual(self.pick(perf, "o", "g", "tps", "en"), (600, 30, 20, 1))
        self.assertIs(perf["ttft"], None)
        self.assertEqual(counted["in"] + counted["out"], 700)
    def test_recorded_duration_ignores_queueing_and_late_persistence(self):
        self.write_log(self.reply(elapsed=45, duration=12000, ttft=2000))
        perf = self.scan()[0]
        self.assertEqual(self.pick(perf, "g", "tps", "en", "tn"), (10, 60, 0, 1))
        self.assertLessEqual(abs(perf["ttft"] - 2), 0.05)
    def test_duration_without_a_first_token_time_keeps_the_wait_in(self):
        self.write_log(self.reply(elapsed=45, duration=10000))
        perf = self.scan()[0]
        self.assertEqual(self.pick(perf, "g", "tps", "en"), (10, 60, 1))
        self.assertIs(perf["ttft"], None)
    def test_a_very_late_first_token_does_not_drag_the_generation_speed_down(self):
        self.write_log(self.reply(elapsed=240, duration=210000, ttft=200000))
        perf = self.scan()[0]
        self.assertEqual(self.pick(perf, "g", "tps", "en"), (10, 60, 0))
        self.assertEqual(perf["tn"], 0, "离谱的首字等待单独过滤，不影响生成计时")
    def test_unusable_timing_fields_fall_back_to_end_to_end(self):
        def timing_of(**fields):
            return pi.request_timing(self.reply(), self.reply(**fields)["message"])
        bad_durations = [(None, 2000), (True, 0), (-1, 0), (float("nan"), 0), (float("inf"), 0)]
        for duration, ttft in bad_durations:
            with self.subTest(bad_duration=duration, ttft=ttft):
                self.assertEqual(timing_of(duration=duration, ttft=ttft), (30, None, True))
        for late in (12000, 15000, -1, True, float("inf")):
            with self.subTest(ttft=late):
                self.assertEqual(timing_of(duration=12000, ttft=late), (12, None, True))
    def test_speed_weights_and_wait_counts_persist_through_a_restart(self):
        self.write_log(self.reply(duration=12000, ttft=2000), self.reply(output=400, elapsed=40))
        perf, _ = self.scan(with_ledger=True)
        self.assertEqual(self.pick(perf, "o", "g", "tps", "n", "en"), (1000, 50, 20, 2, 1))
        import shutil
        shutil.rmtree(self.cache, ignore_errors=True)   # 重启：缓存没了，只剩账本和日志
        again, _ = self.scan(with_ledger=True)
        self.assertEqual(perf, again)
        with open(self.ledger_path, encoding="utf-8") as handle:
            day = next(iter(json.load(handle)["tools"]["pi"].values()))
        self.assertEqual(day["perf"]["fixture/m"]["en"], 1)
    def test_newer_parser_rewrites_a_ledger_day_recorded_with_the_old_rule(self):
        self.write_log(self.reply(elapsed=45, duration=12000, ttft=2000))
        # 旧口径记账：同一条请求被记成端到端 45 秒、口径版本更老
        stale_day = {"in": 100, "out": 600, "cr": 0, "cw": 0, "reason": 0, "cost": 0,
                     "perf": {"fixture/m": {"o": 600, "g": 45, "n": 1}},
                     "models": {"fixture/m": {"in": 100, "out": 600}}, "hours": [0] * 24}
        stale_day["hours"][8] = 700
        sources = {"s": {"2026-12-15": dict(stale_day, _accounting_version=pi.PARSER_VERSION - 1)}}
        book = ledger.Ledger(self.ledger_path, today=date(2026, 12, 15)).open()
        book.reconcile("pi", {"2026-12-15": stale_day}, sources)
        self.assertIsNone(book.flush())
        perf, result = self.scan(with_ledger=True)
        self.assertEqual(self.pick(perf, "tps", "g", "n"), (60, 10, 1))
        self.assertEqual(result["in"] + result["out"], 700)
        self.assertEqual(self.scan(with_ledger=True)[0], perf)
