"""额度缓存与读数的信任边界：只用合成字典和固定时钟。"""
import copy
import os
import unittest

import codex_support  # noqa: F401  先把 tests/collector 放进导入路径
from collector.quotas import common
from rewrite_support import CollectorTestCase


class ReviewPureBoundaryTests(CollectorTestCase):
    def store(self, root):
        path = common.state_path(common.CACHE_FILE)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        common.write_json(path, root)
        return path

    def test_success_cache_ttl_and_clock_skew_boundaries(self):
        now = 2_000_000_000
        for age, trusted in ((0, True), (299, True), (300, True), (301, False),
                             (-299, True), (-300, True), (-301, False)):
            with self.subTest(age=age):
                self.store({"providers": {"zed": {"marker": "synthetic-A", "fetched_at": now - age,
                                                   "quota": {"available": True, "windows": []}}}})
                result = common.cached_quota("zed", "synthetic-A", 300, now)
                self.assertEqual(result is not None, trusted)

    def test_cache_identity_and_stale_snapshot_are_isolated(self):
        root = {"providers": {"zed": {"marker": "synthetic-A", "fetched_at": 1000,
                                       "quota": {"available": True,
                                                 "windows": [{"id": "week", "used_pct": 42}]}}}}
        original = copy.deepcopy(root)
        path = self.store(root)
        self.assertIsNone(common.cached_quota("zed", "synthetic-B", 300, 1001))
        self.assertIsNone(common.cached_quota("cursor", "synthetic-A", 300, 1001))
        stale = common.cached_quota("zed", "synthetic-A", 300, 1001, stale=True)
        self.assertTrue(stale["stale"])
        self.assertEqual(stale["source"], "cache")
        stale["windows"][0]["used_pct"] = 99
        fresh = common.cached_quota("zed", "synthetic-A", 300, 1001)
        self.assertEqual(fresh["windows"][0]["used_pct"], 42)
        self.assertNotIn("stale", fresh)
        self.assertEqual(common.load_json(path, None), original)

    def test_failure_backoff_is_bound_to_identity_and_time(self):
        now = 2_000_000_000
        root = {"providers": {"minimax": {"marker": "synthetic-A", "attempted_at": now,
                                           "attempt_result": "empty"}}}
        self.store(root)
        self.assertIsNone(common.recent_attempt("minimax", "synthetic-B", 300, now))
        for age, expected in ((300, "empty"), (301, None), (-300, "empty"), (-301, None)):
            with self.subTest(age=age):
                root["providers"]["minimax"]["attempted_at"] = now - age
                self.store(root)
                self.assertEqual(common.recent_attempt("minimax", "synthetic-A", 300, now), expected)
        for invalid_time in (None, True, "nan", float("inf")):
            with self.subTest(time=invalid_time):
                root["providers"]["minimax"]["attempted_at"] = invalid_time
                self.store(root)
                self.assertIsNone(common.recent_attempt("minimax", "synthetic-A", 300, now))

    def test_unknown_percentage_is_distinct_from_a_valid_zero(self):
        for value in (None, True, False, "", "nan", float("inf"), float("-inf"), "unknown"):
            with self.subTest(value=value):
                window = common.window("week", "synthetic week", used_pct=value, usage_known=False)
                self.assertIsNone(window["used_pct"])
                self.assertFalse(window["usage_known"])
        for zero in (0, 0.0, "0"):
            with self.subTest(value=zero):
                window = common.window("week", "synthetic week", used_pct=zero)
                self.assertEqual(window["used_pct"], 0)
                self.assertTrue(window["usage_known"])


if __name__ == "__main__":
    unittest.main()
