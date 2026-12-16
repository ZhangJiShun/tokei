"""Antigravity 额度周期：用量归属、保留、预测。只用虚构数据，直接测新采集器的 collector/commands。"""
import json
import os
import sys
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from collector.commands import quota_cycles, quota_detail  # noqa: E402
from collector.core.pricing import PriceBook  # noqa: E402
from collector.tools import gemini  # noqa: E402

WEEKLY = "antigravity-gemini-weekly"


class FakeEvents:
    """额度周期只向事件来源要 Antigravity 会话库记录和计价函数；其余工具这里用不到。"""

    def __init__(self, entries, cost=None):
        self.entries = entries
        self.cost = cost

    def claude_paths(self):
        return []

    def claude(self, with_path=False):
        return []

    def codex(self, spans):
        return []

    def gemini_entries(self):
        return self.entries

    def gemini_cost(self, book, model, inp, out, cached, thoughts):
        if self.cost is not None:
            return self.cost
        return gemini.event_cost(book, model, inp, out, cached, thoughts)


class AntigravityQuotaCycleTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        home = Path(self.tmp.name)
        patcher = mock.patch.dict(os.environ, {"HOME": str(home), "TOKEI_HOME": str(home / ".tokei"),
                                               "TZ": "Asia/Shanghai"}, clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.now = 1_800_000_000
        self.book = PriceBook(catalog={}, overrides={}, official={})
        self.anchor_file = home / ".tokei" / "quota_cycles.json"
        self.usage_file = home / ".tokei" / "antigravity_quota_usage.json"

    def event(self, identity, amount=100, model="gemini-flash-worker-agy", offset=-60):
        stamp = datetime.fromtimestamp(self.now + offset, timezone.utc).isoformat()
        return {"id": identity, "ts": stamp, "model": model,
                "in": amount, "out": 20, "cached": amount // 2, "thoughts": 5}

    def cache(self, events, signature="one"):
        entry = {"sid": "ag-session", "rank": 3, "sig": signature, "updated": "2027-01-15",
                 "mtime": 1, "events": events}
        return {"/synthetic/conversations/session.db": entry}

    def payload(self, argon=False):
        windows = [
            {"id": "antigravity-gemini-weekly", "used_pct": 10, "reset": self.now + 6 * 86400 + 23 * 3600},
            {"id": "antigravity-gemini-5h", "used_pct": 40, "reset": self.now + 4 * 3600},
            {"id": "antigravity-3p-weekly", "used_pct": 20, "reset": self.now + 6 * 86400 + 23 * 3600},
            {"id": "antigravity-3p-5h", "used_pct": 80, "reset": self.now + 4 * 3600},
        ]
        if argon:
            windows.append({"id": "antigravity-gemini-argon-weekly", "used_pct": 30,
                            "reset": self.now + 6 * 86400 + 23 * 3600})
        return {"antigravity": {"available": True, "stale": False, "windows": windows}}

    def all_cycles(self, payload, entries, cost=None):
        config = {"sync_dir": os.path.join(self.tmp.name, "no-peers")}
        result = quota_detail.build_quota_detail(payload, {}, FakeEvents(entries, cost), self.book, config, self.now)
        return [cycle for cycle in result["cycles"] if cycle["tool"] == "antigravity"]

    def cycles(self, payload, entries, cost=None):
        return {cycle["window_id"]: cycle for cycle in self.all_cycles(payload, entries, cost) if cycle["current"]}

    def anchors(self):
        return json.loads(self.anchor_file.read_text(encoding="utf-8"))["anchors"]

    def test_gemini_cli_and_duplicate_db_copies_are_excluded(self):
        entries = self.cache([self.event("ag"), self.event("claude", 200, "claude-sonnet-4-6")])
        entry = next(iter(entries.values()))
        entries["/copied/session.db"] = dict(entry, mtime=2)
        entries["/gemini/chats/cli.jsonl"] = dict(entry, rank=2, sid="cli", events=[self.event("cli", 9_000_000)])
        cycles = self.cycles(self.payload(), entries)
        self.assertEqual(len(cycles), 2)
        gemini = cycles["antigravity-gemini-weekly"]
        self.assertEqual(gemini["tokens"], 125, "cached tokens are already part of input")
        self.assertEqual(gemini["usage_scope"], "local")
        self.assertTrue(gemini["projection_available"])
        self.assertEqual(cycles["antigravity-3p-weekly"]["tokens"], 225)
        self.assertEqual(gemini["used_pct"], 10)
        self.assertNotIn("antigravity-gemini-5h", cycles)
        self.assertNotIn("antigravity-3p-5h", cycles)
        self.assertTrue(all(cycle["window"] == "week" for cycle in cycles.values()))

    def test_explicit_argon_pool_is_not_double_counted_as_shared_gemini(self):
        entries = self.cache([self.event("worker"), self.event("argon", 200, "gemini-pro-orchestrator-g1-pro")])
        cycles = self.cycles(self.payload(argon=True), entries)
        self.assertEqual(cycles["antigravity-gemini-weekly"]["tokens"], 125)
        self.assertEqual(cycles["antigravity-gemini-argon-weekly"]["tokens"], 225)
        self.assertEqual(sum(cycles[key]["tokens"] for key in (
            "antigravity-gemini-weekly", "antigravity-gemini-argon-weekly")), 350)

    def test_deleted_logs_retain_usage_and_current_prices_are_reapplied(self):
        entries = self.cache([self.event("one")])
        first = self.cycles(self.payload(), entries)
        after = self.cycles(self.payload(), {}, cost=.42)
        self.assertEqual(first[WEEKLY]["tokens"], after[WEEKLY]["tokens"])
        self.assertEqual(after[WEEKLY]["cost"], .42)
        saved = json.loads(self.usage_file.read_text(encoding="utf-8"))
        self.assertEqual(len(saved["events"]), 1)
        self.assertNotIn("/synthetic", json.dumps(saved), "retain metrics, not source paths or conversation text")

    def test_cycle_boundaries_and_now_are_exact(self):
        entries = self.cache([self.event("before", offset=-3601), self.event("start", offset=-3600),
                              self.event("now", offset=0), self.event("future", offset=1)])
        cycles = self.cycles(self.payload(), entries)
        self.assertEqual(cycles[WEEKLY]["tokens"], 250)

    def test_stale_unknown_and_expired_readings_do_not_become_live_forecasts(self):
        entries = self.cache([self.event("one")])
        payload = self.payload()
        self.cycles(payload, entries)
        payload["antigravity"]["stale"] = True
        cycles = self.cycles(payload, entries)
        self.assertTrue(all(cycle["used_pct"] is None for cycle in cycles.values()))
        self.assertTrue(all(not cycle["projection_available"] for cycle in cycles.values()))
        self.assertEqual(cycles[WEEKLY]["tokens"], 125)
        payload["antigravity"]["stale"] = False
        for window in payload["antigravity"]["windows"]:
            window["reset"] = self.now
        self.assertEqual(quota_detail.antigravity_readings(payload, self.now), {})
        payload = self.payload()
        for window in payload["antigravity"]["windows"]:
            window["usage_known"] = False
        self.assertEqual(quota_detail.antigravity_readings(payload, self.now), {})

    def test_unassigned_models_keep_approximate_forecasts_for_known_usage(self):
        entries = self.cache([self.event("known"), self.event("unknown", model="unassigned")])
        cycles = self.cycles(self.payload(), entries)
        self.assertEqual(cycles[WEEKLY]["tokens"], 125)
        self.assertTrue(cycles[WEEKLY]["projection_available"])
        self.assertTrue(cycles[WEEKLY]["approx"])

    def test_zero_token_unknown_record_does_not_disable_other_pools(self):
        empty = self.event("zero", 0, "unknown")
        empty.update(out=0, thoughts=0)
        cycles = self.cycles(self.payload(), self.cache([self.event("known"), empty]))
        self.assertEqual(cycles[WEEKLY]["tokens"], 125)
        self.assertTrue(cycles[WEEKLY]["projection_available"])
        self.assertFalse(cycles[WEEKLY]["approx"])

    def test_small_positive_weekly_usage_is_ready_for_direct_projection(self):
        payload = self.payload()
        payload["antigravity"]["windows"][0]["used_pct"] = .5
        cycles = self.cycles(payload, self.cache([self.event("known")]))
        self.assertEqual(cycles[WEEKLY]["used_pct"], .5)
        self.assertTrue(cycles[WEEKLY]["projection_available"])

    def test_live_reset_restores_whole_week_after_a_temporary_later_zero(self):
        payload = self.payload()
        window = payload["antigravity"]["windows"][0]
        key = window["id"]
        reset = self.now + 5 * 86400
        later = reset + 12 * 3600
        anchors = {}
        quota_cycles.record_anchor(anchors, key, reset, 4, self.now - 2 * 86400)
        quota_cycles.record_anchor(anchors, key, later, 0, self.now - 36 * 3600)
        window.update(reset=reset + 84, used_pct=7.037526)
        events = [self.event("before", offset=-2 * 86400 - 1),
                  self.event("early", offset=-40 * 3600), self.event("recent")]
        quota_cycles.save_anchors(anchors)

        def gemini_cycles():
            return [c for c in self.all_cycles(payload, self.cache(events)) if c["window_id"] == key]

        active, = gemini_cycles()
        self.assertEqual((active["start"], active["end"]), (reset - 7 * 86400, reset))
        self.assertEqual((active["tokens"], active["used_pct"]), (250, 7.037526))
        self.assertTrue(active["current"] and active["projection_available"])
        self.assertEqual([row["reset"] for row in self.anchors()[key]], [reset])

        self.now = reset + 120
        window.update(reset=reset + 7 * 86400, used_pct=0)
        new, old = gemini_cycles()
        self.assertEqual((new["start"], new["used_pct"], new["tokens"]), (reset, 0, 0))
        self.assertEqual((old["end"], old["tokens"], old["current"]), (reset, 250, False))

    def test_low_usage_live_window_with_confirmed_history_projects_immediately(self):
        payload = self.payload()
        window = payload["antigravity"]["windows"][0]
        reset = window["reset"]
        anchors = {}
        quota_cycles.record_anchor(anchors, window["id"], reset - 7 * 86400, 80, self.now - 86400)
        # 模拟老版本留下的一条没确认过的记录
        anchors[window["id"]].append(dict(reset=reset, first_seen=self.now - 120,
                                          last_seen=self.now - 120, max_used=0.5, window="week"))
        # 两个周期之间有一条 0% 的锚点：低读数的新窗口因此一直没被确认
        quota_cycles.record_anchor(anchors, window["id"], reset - 2 * 86400, 0, self.now - 86400)
        quota_cycles.save_anchors(anchors)
        window["used_pct"] = 0.5
        cycle = self.cycles(payload, self.cache([self.event("new")]))[window["id"]]
        self.assertEqual((cycle["end"], cycle["used_pct"]), (reset, 0.5))
        self.assertTrue(cycle["projection_available"])

    def test_recent_cached_reading_is_labelled_and_never_overrides_a_new_window(self):
        payload = self.payload()
        quota = payload["antigravity"]
        window = quota["windows"][0]
        key = window["id"]
        entries = self.cache([self.event("one")])
        self.cycles(payload, entries)
        quota.update(stale=True, source="cache", updated=self.now - 300)
        cycle = self.cycles(payload, entries)[key]
        self.assertEqual((cycle["used_pct"], cycle.get("cached_reading_at")), (10, self.now - 300))
        self.assertFalse(cycle["projection_available"])
        quota["updated"] = self.now - quota_cycles.FALLBACK_TTL - 1
        self.assertIsNone(self.cycles(payload, entries)[key]["used_pct"])
        self.now += 600
        quota.update(stale=False, source="antigravity-local", updated=self.now)
        old_reset = window["reset"]
        window.update(reset=old_reset + 600, used_pct=0)
        current = self.cycles(payload, entries)[key]
        self.assertEqual((current["end"], current["used_pct"]), (old_reset + 600, 0))
        self.now += 60
        quota.update(stale=True, source="cache", updated=self.now - 700)
        window.update(reset=old_reset, used_pct=10)
        current = self.cycles(payload, entries)[key]
        self.assertEqual(current["end"], old_reset + 600)
        self.assertIsNone(current["used_pct"])
        self.assertIsNone(current.get("cached_reading_at"))

    def test_reusing_one_sample_does_not_extend_its_observation(self):
        payload = self.payload()
        quota = payload["antigravity"]
        quota["updated"] = self.now - 120
        key = quota["windows"][0]["id"]
        anchors = {}
        quota_detail.record_antigravity_readings(anchors, payload, self.now)
        quota_cycles.save_anchors(anchors)
        self.cycles(payload, self.cache([]))
        anchor, = self.anchors()[key]
        self.assertEqual((anchor["first_seen"], anchor["last_seen"]), (quota["updated"], quota["updated"]))

    def test_delayed_snapshot_cannot_replace_a_newer_event_but_can_backfill_missing_ids(self):
        latest = self.cache([self.event("same", 200)], "latest")
        next(iter(latest.values()))["mtime"] = 2
        quota_detail.remember_antigravity_usage(latest, self.now)
        older = self.cache([self.event("same", 100), self.event("backfill", 300)], "older")
        rows = quota_detail.remember_antigravity_usage(older, self.now)
        self.assertEqual(sorted(row[2] for row in rows.values()), [200, 300])

    def test_newer_source_corrections_can_reduce_an_event_without_double_counting(self):
        original = self.cache([self.event("same", 200)], "original")
        quota_detail.remember_antigravity_usage(original, self.now)
        corrected = self.cache([self.event("same", 100)], "corrected")
        next(iter(corrected.values()))["mtime"] = 2
        rows = quota_detail.remember_antigravity_usage(corrected, self.now)
        self.assertEqual(len(rows), 1)
        self.assertEqual(next(iter(rows.values()))[2], 100)

    def test_zero_used_future_phantom_anchor_is_pruned_when_earlier_window_still_consumes(self):
        real_reset = self.now + 2 * 86400
        phantom_reset = self.now + 7 * 86400
        anchors = {
            WEEKLY: [
                {"reset": real_reset, "first_seen": self.now - 86400, "last_seen": self.now - 3600,
                 "max_used": 28.5, "window": "week", "confirmed_reset": True},
                {"reset": phantom_reset, "first_seen": self.now - 3000, "last_seen": self.now - 100,
                 "max_used": 0.0, "window": "week", "confirmed_reset": True},
            ]
        }
        changed = quota_cycles.record_anchor(anchors, WEEKLY, real_reset, 40.0, self.now, window="week")
        self.assertTrue(changed)
        self.assertEqual([row["reset"] for row in anchors[WEEKLY]], [real_reset])
        cycles = quota_cycles.anchor_cycles(anchors, WEEKLY, 10, self.now)
        self.assertEqual(len(cycles), 1)
        self.assertTrue(cycles[0][3], "清理幽灵未来锚点后，真实进行中周期应恢复为 current=True")
        self.assertEqual(cycles[0][1], real_reset)

    def test_real_consumed_later_anchor_is_never_pruned_by_older_reading(self):
        real_reset = self.now + 2 * 86400
        later_reset = self.now + 7 * 86400
        anchors = {
            WEEKLY: [
                {"reset": real_reset, "first_seen": self.now - 86400, "last_seen": self.now - 3600,
                 "max_used": 28.5, "window": "week", "confirmed_reset": True},
                {"reset": later_reset, "first_seen": self.now - 3000, "last_seen": self.now - 100,
                 "max_used": 5.0, "window": "week", "confirmed_reset": True},
            ]
        }
        quota_cycles.record_anchor(anchors, WEEKLY, real_reset, 40.0, self.now, window="week")
        self.assertEqual([row["reset"] for row in anchors[WEEKLY]], [real_reset, later_reset])


if __name__ == "__main__":
    unittest.main()
