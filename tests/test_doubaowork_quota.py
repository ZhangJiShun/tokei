"""豆包 Work 额度投影缓存（新采集器 collector/tools/doubaowork.py 的 quota()）：只校验投影文件，不读凭据、不联网。"""
import copy
import json
import os
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)) + "/collector")
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from collector.tools import doubaowork
from rewrite_support import CollectorTestCase

NOW = 1800000000


class DoubaoWorkQuotaTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        # 状态目录指到临时目录，开关写在 config.json 里
        self.state = Path(self.work) / "state"
        self.state.mkdir()
        patcher = mock.patch.dict(os.environ, {"TOKEI_HOME": str(self.state)})
        patcher.start()
        self.addCleanup(patcher.stop)
        self.path = self.state / "doubaowork_quota_cache.json"
        self.set_flag(True)
        self.raw = {"version": 1, "status": "connected", "updated": 1800000000, "windows": [
            {"window_type": 1, "used_percent": 0, "start_time_ms": 0, "end_time_ms": 0,
             "less_than_one_percent": False},
            {"window_type": 2, "used_percent": 20, "start_time_ms": 1799900000000,
             "end_time_ms": 1800504800000, "less_than_one_percent": False}]}

    def set_flag(self, flag):
        with open(self.state / "config.json", "w") as handle:
            json.dump({"doubaowork_quota_enabled": flag}, handle)

    def read(self, value=None):
        self.path.write_text(json.dumps(self.raw if value is None else value))
        return doubaowork.quota(now=NOW)

    def test_off_by_default_and_explicit_boolean_only(self):
        self.path.write_text(json.dumps(self.raw))
        # 没有 config.json、或值不是严格的 True：不读额度缓存
        (self.state / "config.json").unlink()
        with mock.patch.object(doubaowork, "read_limited", side_effect=AssertionError("disabled must not read cache")):
            self.assertIsNone(doubaowork.quota())
            for flag in [None, False, 1, "true"]:
                self.set_flag(flag)
                self.assertIsNone(doubaowork.quota())

    def test_exact_zero_full_and_under_one_percent(self):
        for amount in [0, 20, 100, 0.25]:
            self.raw["windows"][0]["used_percent"] = amount
            self.assertEqual(self.read()["windows"][0]["used_percent"], amount)
        self.raw["windows"][0]["less_than_one_percent"] = True
        self.assertTrue(self.read()["windows"][0]["less_than_one_percent"])

    def test_only_projected_fields_reach_snapshot(self):
        self.raw["token"] = "synthetic-secret"
        self.raw["windows"][0]["account_id"] = "synthetic-account"
        clean = self.read()
        self.assertEqual(set(clean), {"version", "status", "updated", "windows"})
        self.assertNotIn("synthetic", json.dumps(clean))
        self.assertNotIn("tokens", clean)

    def test_invalid_percent_time_and_duplicate_windows_are_unknown(self):
        cases = [("used_percent", -1), ("used_percent", 101), ("used_percent", True),
                 ("used_percent", "20"), ("used_percent", float("nan")),
                 ("end_time_ms", -1), ("start_time_ms", True),
                 ("less_than_one_percent", 1), ("window_type", 3)]
        for field, value in cases:
            raw = copy.deepcopy(self.raw)
            raw["windows"][0][field] = value
            with self.subTest(field=field, value=value):
                self.assertIsNone(self.read(raw))
        raw = copy.deepcopy(self.raw)
        raw["windows"][1]["window_type"] = 1
        self.assertIsNone(self.read(raw))

    def test_stale_cache_retains_original_timestamp_for_stale_ui(self):
        self.raw["updated"] -= 3600
        self.assertEqual(self.read()["updated"], self.raw["updated"])
        self.raw["status"] = "unavailable"
        self.assertEqual(self.read()["status"], "unavailable")
        self.raw["updated"] = 1800000301
        self.assertIsNone(self.read())

    def test_missing_truncated_and_oversized_cache_are_unknown(self):
        self.assertIsNone(doubaowork.quota())
        for data in [b"{", b"x" * 65537, b"null", b"[]"]:
            self.path.write_bytes(data)
            self.assertIsNone(doubaowork.quota())

    def balance_raw(self):
        return {"version": 1, "status": "connected", "updated": 1800000000, "windows": [], "balance": {
            "total": 14443, "summaries": [{"category": 1, "remaining": 7200}, {"category": 3, "remaining": 7243}],
            "items": [{"name": "小豆体验套餐", "category": 1, "used": 0, "total": 7200, "used_percent": 0,
                       "end_time_ms": 1798256400000, "time_type": 2},
                      {"name": "活动赠送额度", "category": 3, "used": 57, "total": 200, "used_percent": 28.5,
                       "end_time_ms": 1796874780000, "time_type": 2}],
            "has_more": True}}

    def test_quota_packages_without_windows_are_connected(self):
        clean = self.read(self.balance_raw())
        self.assertEqual(clean["status"], "connected")
        self.assertEqual(clean["windows"], [])
        self.assertEqual(clean["balance"]["total"], 14443)
        self.assertEqual(clean["balance"]["items"][1]["used"], 57)
        self.assertTrue(clean["balance"]["has_more"])

    def test_quota_package_extra_fields_are_dropped_and_bad_rows_reject(self):
        raw = self.balance_raw()
        raw["balance"]["items"][0]["account_id"] = "synthetic-account"
        raw["balance"]["token"] = "synthetic-secret"
        self.assertNotIn("synthetic", json.dumps(self.read(raw)))
        for field, value in [("used", -1), ("used", "57"), ("end_time_ms", -1), ("name", "x" * 41),
                             ("used_percent", 101), ("category", "1")]:
            raw = self.balance_raw()
            raw["balance"]["items"][1][field] = value
            with self.subTest(field=field, value=value):
                self.assertIsNone(self.read(raw))
        raw = self.balance_raw()
        raw["balance"] = {"total": None, "items": []}
        self.assertIsNone(self.read(raw))

    def test_quota_reaches_collector_without_local_conversations(self):
        self.path.write_text(json.dumps(self.raw))
        with mock.patch.object(doubaowork.time, "time", return_value=NOW):
            result = doubaowork.scan(self.book, self.ranges, cache_dir=self.cache)
        self.assertEqual(result["ranges"]["today"]["sessions"], 0)
        self.assertEqual(result["quota"]["windows"][1]["used_percent"], 20)
        self.assertNotIn("tokens", result)


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
