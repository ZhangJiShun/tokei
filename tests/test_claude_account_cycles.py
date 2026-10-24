import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from test_codex_limits import USAGE

DAY = 86400
ORG_A = "bdd716b7-1111-4222-8333-444455556666"
ORG_B = "ea7f7362-aaaa-4bbb-8ccc-ddddeeeeffff"


def _account(org, number, q7, reset, updated, live=False):
    return {"org": org, "number": number, "live": live, "q7": q7, "q7_reset": reset,
            "q_updated": updated, "q7_stale": not live}


class ClaudeAccountHelpersTests(unittest.TestCase):
    def test_accounts_only_count_with_two_or_more(self):
        one = {"claude": {"accounts": [_account(ORG_A, 1, 10, 9 * DAY, 100)]}}
        two = {"claude": {"accounts": [_account(ORG_A, 1, 10, 9 * DAY, 100),
                                       _account(ORG_B, 2, 20, 9 * DAY, 200, live=True)]}}
        self.assertEqual(USAGE._claude_accounts(one), [])
        self.assertEqual(USAGE._claude_accounts({}), [])
        self.assertEqual(USAGE._claude_accounts({"claude": {"accounts": "junk"}}), [])
        self.assertEqual([a["org"] for a in USAGE._claude_accounts(two)], [ORG_A, ORG_B])

    def test_signed_out_account_keeps_its_own_anchor_until_its_reset_passes(self):
        anchors = {}
        accounts = [_account(ORG_A, 1, 77, 5 * DAY, 100),          # 没登录，重置时间还没到：照记
                    _account(ORG_B, 2, 4, 6 * DAY, 200, live=True),
                    _account("c0ffee00-0000-4000-8000-000000000000", 3, 9, 1 * DAY, 50)]  # 重置时间已过：不记
        self.assertTrue(USAGE._record_account_anchors(anchors, accounts, now=2 * DAY))
        self.assertEqual(sorted(anchors), ["claude@" + ORG_A, "claude@" + ORG_B])
        self.assertEqual(anchors["claude@" + ORG_A][0]["max_used"], 77.0)
        self.assertEqual(anchors["claude@" + ORG_A][0]["last_seen"], 100)

    def test_tokens_follow_the_switch_timeline(self):
        # A 在 [100, 200)，B 在 [200, 400)，A 又在 [400, 现在)。
        segments = [(100, 200, ORG_A), (200, 400, ORG_B), (400, None, ORG_A)]
        events = [(50, "d", 1000),    # 第一条记录之前：谁也不算
                  (150, "d", 10), (250, "d", 20), (399, "d", 40), (450, "d", 80)]
        self.assertEqual(USAGE._quota_account_tokens(events, segments, ORG_A, 0, 500), 90)
        self.assertEqual(USAGE._quota_account_tokens(events, segments, ORG_B, 0, 500), 60)
        # 周期窗口把时间段截短。
        self.assertEqual(USAGE._quota_account_tokens(events, segments, ORG_A, 140, 160), 10)
        self.assertEqual(USAGE._quota_account_tokens(events, segments, ORG_A, 400, 400), 0)
        self.assertEqual(USAGE._quota_account_tokens(events, [], ORG_A, 0, 500), 0)

    def test_timeline_file_roundtrip_and_junk(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp, "claude_accounts.json")
            path.write_text(json.dumps({"timeline": [
                {"t": 300, "org": ORG_B}, {"t": 100, "org": ORG_A}, {"t": "x", "org": ORG_A}, "nope", {"t": 5}]}))
            self.assertEqual(USAGE._claude_account_segments(str(path)),
                             [(100, 300, ORG_A), (300, None, ORG_B)])
            self.assertEqual(USAGE._claude_account_segments(str(Path(tmp, "missing.json"))), [])
            path.write_text("not json")
            self.assertEqual(USAGE._claude_account_segments(str(path)), [])


class AccountCyclesDetailTests(unittest.TestCase):
    def _detail(self, payload, anchors, segments, events, charted=("claude", "codex")):
        with mock.patch.object(USAGE, "_quota_detail_inputs", return_value=(payload, {"claude": {}, "codex": {}})), \
             mock.patch.object(USAGE, "_quota_device_ledgers", return_value=([], [])), \
             mock.patch.object(USAGE, "_quota_cycle_specs", return_value=(list(charted), [], anchors)), \
             mock.patch.object(USAGE, "_claude_account_segments", return_value=segments), \
             mock.patch.object(USAGE, "_quota_claude_events", return_value=events):
            return USAGE.build_quota_detail()

    def test_two_accounts_replace_the_mixed_claude_cycles(self):
        now = int(USAGE.datetime.now().timestamp())
        reset = now + 3 * DAY
        payload = {"claude": {"accounts": [_account(ORG_A, 1, 77, reset, now - 600),
                                           _account(ORG_B, 2, 4, reset, now - 30, live=True)]}}
        anchors = {
            "claude": [{"reset": reset, "max_used": 50}],
            "codex": [{"reset": reset, "max_used": 20}],
            "claude@" + ORG_A: [{"reset": reset, "max_used": 77}],
            "claude@" + ORG_B: [{"reset": reset, "max_used": 4}],
        }
        start = reset - 7 * DAY
        segments = [(start, start + 1000, ORG_A), (start + 1000, None, ORG_B)]
        events = [(start + 500, "d", 700), (start + 2000, "d", 30)]
        result = self._detail(payload, anchors, segments, events)
        by_account = {c.get("account"): c for c in result["cycles"] if c["tool"] == "claude"}
        self.assertEqual(set(by_account), {ORG_A, ORG_B})          # 没有混合的 claude 周期
        self.assertEqual(by_account[ORG_A]["tokens"], 700)
        self.assertEqual(by_account[ORG_B]["tokens"], 30)
        self.assertTrue(by_account[ORG_A]["tokens_known"])
        self.assertEqual(by_account[ORG_A]["used_pct"], 77)
        self.assertFalse(by_account[ORG_A]["approx"])
        self.assertEqual([c["tool"] for c in result["cycles"] if c["tool"] == "codex"], ["codex"])

    def test_cycle_that_starts_before_the_timeline_does_not_claim_tokens(self):
        now = int(USAGE.datetime.now().timestamp())
        reset = now + 3 * DAY
        payload = {"claude": {"accounts": [_account(ORG_A, 1, 77, reset, now - 600),
                                           _account(ORG_B, 2, 4, reset, now - 30, live=True)]}}
        anchors = {"claude@" + ORG_A: [{"reset": reset, "max_used": 77}],
                   "claude@" + ORG_B: [{"reset": reset, "max_used": 4}]}
        segments = [(now - 600, None, ORG_B)]       # 换号记录只从十分钟前开始
        result = self._detail(payload, anchors, segments, [(now - 100, "d", 999)], charted=("claude",))
        for cycle in result["cycles"]:
            self.assertFalse(cycle["tokens_known"])
            self.assertEqual(cycle["tokens"], 0)

    def test_single_account_keeps_the_plain_claude_cycles(self):
        now = int(USAGE.datetime.now().timestamp())
        reset = now + 3 * DAY
        payload = {"claude": {"q7": 30, "q7_reset": reset}}
        anchors = {"claude": [{"reset": reset, "max_used": 30}]}
        result = self._detail(payload, anchors, [], [], charted=("claude",))
        self.assertEqual(len(result["cycles"]), 1)
        self.assertNotIn("account", result["cycles"][0])


if __name__ == "__main__":
    unittest.main()
