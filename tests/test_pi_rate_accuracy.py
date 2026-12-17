"""Pi 兼容会话的请求计时、加权速度和账本里的口径升级（新采集器 collector.tools.pi）。"""

import json
import os
import sys
import unittest
from datetime import date, datetime, timedelta, timezone
from unittest import mock

_HERE = os.path.dirname(os.path.abspath(__file__))
for _path in (os.path.join(_HERE, "collector"), os.path.dirname(_HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)

from collector.core import ledger  # noqa: E402
from collector.tools import pi  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402


class PiRateAccuracyTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.sessions = self.path("sessions")
        os.makedirs(self.sessions)
        os.environ["PI_CODING_AGENT_SESSION_DIR"] = self.sessions
        self.started = datetime(2026, 12, 15, 0, 0, tzinfo=timezone.utc) + timedelta(hours=8)
        self.ledger_path = os.path.join(self.work, "ledger.json")
        patcher = mock.patch.object(ledger, "TODAY_FLUSH_INTERVAL", 0)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.addCleanup(ledger.deactivate)

    def record(self, *, output=600, elapsed=30, **timing):
        return {"type": "message", "timestamp": (self.started + timedelta(seconds=elapsed)).isoformat(),
                "message": {"role": "assistant", "provider": "fixture", "model": "m",
                            "timestamp": int(self.started.timestamp() * 1000),
                            "usage": {"input": 100, "output": output}, **timing}}

    def write(self, *records):
        path = os.path.join(self.sessions, "s.jsonl")
        rows = [{"type": "session", "id": "s", "cwd": "/fixture"}, *records]
        with open(path, "w", encoding="utf-8") as handle:
            handle.write("\n".join(json.dumps(row) for row in rows) + "\n")
        return path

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

    def test_standard_pi_rate_is_end_to_end_and_has_no_invented_ttft(self):
        self.write(self.record(elapsed=30))
        perf, result = self.scan()
        self.assertEqual((perf["o"], perf["g"], perf["tps"], perf["en"]), (600, 30, 20, 1))
        self.assertIsNone(perf["ttft"])
        self.assertEqual(result["in"] + result["out"], 700)

    def test_recorded_timing_excludes_wait_and_delayed_persistence(self):
        self.write(self.record(elapsed=45, duration=12000, ttft=2000))
        perf, _ = self.scan()
        self.assertEqual((perf["g"], perf["tps"], perf["en"], perf["tn"]), (10, 60, 0, 1))
        self.assertAlmostEqual(perf["ttft"], 2, delta=0.05)

    def test_recorded_duration_without_first_token_time_still_includes_wait(self):
        self.write(self.record(elapsed=45, duration=10000))
        perf, _ = self.scan()
        self.assertEqual((perf["g"], perf["tps"], perf["en"]), (10, 60, 1))
        self.assertIsNone(perf["ttft"])

    def test_long_first_token_wait_does_not_reduce_generation_speed(self):
        self.write(self.record(elapsed=240, duration=210000, ttft=200000))
        perf, _ = self.scan()
        self.assertEqual((perf["g"], perf["tps"], perf["en"]), (10, 60, 0))
        self.assertEqual(perf["tn"], 0, "离谱的首字等待单独过滤，不影响生成计时")

    def test_invalid_recorded_timing_falls_back_without_inflating_rate(self):
        for duration, ttft in [(None, 2000), (True, 0), (-1, 0), (float("nan"), 0), (float("inf"), 0)]:
            with self.subTest(duration=duration, ttft=ttft):
                timing = pi.request_timing(self.record(), self.record(duration=duration, ttft=ttft)["message"])
                self.assertEqual(timing, (30, None, True))
        for ttft in (12000, 15000, -1, True, float("inf")):
            timing = pi.request_timing(self.record(), self.record(duration=12000, ttft=ttft)["message"])
            self.assertEqual(timing, (12, None, True))

    def test_weighted_rate_and_wait_sample_count_survive_flush_and_restart(self):
        self.write(self.record(duration=12000, ttft=2000), self.record(output=400, elapsed=40))
        perf, _ = self.scan(with_ledger=True)
        self.assertEqual((perf["o"], perf["g"], perf["tps"], perf["n"], perf["en"]), (1000, 50, 20, 2, 1))
        import shutil
        shutil.rmtree(self.cache, ignore_errors=True)   # 重启：缓存没了，只剩账本和日志
        after, _ = self.scan(with_ledger=True)
        self.assertEqual(after, perf)
        with open(self.ledger_path, encoding="utf-8") as handle:
            stored = next(iter(json.load(handle)["tools"]["pi"].values()))
        self.assertEqual(stored["perf"]["fixture/m"]["en"], 1)

    def test_parser_upgrade_replaces_old_duration_in_ledger(self):
        self.write(self.record(elapsed=45, duration=12000, ttft=2000))
        # 旧口径记账：同一条请求被记成端到端 45 秒、口径版本更老
        old_day = {"in": 100, "out": 600, "cr": 0, "cw": 0, "reason": 0, "cost": 0,
                   "perf": {"fixture/m": {"o": 600, "g": 45, "n": 1}},
                   "models": {"fixture/m": {"in": 100, "out": 600}}, "hours": [0] * 24}
        old_day["hours"][8] = 700
        sources = {"s": {"2026-12-15": dict(old_day, _accounting_version=pi.PARSER_VERSION - 1)}}
        book = ledger.Ledger(self.ledger_path, today=date(2026, 12, 15)).open()
        book.reconcile("pi", {"2026-12-15": old_day}, sources)
        self.assertIsNone(book.flush())
        perf, result = self.scan(with_ledger=True)
        self.assertEqual((perf["tps"], perf["g"], perf["n"]), (60, 10, 1))
        self.assertEqual(result["in"] + result["out"], 700)
        self.assertEqual(self.scan(with_ledger=True)[0], perf)


if __name__ == "__main__":
    unittest.main()
