"""Antigravity 额度周期：用量归属、历史保留与预测。全部使用虚构数据，直接测 collector/commands。"""
import datetime as dt
import json
import os
import pathlib
import sys
import tempfile
import unittest
import unittest.mock as mock

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from collector.commands import quota_cycles, quota_detail  # noqa: E402
from collector.core.pricing import PriceBook  # noqa: E402
from collector.tools import gemini  # noqa: E402

WEEKLY = "antigravity-gemini-weekly"
ARGON_WEEKLY = "antigravity-gemini-argon-weekly"
DAY = 86400
HOUR = 3600


class StubEvents:
    """额度周期只会向事件来源要 Antigravity 会话库记录和计价；其他工具在这里用不上。"""

    def __init__(self, entries, fixed_cost=None):
        self.entries = entries
        self.fixed_cost = fixed_cost

    def claude_paths(self):
        return []

    def claude(self, with_path=False):
        return []

    def codex(self, spans):
        return []

    def gemini_entries(self):
        return self.entries

    def gemini_cost(self, book, model, tokens_in, tokens_out, cached, thoughts):
        if self.fixed_cost is None:
            return gemini.event_cost(book, model, tokens_in, tokens_out, cached, thoughts)
        return self.fixed_cost


class AntigravityCycleTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="agq-")
        self.addCleanup(lambda: self.tmp.cleanup())

        home = pathlib.Path(self.tmp.name)
        env = {"HOME": str(home), "TOKEI_HOME": str(home / ".tokei"), "TZ": "Asia/Shanghai"}
        patch = mock.patch.dict(os.environ, env, clear=True)
        patch.start()
        self.addCleanup(patch.stop)
        self.clock = 1_800_000_000  # 固定的“现在”
        self.book = PriceBook(catalog={}, overrides={}, official={})
        self.anchor_file = home / ".tokei" / "quota_cycles.json"
        self.usage_file = home / ".tokei" / "antigravity_quota_usage.json"

    # ---------- 造数据的小工具 ----------
    def event(self, ident, amount=100, model="gemini-flash-worker-agy", offset=-60):
        when = dt.datetime.fromtimestamp(self.clock + offset, dt.timezone.utc).isoformat()
        return {"id": ident, "ts": when, "model": model, "in": amount, "out": 20,
                "cached": amount // 2, "thoughts": 5}

    def cache(self, events, signature="one"):  # 伪造一份会话库缓存
        record = {"sid": "ag-session", "rank": 3, "sig": signature, "updated": "2027-01-15",
                  "mtime": 1, "events": events}
        return {"/synthetic/conversations/session.db": record}

    def fake_quota(self, argon=False):
        week_reset = self.clock + 6 * DAY + 23 * HOUR
        five_hour_reset = self.clock + 4 * HOUR
        rows = [("antigravity-gemini-weekly", 10, week_reset),
                ("antigravity-gemini-5h", 40, five_hour_reset),
                ("antigravity-3p-weekly", 20, week_reset),
                ("antigravity-3p-5h", 80, five_hour_reset)]
        if argon is True:
            rows.append((ARGON_WEEKLY, 30, week_reset))
        windows = [{"id": i, "used_pct": used, "reset": reset} for i, used, reset in rows]
        return {"antigravity": dict(available=True, stale=False, windows=windows)}

    def all_cycles(self, snap, entries, cost=None):
        config = {"sync_dir": os.path.join(self.tmp.name, "no-peers")}
        detail = quota_detail.build_quota_detail(snap, {}, StubEvents(entries, cost),
                                                 self.book, config, self.clock)
        return [c for c in detail["cycles"] if c["tool"] == "antigravity"]

    def cycles(self, snap, entries, cost=None):
        current = (c for c in self.all_cycles(snap, entries, cost) if c["current"])
        return {c["window_id"]: c for c in current}

    def anchors(self):
        return json.loads(self.anchor_file.read_text(encoding="utf-8"))["anchors"]

    # ---------- 用例 ----------
    def test_cli_chats_and_copied_databases_do_not_count(self):
        sessions = self.cache([self.event("ag"), self.event("claude", 200, "claude-sonnet-4-6")])
        original = next(iter(sessions.values()))
        sessions["/copied/session.db"] = {**original, "mtime": 2}
        sessions["/gemini/chats/cli.jsonl"] = {**original, "rank": 2, "sid": "cli",
                                               "events": [self.event("cli", 9_000_000)]}
        found = self.cycles(self.fake_quota(), sessions)
        self.assertEqual(2, len(found))
        shared = found["antigravity-gemini-weekly"]
        self.assertEqual(125, shared["tokens"], "缓存命中的 token 本来就算在输入里")
        self.assertEqual("local", shared["usage_scope"])
        self.assertTrue(shared["projection_available"])
        self.assertEqual(225, found["antigravity-3p-weekly"]["tokens"])
        self.assertEqual(10, shared["used_pct"])
        for five_hour in ("antigravity-gemini-5h", "antigravity-3p-5h"):
            self.assertNotIn(five_hour, found)
        self.assertEqual({"week"}, {c["window"] for c in found.values()})

    def test_argon_pool_is_kept_apart_from_the_shared_gemini_pool(self):
        sessions = self.cache([self.event("worker"),
                               self.event("argon", 200, "gemini-pro-orchestrator-g1-pro")])
        found = self.cycles(self.fake_quota(argon=True), sessions)
        self.assertEqual(125, found[WEEKLY]["tokens"])
        self.assertEqual(225, found[ARGON_WEEKLY]["tokens"])
        self.assertEqual(350, found[WEEKLY]["tokens"] + found[ARGON_WEEKLY]["tokens"])

    def test_usage_survives_log_deletion_and_is_repriced_with_current_prices(self):
        before = self.cycles(self.fake_quota(), self.cache([self.event("one")]))
        after = self.cycles(self.fake_quota(), {}, cost=.42)
        self.assertEqual(before[WEEKLY]["tokens"], after[WEEKLY]["tokens"])
        self.assertEqual(.42, after[WEEKLY]["cost"])
        stored = json.loads(self.usage_file.read_text(encoding="utf-8"))
        self.assertEqual(1, len(stored["events"]))
        self.assertNotIn("/synthetic", json.dumps(stored), "只留数字，不留来源路径和对话文字")

    def test_cycle_window_edges_include_start_and_now_but_not_future(self):
        sessions = self.cache([self.event("before", offset=-3601), self.event("start", offset=-3600),
                               self.event("now", offset=0), self.event("future", offset=1)])
        self.assertEqual(250, self.cycles(self.fake_quota(), sessions)[WEEKLY]["tokens"])

    def test_stale_unknown_or_expired_readings_give_no_live_projection(self):
        sessions = self.cache([self.event("one")])
        snap = self.fake_quota()
        self.cycles(snap, sessions)
        snap["antigravity"]["stale"] = True
        found = self.cycles(snap, sessions)
        for item in found.values():
            self.assertIsNone(item["used_pct"])
            self.assertFalse(item["projection_available"])
        self.assertEqual(125, found[WEEKLY]["tokens"])
        snap["antigravity"]["stale"] = False
        for item in snap["antigravity"]["windows"]:
            item["reset"] = self.clock
        self.assertEqual({}, quota_detail.antigravity_readings(snap, self.clock))
        unknown = self.fake_quota()
        for item in unknown["antigravity"]["windows"]:
            item["usage_known"] = False
        self.assertEqual({}, quota_detail.antigravity_readings(unknown, self.clock))

    def test_unassigned_model_makes_projection_approximate_but_still_available(self):
        sessions = self.cache([self.event("known"), self.event("unknown", model="unassigned")])
        week = self.cycles(self.fake_quota(), sessions)[WEEKLY]
        self.assertEqual(125, week["tokens"])
        self.assertTrue(week["projection_available"])
        self.assertTrue(week["approx"])

    def test_empty_unknown_record_leaves_other_pools_exact(self):
        blank = self.event("zero", 0, "unknown")
        blank.update(out=0, thoughts=0)
        week = self.cycles(self.fake_quota(), self.cache([self.event("known"), blank]))[WEEKLY]
        self.assertEqual(125, week["tokens"])
        self.assertTrue(week["projection_available"])
        self.assertFalse(week["approx"])

    def test_half_a_percent_of_weekly_usage_can_be_projected(self):
        snap = self.fake_quota()
        snap["antigravity"]["windows"][0]["used_pct"] = .5
        week = self.cycles(snap, self.cache([self.event("known")]))[WEEKLY]
        self.assertEqual(.5, week["used_pct"])
        self.assertTrue(week["projection_available"])

    def test_real_reset_reclaims_the_full_week_after_a_transient_zero_reading(self):
        snap = self.fake_quota()
        window = snap["antigravity"]["windows"][0]
        key = window.get("id")
        reset = self.clock + 5 * DAY
        anchors: dict = {}
        quota_cycles.record_anchor(anchors, key, reset, 4, self.clock - 2 * DAY)
        quota_cycles.record_anchor(anchors, key, reset + 12 * HOUR, 0, self.clock - 36 * HOUR)
        quota_cycles.save_anchors(anchors)
        window.update(reset=reset + 84, used_pct=7.037526)
        events = [self.event("before", offset=-2 * DAY - 1),
                  self.event("early", offset=-40 * HOUR), self.event("recent")]

        def key_cycles():
            return [c for c in self.all_cycles(snap, self.cache(events)) if c["window_id"] == key]

        (running,) = key_cycles()
        self.assertEqual((reset - 7 * DAY, reset), (running["start"], running["end"]))
        self.assertEqual((250, 7.037526), (running["tokens"], running["used_pct"]))
        self.assertTrue(running["current"])
        self.assertTrue(running["projection_available"])
        self.assertEqual([reset], [a["reset"] for a in self.anchors()[key]])
        self.clock = reset + 2 * 60
        window.update(reset=reset + 7 * DAY, used_pct=0)
        fresh, finished = key_cycles()
        self.assertEqual((reset, 0, 0), (fresh["start"], fresh["used_pct"], fresh["tokens"]))
        self.assertEqual((reset, 250, False),
                         (finished["end"], finished["tokens"], finished["current"]))

    def test_low_reading_with_confirmed_history_is_projected_right_away(self):
        snap = self.fake_quota()
        window = snap["antigravity"]["windows"][0]
        reset = window.get("reset")
        anchors: dict = {}
        quota_cycles.record_anchor(anchors, window["id"], reset - 7 * DAY, 80, self.clock - DAY)
        # 旧版本遗留的一条从未确认过的记录
        anchors[window["id"]].append({"reset": reset, "first_seen": self.clock - 120,
                                      "last_seen": self.clock - 120, "max_used": 0.5,
                                      "window": "week"})
        # 两个周期之间夹着一条 0% 的锚点，低读数的新窗口因此迟迟得不到确认
        quota_cycles.record_anchor(anchors, window["id"], reset - 2 * DAY, 0, self.clock - DAY)
        quota_cycles.save_anchors(anchors)
        window.update(used_pct=0.5)
        week = self.cycles(snap, self.cache([self.event("new")]))[window["id"]]
        self.assertEqual((reset, 0.5), (week["end"], week["used_pct"]))
        self.assertTrue(week["projection_available"])

    def test_cached_reading_is_flagged_and_loses_to_a_newer_window(self):
        snap = self.fake_quota()
        quota = snap["antigravity"]
        window = quota.get("windows")[0]
        key = window.get("id")
        sessions = self.cache([self.event("one")])
        self.cycles(snap, sessions)
        quota.update(stale=True, source="cache", updated=self.clock - 5 * 60)
        week = self.cycles(snap, sessions)[key]
        self.assertEqual((10, self.clock - 300), (week["used_pct"], week.get("cached_reading_at")))
        self.assertFalse(week["projection_available"])
        quota["updated"] = self.clock - quota_cycles.FALLBACK_TTL - 1
        self.assertIsNone(self.cycles(snap, sessions)[key]["used_pct"])
        self.clock += 10 * 60
        quota.update(stale=False, source="antigravity-local", updated=self.clock)
        previous_reset = window["reset"]
        window.update(reset=previous_reset + 600, used_pct=0)
        live = self.cycles(snap, sessions)[key]
        self.assertEqual((previous_reset + 600, 0), (live["end"], live["used_pct"]))
        self.clock += 1 * 60
        quota.update(stale=True, source="cache", updated=self.clock - 700)
        window.update(reset=previous_reset, used_pct=10)
        live = self.cycles(snap, sessions)[key]
        self.assertEqual(previous_reset + 600, live["end"])
        self.assertIsNone(live["used_pct"])
        self.assertIsNone(live.get("cached_reading_at"))

    def test_reusing_the_same_sample_does_not_stretch_its_observation_time(self):
        snap = self.fake_quota()
        quota = snap["antigravity"]
        quota["updated"] = self.clock - 2 * 60
        key = quota.get("windows")[0].get("id")
        anchors: dict = {}
        quota_detail.record_antigravity_readings(anchors, snap, self.clock)
        quota_cycles.save_anchors(anchors)
        self.cycles(snap, self.cache([]))
        (only,) = self.anchors()[key]
        self.assertEqual((quota["updated"],) * 2, (only["first_seen"], only["last_seen"]))

    def test_late_snapshot_keeps_newer_event_and_only_adds_missing_ids(self):
        newest = self.cache([self.event("same", 200)], "latest")
        next(iter(newest.values()))["mtime"] = 2
        quota_detail.remember_antigravity_usage(newest, self.clock)
        late = self.cache([self.event("same", 100), self.event("backfill", 300)], "older")
        remembered = quota_detail.remember_antigravity_usage(late, self.clock)
        self.assertEqual([200, 300], sorted(r[2] for r in remembered.values()))

    def test_newer_source_may_lower_an_event_without_double_counting(self):
        quota_detail.remember_antigravity_usage(self.cache([self.event("same", 200)], "original"),
                                                self.clock)
        revised = self.cache([self.event("same", 100)], "corrected")
        next(iter(revised.values()))["mtime"] = 2
        remembered = quota_detail.remember_antigravity_usage(revised, self.clock)
        self.assertEqual([100], [r[2] for r in remembered.values()])

    @staticmethod
    def week_anchor(reset, first, last, peak):
        return {"reset": reset, "first_seen": first, "last_seen": last, "max_used": peak,
                "window": "week", "confirmed_reset": True}

    def test_phantom_future_anchor_with_no_use_is_dropped(self):
        real_reset = self.clock + 2 * DAY
        ghost_reset = self.clock + 7 * DAY
        anchors = {WEEKLY: [
            self.week_anchor(real_reset, self.clock - DAY, self.clock - HOUR, 28.5),
            self.week_anchor(ghost_reset, self.clock - 3000, self.clock - 100, 0.0),
        ]}
        changed = quota_cycles.record_anchor(anchors, WEEKLY, real_reset, 40.0, self.clock,
                                             window="week")
        self.assertTrue(changed)
        self.assertEqual([real_reset], [a["reset"] for a in anchors[WEEKLY]])
        rows = quota_cycles.anchor_cycles(anchors, WEEKLY, 10, self.clock)
        self.assertEqual(1, len(rows))
        self.assertTrue(rows[0][3], "幽灵未来锚点清掉后，进行中的真实周期应重新成为 current")
        self.assertEqual(real_reset, rows[0][1])

    def test_later_anchor_with_real_usage_survives_an_older_reading(self):
        real_reset = self.clock + 2 * DAY
        later_reset = self.clock + 7 * DAY
        anchors = {WEEKLY: [
            self.week_anchor(real_reset, self.clock - DAY, self.clock - HOUR, 28.5),
            self.week_anchor(later_reset, self.clock - 3000, self.clock - 100, 5.0),
        ]}
        quota_cycles.record_anchor(anchors, WEEKLY, real_reset, 40.0, self.clock, window="week")
        self.assertEqual([real_reset, later_reset], [a["reset"] for a in anchors[WEEKLY]])
