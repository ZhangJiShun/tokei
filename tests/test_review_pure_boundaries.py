"""Quota trust boundaries, using synthetic dictionaries and a fixed clock only."""
import copy
import unittest
from unittest import mock

from test_codex_limits import USAGE as U


class ReviewPureBoundaryTests(unittest.TestCase):
    def test_success_cache_ttl_and_clock_skew_boundaries(self):
        now = 2_000_000_000
        for age, trusted in ((0, True), (299, True), (300, True), (301, False),
                             (-299, True), (-300, True), (-301, False)):
            with self.subTest(age=age):
                root = {"providers": {"zed": {"marker": "synthetic-A", "fetched_at": now - age,
                                               "quota": {"available": True, "windows": []}}}}
                with mock.patch.object(U, "_load_json", return_value=root):
                    result = U._cached_provider_quota("zed", "synthetic-A", 300, now_epoch=now)
                self.assertEqual(result is not None, trusted)

    def test_cache_identity_and_stale_snapshot_are_isolated(self):
        root = {"providers": {"zed": {"marker": "synthetic-A", "fetched_at": 1000,
                                       "quota": {"available": True,
                                                 "windows": [{"id": "week", "used_pct": 42}]}}}}
        original = copy.deepcopy(root)
        with mock.patch.object(U, "_load_json", return_value=root):
            self.assertIsNone(U._cached_provider_quota("zed", "synthetic-B", 300, now_epoch=1001))
            self.assertIsNone(U._cached_provider_quota("cursor", "synthetic-A", 300, now_epoch=1001))
            stale = U._cached_provider_quota("zed", "synthetic-A", 300, now_epoch=1001, stale=True)
            self.assertTrue(stale["stale"])
            self.assertEqual(stale["source"], "cache")
            stale["windows"][0]["used_pct"] = 99
            fresh = U._cached_provider_quota("zed", "synthetic-A", 300, now_epoch=1001)
        self.assertEqual(fresh["windows"][0]["used_pct"], 42)
        self.assertNotIn("stale", fresh)
        self.assertEqual(root, original)

    def test_failure_backoff_is_bound_to_identity_and_time(self):
        now = 2_000_000_000
        root = {"providers": {"minimax": {"marker": "synthetic-A", "attempted_at": now,
                                           "attempt_result": "empty"}}}
        with mock.patch.object(U, "_load_json", return_value=root):
            self.assertIsNone(U._provider_quota_recent_attempt_result("minimax", "synthetic-B", 300, now))
            for age, expected in ((300, "empty"), (301, None), (-300, "empty"), (-301, None)):
                with self.subTest(age=age):
                    root["providers"]["minimax"]["attempted_at"] = now - age
                    self.assertEqual(U._provider_quota_recent_attempt_result("minimax", "synthetic-A", 300, now), expected)
            for invalid_time in (None, True, "nan", float("inf")):
                with self.subTest(time=invalid_time):
                    root["providers"]["minimax"]["attempted_at"] = invalid_time
                    self.assertIsNone(U._provider_quota_recent_attempt_result("minimax", "synthetic-A", 300, now))

    def test_unknown_percentage_is_distinct_from_a_valid_zero(self):
        for value in (None, True, False, "", "nan", float("inf"), float("-inf"), "unknown"):
            with self.subTest(value=value):
                window = U._provider_window("week", "synthetic week", used_pct=value, usage_known=False)
                self.assertIsNone(window["used_pct"])
                self.assertFalse(window["usage_known"])
        for zero in (0, 0.0, "0"):
            with self.subTest(value=zero):
                window = U._provider_window("week", "synthetic week", used_pct=zero)
                self.assertEqual(window["used_pct"], 0)
                self.assertTrue(window["usage_known"])
