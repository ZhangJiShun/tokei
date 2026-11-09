"""账本对账：规整幂等 + 「原始来源日 == 账本快照」快路径与完整路径结果一致。"""
import copy
import json
import os
import tempfile
import unittest
from datetime import date, timedelta
from pathlib import Path
from unittest import mock

from test_codex_limits import USAGE as U


def sample_days(today):
    old = (date.today() - timedelta(days=40)).isoformat()
    perf = {"gpt-5": {"o": 3, "n": 2, "g": 1.25, "th": {"1": 2}, "t": {"0": 1}}}
    day = {"in": 10, "out": 5, "cr": 3, "cw": 0, "cost": 0.5, "_accounting_version": 2,
           "models": {"m": {"in": 10, "out": 5, "cr": 3, "cw": 0, "reason": 0, "cost": 0.5}},
           "hours": [0] * 23 + [15], "perf": perf, "sessions": ["a", "b"]}
    return {old: copy.deepcopy(day), today: copy.deepcopy(day)}


class LedgerOneSideTests(unittest.TestCase):
    def test_normalization_is_idempotent_and_survives_json(self):
        raw = {"in": 1, "out": 2.5, "x": None, "_v": -3, "hours": None,
               "sessions": {"b", "a"}, "projects": ["z", "z", "y"],
               "models": {"m": {"in": 1, "cost": 0.1, "ignored": None}},
               "perf": {"m": {"o": 1, "n": 1, "g": 0.1 + 0.2, "th": {"1": 1}}},
               "_sources": {"x": {}}}
        once = U._ledger_values({}, raw)
        self.assertEqual(U._ledger_values({}, once), once)
        again = json.loads(json.dumps(once))
        self.assertEqual(U._ledger_values({}, again), again)

    def run_rounds(self, fast, rounds):
        with tempfile.TemporaryDirectory() as tmp, \
                mock.patch.object(U, "_LEDGER_FILE", str(Path(tmp) / "ledger.json")), \
                mock.patch.object(U, "_LEDGER_FAST_EQUAL", fast):
            U._LEDGER_CACHE.update(data=None, dirty=False, urgent=False)
            today = date.today().isoformat()
            results = []
            for step in rounds:
                days = sample_days(today)
                step(days, today)
                sources = {"file-a": days, "file-b": copy.deepcopy(sample_days(today))}
                merged = U.ledger_reconcile("claude", {}, sources)
                U.ledger_flush()
                U._LEDGER_CACHE.update(data=None, dirty=False, urgent=False)
                results.append((json.dumps(merged, sort_keys=True, default=sorted),
                                json.dumps(U._load_ledger()["tools"]["claude"], sort_keys=True)))
            U._LEDGER_CACHE.update(data=None, dirty=False, urgent=False)
            return results

    def test_fast_equal_path_matches_full_normalization(self):
        def same(days, today): pass

        def bump(days, today): days[today]["in"] += 7

        def sets(days, today): days[today]["sessions"] = {"a", "c"}

        def drop(days, today): days.pop(next(iter(days)))
        rounds = [same, same, bump, bump, sets, same, drop, same]
        self.assertEqual(self.run_rounds(True, rounds), self.run_rounds(False, rounds))


if __name__ == "__main__":
    unittest.main()
