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

NOW = 1_800_000_000


def window(kind, pct, start, end):
    return {"window_type": kind, "used_percent": pct, "start_time_ms": start, "end_time_ms": end,
            "less_than_one_percent": False}


class DoubaoQuotaProjectionTests(CollectorTestCase):
    def setUp(self) -> None:
        super().setUp()
        # 状态目录指到临时目录，开关写在 config.json 里
        self.state = Path(self.work) / "state"
        self.state.mkdir()
        patcher = mock.patch.dict(os.environ, {"TOKEI_HOME": str(self.state)})
        patcher.start()
        self.addCleanup(patcher.stop)
        self.path = self.state / "doubaowork_quota_cache.json"
        self.set_flag(True)
        self.raw = {"version": 1, "status": "connected", "updated": NOW,
                    "windows": [window(1, 0, 0, 0), window(2, 20, 1_799_900_000_000, 1_800_504_800_000)]}

    def set_flag(self, flag):
        with open(self.state / "config.json", "w") as handle:
            json.dump({"doubaowork_quota_enabled": flag}, handle)

    def read(self, value=None):  # 写入缓存文件再读投影
        document = self.raw if value is None else value
        self.path.write_text(json.dumps(document))
        return doubaowork.quota(now=NOW)

    def variant(self, window_index, **changes):
        """复制一份缓存，把指定窗口的某些字段改掉。"""
        clone = copy.deepcopy(self.raw)
        clone["windows"][window_index].update(changes)
        return clone

    def test_disabled_unless_flag_is_exactly_true(self):
        self.path.write_text(json.dumps(self.raw))
        # 没有 config.json、或值不是严格的 True：不读额度缓存
        (self.state / "config.json").unlink()
        tripwire = AssertionError("disabled must not read cache")
        with mock.patch.object(doubaowork, "read_limited", side_effect=tripwire):
            self.assertIsNone(doubaowork.quota())
            for flag in (None, False, 1, "true"):
                self.set_flag(flag)
                self.assertIsNone(doubaowork.quota())

    def test_zero_full_and_sub_one_percent_values_pass_through(self):
        for amount in (0, 20, 100, 0.25):
            shown = self.read(self.variant(0, used_percent=amount))["windows"][0]["used_percent"]
            self.assertEqual(shown, amount)
        flagged = self.read(self.variant(0, less_than_one_percent=True))
        self.assertIs(flagged["windows"][0]["less_than_one_percent"], True)

    def test_unlisted_fields_never_reach_the_snapshot(self):
        dirty = self.variant(0, account_id="synthetic-account")
        dirty["token"] = "synthetic-secret"
        clean = self.read(dirty)
        self.assertEqual(sorted(clean), ["status", "updated", "version", "windows"])
        self.assertNotIn("synthetic", json.dumps(clean, sort_keys=True))
        self.assertFalse("tokens" in clean)

    def test_bad_percent_time_or_duplicate_windows_read_as_unknown(self):
        bad_values = {"used_percent": [-1, 101, True, "20", float("nan")], "end_time_ms": [-1],
                      "start_time_ms": [True], "less_than_one_percent": [1], "window_type": [3]}
        for field, choices in bad_values.items():
            for value in choices:
                with self.subTest(field=field, value=value):
                    self.assertIsNone(self.read(self.variant(0, **{field: value})))
        self.assertIsNone(self.read(self.variant(1, window_type=1)))

    def test_old_cache_keeps_its_timestamp_so_the_ui_can_mark_it_stale(self):
        self.raw["updated"] = NOW - 3600
        self.assertEqual(self.read()["updated"], NOW - 3600)
        self.raw.update(status="unavailable")
        self.assertEqual(self.read().get("status"), "unavailable")
        self.raw["updated"] = NOW + 301  # 来自未来太远：不可信
        self.assertEqual(self.read(), None)

    def test_absent_truncated_or_oversized_cache_reads_as_unknown(self):
        self.assertIsNone(doubaowork.quota())
        for blob in (b"{", b"x" * 65537, b"null", b"[]"):
            self.path.write_bytes(blob)
            self.assertIsNone(doubaowork.quota())

    def balance_raw(self):  # 只有套餐余额、没有窗口的缓存
        return {"version": 1, "status": "connected", "updated": 1800000000, "windows": [], "balance": {
            "total": 14443, "summaries": [{"category": 1, "remaining": 7200}, {"category": 3, "remaining": 7243}],
            "items": [{"name": "小豆体验套餐", "category": 1, "used": 0, "total": 7200, "used_percent": 0,
                       "end_time_ms": 1798256400000, "time_type": 2},
                      {"name": "活动赠送额度", "category": 3, "used": 57, "total": 200, "used_percent": 28.5,
                       "end_time_ms": 1796874780000, "time_type": 2}],
            "has_more": True}}

    def test_balance_only_cache_counts_as_connected(self):
        clean = self.read(self.balance_raw())
        balance = clean["balance"]
        self.assertEqual((clean["status"], clean["windows"]), ("connected", []))
        self.assertEqual((balance["total"], balance["items"][1]["used"]), (14443, 57))
        self.assertIs(balance["has_more"], True)

    def test_balance_extras_are_stripped_and_malformed_rows_rejected(self):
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

    def test_scan_reports_quota_even_without_local_chats(self):
        self.path.write_text(json.dumps(self.raw), encoding="utf-8")
        with mock.patch.object(doubaowork.time, "time", return_value=NOW):
            result = doubaowork.scan(self.book, self.ranges, cache_dir=self.cache)
        self.assertEqual(result["ranges"]["today"].get("sessions"), 0)
        self.assertEqual(result["quota"]["windows"][1]["used_percent"], self.raw["windows"][1]["used_percent"])
        self.assertTrue("tokens" not in result)


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
