"""账本对账：规整幂等，以及每轮落盘重读与全程内存两条路径的结果一致。"""
import copy
import json
import os
import unittest
from datetime import date, timedelta
from unittest import mock

import codex_support  # noqa: F401  先把 tests/collector 放进导入路径
from collector.core import ledger as ledger_module
from collector.core.ledger import Ledger
from rewrite_support import CollectorTestCase

TODAY = date(2026, 12, 15)


def sample_days(today):
    old = (today - timedelta(days=40)).isoformat()
    perf = {"gpt-5": {"o": 3, "n": 2, "g": 1.25, "th": {"1": 2}, "t": {"0": 1}}}
    day = {"in": 10, "out": 5, "cr": 3, "cw": 0, "cost": 0.5, "_accounting_version": 2,
           "models": {"m": {"in": 10, "out": 5, "cr": 3, "cw": 0, "reason": 0, "cost": 0.5}},
           "hours": [0] * 23 + [15], "perf": perf, "sessions": ["a", "b"]}
    return {old: copy.deepcopy(day), today.isoformat(): copy.deepcopy(day)}


class LedgerOneSideTests(CollectorTestCase):
    def test_normalization_is_idempotent_and_survives_json(self):
        raw = {"in": 1, "out": 2.5, "x": None, "_v": -3, "hours": None,
               "sessions": {"b", "a"}, "projects": ["z", "z", "y"],
               "models": {"m": {"in": 1, "cost": 0.1, "ignored": None}},
               "perf": {"m": {"o": 1, "n": 1, "g": 0.1 + 0.2, "th": {"1": 1}}},
               "_sources": {"x": {}}}
        once = ledger_module.combine({}, raw)
        self.assertEqual(ledger_module.combine({}, once), once)
        again = json.loads(json.dumps(once))
        self.assertEqual(ledger_module.combine({}, again), again)

    def run_rounds(self, reload_each_round, rounds):
        path = os.path.join(self.work, f"ledger-{reload_each_round}.json")
        patch = mock.patch.object(ledger_module, "TODAY_FLUSH_INTERVAL", 0)   # 今天的数据默认隔几秒才落盘
        patch.start()
        self.addCleanup(patch.stop)
        book = Ledger(path, today=TODAY).open()
        results = []
        for step in rounds:
            days = sample_days(TODAY)
            step(days, TODAY.isoformat())
            sources = {"file-a": days, "file-b": sample_days(TODAY)}
            merged = book.reconcile("claude", {}, sources)
            self.assertIsNone(book.flush())
            if reload_each_round:
                book = Ledger(path, today=TODAY).open()
            results.append((json.dumps(merged, sort_keys=True, default=sorted),
                            json.dumps(book.data["tools"]["claude"], sort_keys=True)))
        return results

    def test_reload_each_round_matches_in_memory_rounds(self):
        def same(days, today): pass

        def bump(days, today): days[today]["in"] += 7

        def sets(days, today): days[today]["sessions"] = {"a", "c"}

        def drop(days, today): days.pop(next(iter(days)))
        rounds = [same, same, bump, bump, sets, same, drop, same]
        self.assertEqual(self.run_rounds(True, rounds), self.run_rounds(False, rounds))


if __name__ == "__main__":
    unittest.main()
