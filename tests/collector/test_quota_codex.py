"""Codex 额度：工具用量给额度的中间数据（_quota_inputs）和结果摆放（place）。

新旧逐字段对比在 test_quota_cases.py（样本 fixtures/quotas/codex/）；这里补样本覆盖不到的两头：
日志里读数和逐小时用量怎么挑出来，以及结果放进输出的哪里。
"""

import json
import os

from collector.core import output
from collector.quotas import codex as quota
from collector.tools import codex
from rewrite_support import CODEX_FIXTURE, CollectorTestCase, read_lines, write_lines

NAME = os.path.basename(CODEX_FIXTURE)


def notice(timestamp, limits):
    """只带额度读数、没有用量的通知（Codex 常这样写）。"""
    record = {"timestamp": timestamp, "type": "event_msg",
              "payload": {"type": "token_count", "info": None, "rate_limits": limits}}
    return (json.dumps(record) + "\n").encode()


class QuotaInputsTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        lines = read_lines(CODEX_FIXTURE)
        # 第二次回复改记 Reserve，再加一条更晚的、只有读数的通知
        lines[-1] = lines[-1].replace(b'"limit_id":"codex"', b'"limit_id":"base_model_inference"')
        self.other = {"limit_id": "codex_other", "plan_type": "pro",
                      "primary": {"used_percent": 5.0, "window_minutes": 300, "resets_at": 1797300000}}
        lines.append(notice("2026-12-10T09:00:00.000Z", self.other))
        self.path = os.path.join(self.codex_sessions(), "2026", "12", "10", NAME)
        write_lines(self.path, lines)

    def scan(self, cache=None):
        return codex.scan(self.book, self.ranges, cache_dir=cache or self.cache)

    def test_latest_readings_per_kind(self):
        limits = self.scan()["_quota_inputs"]["limits"]
        self.assertEqual(limits["codex"][0], "2026-12-10T02:23:11.743000+00:00")
        self.assertEqual(limits["codex"][1]["limit_id"], "codex")
        self.assertEqual(limits["reserve"][0], "2026-12-10T02:23:16.075000+00:00")
        self.assertEqual(limits["reserve"][1]["limit_id"], "base_model_inference")
        self.assertEqual(limits["any"], ["2026-12-10T09:00:00+00:00", self.other])

    def test_hours_split_between_main_and_reserve(self):
        days = self.scan()["_quota_inputs"]["days"]
        main, reserve = days["main"]["2026-12-10"], days["reserve"]["2026-12-10"]
        self.assertEqual((main["in"], main["out"]), (35704, 151))
        self.assertEqual((reserve["in"], reserve["out"]), (36002, 172))
        # 两次回复都在北京时间 10 点
        self.assertEqual(main["hours"][10], 35704 + 151)
        self.assertEqual(reserve["hours"][10], 36002 + 172)
        self.assertEqual(sum(main["hours"]) + sum(reserve["hours"]), 35855 + 36174)

    def test_warm_cache_and_resume_keep_readings(self):
        cold = self.scan()["_quota_inputs"]
        self.assertEqual(self.scan()["_quota_inputs"], cold)
        later = {"limit_id": "codex", "plan_type": "plus",
                 "primary": {"used_percent": 9.0, "window_minutes": 300, "resets_at": 1797310000}}
        with open(self.path, "ab") as handle:
            handle.write(notice("2026-12-10T10:00:00.000Z", later))
        resumed = self.scan()["_quota_inputs"]
        fresh = self.scan(cache=os.path.join(self.work, "cold-cache"))["_quota_inputs"]
        self.assertEqual(resumed, fresh)
        self.assertEqual(resumed["limits"]["codex"], ["2026-12-10T10:00:00+00:00", later])
        self.assertEqual(resumed["limits"]["reserve"], cold["limits"]["reserve"])

    def test_inputs_are_dropped_from_output(self):
        result = output.collect({"codex": self.scan_for_output}, ["codex"], cache_dir=self.cache)
        self.assertNotIn("_quota_inputs", result["codex"])

    def scan_for_output(self, book, ranges, cache_dir=None):
        return codex.scan(self.book, self.ranges, cache_dir=cache_dir)


class PlaceTests(CollectorTestCase):
    def test_fields_identity_and_errors(self):
        result = {"codex": {"ranges": {}}, "quota_identity": {}, "errors": {}}
        quota.place(result, {"p5": 10.0, "plan": "plus", "identity": "a" * 64, "auth_expired": True,
                             "_errors": {"codex_reset_cards": "ValueError: x"}})
        self.assertEqual(result["codex"], {"ranges": {}, "p5": 10.0, "plan": "plus", "auth_expired": True})
        self.assertEqual(result["quota_identity"], {"codex": "a" * 64})
        self.assertEqual(result["errors"], {"codex_reset_cards": "ValueError: x"})

    def test_identity_must_be_a_fingerprint(self):
        result = {"quota_identity": {}}
        quota.place(result, {"p5": None, "identity": "short"})
        self.assertEqual(result["quota_identity"], {})
        self.assertEqual(result["codex"], {"p5": None})

    def test_failed_query_leaves_empty_fields(self):
        result = {"codex": {"ranges": {}}}
        quota.place(result, {})
        self.assertIsNone(result["codex"]["p5"])
        self.assertIs(result["codex"]["p5_stale"], False)
        self.assertNotIn("auth_expired", result["codex"])
        self.assertNotIn("quota_identity", result)
