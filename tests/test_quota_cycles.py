"""额度周期（周 / 月窗口）的记账、合并、切分和成本分摊。

被测的是新采集器的 commands/quota_cycles、quota_detail、refresh；这里只按行为断言，不关心实现细节。
时间用两种口径：和日历无关的规则用「第 N 周」这样的整周秒数，
和本地日历有关的规则（月窗口、自然日）用本地时间 datetime。
"""
import json, os, subprocess, sys, tempfile, textwrap, threading, time, unittest
from contextlib import contextmanager
from datetime import datetime as LocalTime
import pathlib
import unittest.mock as mock

import codex_support  # noqa: F401  先把 tests/collector 放进导入路径
from collector import sync
from collector.commands import quota_cycles as cycles_mod
from collector.commands import quota_detail, refresh
from collector.commands.quota_events import EventSource
from codex_support import CodexTestCase, line, session_meta, token_count, turn_context
from rewrite_support import fixed_book


Path = pathlib.Path
HOUR = 3600
DAY = 24 * HOUR
W = cycles_mod.WEEK_SECONDS
JITTER = cycles_mod.JITTER
SELF = quota_detail.SELF_DEVICE


def wk(n, extra=0):
    """第 n 周的整点（秒），可再加 extra 秒。"""
    return n * W + extra


def at(*parts):
    """本地时间 → 秒级时间戳。"""
    return int(LocalTime(*parts).timestamp())


def row(reset, peak, seen=0, **extra):
    """造一条锚点记录；不传 window 就是没有窗口字段的老数据。"""
    record = {"reset": reset, "first_seen": seen, "last_seen": seen, "max_used": peak}
    record.update(extra)
    return record


def monthly(reset, peak, seen=0):
    return row(reset, peak, seen, window="month")


def cycles_of(anchors, tool, now, limit=8):
    return cycles_mod.anchor_cycles(anchors, tool, limit, now)


@contextmanager
def isolated_anchor_store():
    """把状态目录（锚点文件、分钟历史、账号文件）都指到临时目录，返回锚点文件路径。"""
    with tempfile.TemporaryDirectory() as folder:
        with mock.patch.dict(os.environ, {"TOKEI_HOME": folder}):
            yield os.path.join(folder, "quota_cycles.json")


# ---------------------------------------------------------------- 周期起点


class CycleStartRuleTests(unittest.TestCase):
    """周期起点：周窗口往前推 7 天；月窗口推到上个月同一天同一时刻，没有那天就取月底。"""

    def test_week_window_goes_back_exactly_seven_days(self):
        reset = wk(410, 5 * HOUR)
        self.assertEqual(cycles_mod.cycle_start(reset), reset - W)
        self.assertEqual(cycles_mod.cycle_start(reset, "week"), reset - W)

    def test_month_window_keeps_the_same_local_clock_time(self):
        self.assertEqual(cycles_mod.cycle_start(at(2027, 8, 14, 9, 40, 5), "month"),
                         at(2027, 7, 14, 9, 40, 5))

    def test_january_reset_starts_in_december_of_the_previous_year(self):
        self.assertEqual(cycles_mod.cycle_start(at(2027, 1, 9, 22), "month"),
                         at(2026, 12, 9, 22))

    def test_day_missing_from_the_previous_month_falls_back_to_its_last_day(self):
        pairs = (
            (at(2027, 5, 31, 8), at(2027, 4, 30, 8)),   # 4 月只有 30 天
            (at(2027, 3, 29, 7), at(2027, 2, 28, 7)),   # 平年 2 月
            (at(2028, 3, 30, 7), at(2028, 2, 29, 7)),   # 闰年 2 月
        )
        for reset, expected in pairs:
            with self.subTest(month_reset=reset):
                self.assertEqual(cycles_mod.cycle_start(reset, "month"), expected)

    @unittest.skipUnless(hasattr(time, "tzset"), "需要能切换本地时区")
    def test_month_window_survives_a_daylight_saving_switch(self):
        # 柏林 2027-03-28 切夏令时：起止两头的 UTC 偏移不同，但本地钟点要一致。
        self.addCleanup(time.tzset)  # 测完把进程时区恢复回去
        with mock.patch.dict(os.environ, {"TZ": "Europe/Berlin"}):
            time.tzset()
            got = cycles_mod.cycle_start(at(2027, 4, 10, 8), "month")
            self.assertEqual(got, at(2027, 3, 10, 8))


# ---------------------------------------------------------------- 读数提取


class ToolReadingTests(unittest.TestCase):
    """从 payload 取出 (已用%, 重置时刻, 读数时间, 窗口)。"""

    def test_grok_reading_only_counts_with_a_week_or_month_window(self):
        reset, updated = wk(500), wk(499, 3 * HOUR)
        for window, accepted in (("week", True), ("month", True), ("day", False),
                                 ("quarter", False), (None, False)):
            with self.subTest(reading_window=window):
                source = {"grok": {"pct": 37.5, "reset": reset, "q_updated": updated,
                                   "window": window}}
                expected = (37.5, reset, updated, window) if accepted else None
                self.assertEqual(quota_detail.tool_reading(source, "grok"), expected)

    def test_claude_and_codex_ignore_any_window_field_and_are_weekly(self):
        reset = wk(500)
        sources = {
            "claude": {"q7": 61, "q7_reset": reset, "window": "month"},
            "codex": {"pw": 61, "rw": reset, "window": "month"},
        }
        for tool, data in sources.items():
            with self.subTest(source_tool=tool):
                self.assertEqual(quota_detail.tool_reading({tool: data}, tool),
                                 (61, reset, 0, "week"))


# ---------------------------------------------------------------- 合并别的设备的锚点


class PeerAnchorMergeTests(unittest.TestCase):
    """别的设备同步来的锚点只并进内存，用来补齐周期边界。"""

    def test_window_is_kept_when_valid_and_otherwise_treated_as_week(self):
        for given, stored in (("month", "month"), ("week", "week"), (None, "week"),
                              ("fortnight", "week"), (["month"], "week")):
            with self.subTest(window=given):
                incoming = row(7200, 9.5)
                if given is not None:
                    incoming["window"] = given
                merged = cycles_mod.merge_anchors({}, {"grok": [incoming]})
                self.assertEqual(merged["grok"][0]["window"], stored)

    def test_same_reset_under_different_windows_stays_as_two_rows(self):
        anchors = {"grok": [row(7200, 9.5)]}
        cycles_mod.merge_anchors(anchors, {"grok": [monthly(7200, 14.0)]})
        self.assertEqual([r.get("window", "week") for r in anchors["grok"]], ["week", "month"])

    def test_resets_within_jitter_from_two_devices_become_one_row(self):
        anchors = {"codex": [row(50_000, 22.0, seen=1_000)]}
        cycles_mod.merge_anchors(anchors, {"codex": [
            {"reset": 50_000 + JITTER - 1, "first_seen": 800, "last_seen": 1_700,
             "max_used": 64.0},
        ]})
        self.assertEqual([len(anchors["codex"])], [1])
        merged = anchors["codex"][0]
        self.assertEqual((merged["max_used"], merged["last_seen"]), (64.0, 1_700))

    def test_window_seen_only_by_the_peer_is_added(self):
        anchors = dict()
        cycles_mod.merge_anchors(anchors, {"grok": [row(9_000, 6.0, seen=8_500)]})
        self.assertEqual([r["reset"] for r in anchors["grok"]], [9_000])

    def test_lower_peer_peak_does_not_overwrite_the_local_one(self):
        anchors = {"codex": [row(50_000, 91.0, seen=40_000)]}
        cycles_mod.merge_anchors(
            anchors, {"codex": [{"reset": 50_000, "last_seen": 41_000, "max_used": 7.0}]})
        self.assertEqual(anchors["codex"][0]["max_used"], 91.0)

    def test_garbage_rows_tools_and_containers_are_skipped(self):
        anchors = dict()
        cycles_mod.merge_anchors(anchors, {
            "codex": [{"reset": "明天"}, {"reset": -5}, {"reset": 0}, {"peak": 3}, 42, None],
            "copilot": [row(9_000, 6.0)],
            "claude": {"reset": 9_000},
        })
        self.assertFalse(anchors)

    def test_non_numeric_peak_and_seen_fall_back_to_zero(self):
        anchors = dict()
        cycles_mod.merge_anchors(
            anchors, {"codex": [{"reset": 9_000, "max_used": "很多", "last_seen": "昨天"}]})
        self.assertEqual((anchors["codex"][0]["max_used"], anchors["codex"][0]["last_seen"]),
                         (0.0, 0))

    def test_nothing_incoming_leaves_anchors_untouched(self):
        for incoming in (None, {}):
            with self.subTest(incoming=incoming):
                anchors = {"codex": [row(9_000, 33.0)]}
                cycles_mod.merge_anchors(anchors, incoming)
                self.assertEqual(anchors, {"codex": [row(9_000, 33.0)]})


# ---------------------------------------------------------------- 由锚点切周期


class MonthlyCycleSlicingTests(unittest.TestCase):
    """月窗口：起点按日历回推；相邻月锚点离得近时直接接在上一次实际重置上。"""

    def test_single_month_anchor_spans_one_calendar_month(self):
        reset, start = at(2027, 6, 18, 7, 30), at(2027, 5, 18, 7, 30)
        anchors = {"grok": [monthly(reset, 33.0)]}
        self.assertEqual(cycles_of(anchors, "grok", start + HOUR, limit=5),
                         [(start, reset, 33.0, True, "month")])

    def test_month_end_billing_dates_chain_without_gaps(self):
        edges = [at(2027, 4, 30, 9), at(2027, 5, 31, 9), at(2027, 6, 30, 9),
                 at(2027, 7, 31, 9), at(2027, 8, 31, 9), at(2027, 9, 30, 9)]
        anchors = {"grok": [monthly(reset, 27.0) for reset in edges[1:]]}
        oldest_first = list(reversed(cycles_of(anchors, "grok", edges[-1] - 120)))
        self.assertEqual([(c[0], c[1]) for c in oldest_first], list(zip(edges, edges[1:])))
        for earlier, later in zip(oldest_first, oldest_first[1:]):
            self.assertEqual(earlier[1], later[0])

    def test_previous_reset_is_borrowed_only_if_monthly_and_within_three_days(self):
        reset, calendar_start = at(2027, 8, 12, 14), at(2027, 7, 12, 14)
        for previous_window in ["month", "week"]:
            for shift_days in (-4, -3, 1, 3, 4):
                with self.subTest(previous_window=previous_window, shift_days=shift_days):
                    previous_reset = calendar_start + shift_days * DAY
                    anchors = {"grok": [
                        row(previous_reset, 31.0, window=previous_window),
                        monthly(reset, 17.0),
                    ]}
                    borrowed = previous_window == "month" and abs(shift_days) <= 3
                    self.assertEqual(cycles_of(anchors, "grok", reset - 120)[0][0],
                                     previous_reset if borrowed else calendar_start)

    def test_idle_month_anchor_drifting_later_does_not_add_a_cycle(self):
        old = at(2027, 2, 14, 9)
        first_zero = at(2027, 3, 1, 9)
        now = at(2027, 1, 30, 10)
        anchors = {"grok": [monthly(old, 61.0)]}
        cycles_mod.record_anchor(anchors, "grok", first_zero, 0.0, now, window="month")
        cycles_mod.record_anchor(anchors, "grok", first_zero + 90 * 60, 0.0, now,
                                   window="month")
        sliced = cycles_of(anchors, "grok", now)
        self.assertEqual(len(sliced), 2)
        self.assertEqual(sliced[0][0], cycles_mod.cycle_start(first_zero, "month"))
        self.assertNotIn("confirmed_reset", anchors["grok"][-1])


class WeeklyCycleSlicingTests(unittest.TestCase):
    """周窗口以及周、月混排。"""

    def test_row_without_window_field_is_a_seven_day_cycle(self):
        anchors = {"grok": [row(wk(300), 15.0)]}
        self.assertEqual(cycles_of(anchors, "grok", wk(299, 10)),
                         [(wk(299), wk(300), 15.0, True, "week")])

    def test_next_cycle_start_cuts_off_the_previous_cycle_across_window_kinds(self):
        scenarios = [
            ("week", at(2027, 3, 8, 6), "month", at(2027, 4, 2, 6)),
            ("month", at(2027, 3, 25, 6), "week", at(2027, 3, 29, 6)),
        ]
        for old_window, old_reset, new_window, new_reset in scenarios:
            with self.subTest(old=old_window, new=new_window):
                old_start = cycles_mod.cycle_start(old_reset, old_window)
                new_start = cycles_mod.cycle_start(new_reset, new_window)
                anchors = {"grok": [row(old_reset, 42.0, window=old_window),
                                    row(new_reset, 19.0, window=new_window)]}
                self.assertEqual(cycles_of(anchors, "grok", new_start + 60), [
                    (new_start, new_reset, 19.0, True, new_window),
                    (old_start, min(old_reset, new_start), 42.0, False, old_window),
                ])

    def test_newest_unexpired_cycle_is_the_current_one(self):
        anchors = {"codex": [row(wk(300), 35.0), row(wk(301), 18.0)]}
        sliced = cycles_of(anchors, "codex", wk(301) - 1)
        self.assertEqual([c[3] for c in sliced], [True, False])

    def test_expired_newest_cycle_is_history_not_current(self):
        # 读数一断就不再有新锚点，最后一条过了重置时刻也只能算历史。
        anchors = {"codex": [row(wk(300), 35.0), row(wk(301), 18.0)]}
        sliced = cycles_of(anchors, "codex", wk(301) + 1)
        self.assertEqual(len(sliced), 2)
        self.assertEqual([c[3] for c in sliced], [False, False])

    def test_two_future_resets_mark_only_the_later_one_as_current(self):
        # 重锚会留下两条都在未来的锚点；只能有一条进行中，否则另一条在界面上无处安放。
        later = wk(300) + 90 * 60
        anchors = {"codex": [row(wk(300), 44.0), row(later, 9.0)]}
        sliced = cycles_of(anchors, "codex", wk(299))
        self.assertEqual([c[3] for c in sliced], [True, False])
        self.assertEqual(sliced[0][0], later - W)

    def test_history_limit_returns_newest_first_and_can_show_more_than_eight(self):
        anchors = {"codex": [row(wk(i + 3), 12.0 + i) for i in range(15)]}
        everything = cycles_of(anchors, "codex", wk(40), limit=cycles_mod.CYCLE_HISTORY)
        self.assertEqual(len(everything), 15)
        self.assertEqual(everything[0][1], wk(17))
        self.assertFalse(any(c[3] for c in everything))
        self.assertEqual(len(cycles_of(anchors, "codex", wk(40), limit=8)), 8)


class EarlyResetConfirmationTests(unittest.TestCase):
    """用量回到 0% 且重置时刻前移，算一次提前重置；空闲时的时刻漂移不算。"""

    def test_return_to_zero_after_real_usage_opens_a_new_cycle_at_once(self):
        old_reset = wk(300)
        new_reset = old_reset + 3 * DAY
        now = new_reset - W + 300
        anchors = {"codex": [row(old_reset, 66.0)]}
        cycles_mod.record_anchor(anchors, "codex", new_reset, 0.0, now)
        sliced = cycles_of(anchors, "codex", now)
        self.assertIs(anchors["codex"][-1]["confirmed_reset"], True)
        self.assertEqual(len(sliced), 2)
        current, previous = sliced
        self.assertTrue(current[3])
        self.assertEqual((current[0], current[2]), (new_reset - W, 0.0))
        self.assertEqual(previous[1], new_reset - W)

    def test_zero_reading_that_keeps_drifting_is_not_another_reset(self):
        first_zero = wk(300) + 3 * DAY
        drifted = first_zero + 2 * HOUR
        anchors = {"codex": [row(wk(300), 66.0)]}
        cycles_mod.record_anchor(anchors, "codex", first_zero, 0.0, first_zero - W)
        cycles_mod.record_anchor(anchors, "codex", drifted, 0.0, drifted - W)
        self.assertIs(anchors["codex"][-2]["confirmed_reset"], True)
        self.assertFalse("confirmed_reset" in anchors["codex"][-1])
        sliced = cycles_of(anchors, "codex", drifted - W)
        self.assertEqual(len(sliced), 2)
        self.assertEqual(sliced[0][0], first_zero - W)

    def test_confirmation_from_a_peer_counts_without_any_local_rows(self):
        reset = wk(310)
        anchors = dict()
        cycles_mod.merge_anchors(anchors, {"codex": [
            {"reset": reset, "last_seen": reset - W, "max_used": 0.0, "confirmed_reset": True},
        ]})
        self.assertIs(anchors["codex"][0]["confirmed_reset"], True)
        sliced = cycles_of(anchors, "codex", reset - W)
        self.assertEqual(len(sliced), 1)
        self.assertTrue(sliced[0][3])


# ---------------------------------------------------------------- 详情采集时的落盘


class CycleSpecPersistenceTests(unittest.TestCase):
    """_quota_cycle_specs：本机读数落盘，别人的锚点只用来展示。"""

    def specs(self, payload, now, peers=(), stored=None):
        with isolated_anchor_store() as path:
            if stored is not None:
                Path(path).write_text(json.dumps({"anchors": stored}), encoding="utf-8")
            result = quota_detail.cycle_specs(payload, [(SELF, {}, None, {})], list(peers), now)
            on_disk = (json.loads(Path(path).read_text(encoding="utf-8"))["anchors"]
                       if os.path.exists(path) else None)
        return result, on_disk

    def test_stale_live_reading_does_not_hide_saved_cycles(self):
        (charted, missing, anchors), _disk = self.specs(
            {"codex": {"pw": 97.0, "rw": wk(320), "pw_stale": True}}, wk(320) - 600,
            stored={"codex": [row(wk(319), 45.0)]})
        self.assertEqual(list(charted), ["codex"])
        self.assertFalse("codex" in missing)
        self.assertEqual([r["reset"] for r in anchors["codex"]], [wk(319)])

    def test_peer_rows_are_shown_but_never_written_to_the_local_file(self):
        (charted, missing, anchors), disk = self.specs(
            {}, wk(320), peers=[{"codex": [row(wk(319), 45.0, seen=wk(319))]}])
        self.assertEqual(list(charted), ["codex"])
        self.assertFalse("codex" in missing)
        self.assertEqual([r["reset"] for r in anchors["codex"]], [wk(319)])
        self.assertIsNone(disk)

    def test_local_weekly_reading_is_saved(self):
        (charted, _missing, _anchors), disk = self.specs(
            {"grok": {"pct": 41.0, "reset": wk(320), "window": "week"}}, wk(319, DAY))
        self.assertEqual(list(charted), ["grok"])
        self.assertEqual([r["reset"] for r in disk["grok"]], [wk(320)])

    def test_local_monthly_reading_is_saved_with_month_window(self):
        (charted, _missing, _anchors), disk = self.specs(
            {"grok": {"pct": 41.0, "reset": wk(320), "window": "month"}}, wk(319, DAY))
        self.assertEqual(list(charted), ["grok"])
        self.assertEqual(disk["grok"][0].get("window"), "month")

    def test_tools_without_readings_or_history_are_listed_as_missing(self):
        (charted, missing, _anchors), _disk = self.specs({}, wk(320))
        self.assertEqual((charted, missing), ([], ["claude", "codex", "grok"]))


class MainRefreshRecordingTests(unittest.TestCase):
    """主刷新每轮都记锚点（_record_local_quota_readings），不依赖详情页是否打开过。"""

    def test_monthly_window_is_recorded_by_the_main_refresh(self):
        reset, now = at(2027, 9, 7, 16), at(2027, 8, 19, 12)
        with isolated_anchor_store():
            refresh.record_quota_readings(
                {"grok": {"pct": 33, "reset": reset, "window": "month"}}, now)
            anchors = cycles_mod.load_anchors()
        self.assertEqual(anchors["grok"][0].get("window"), "month")
        newest = cycles_of(anchors, "grok", now)[0]
        self.assertEqual((newest[0], newest[4]), (at(2027, 8, 7, 16), "month"))

    def test_hitting_one_hundred_percent_is_remembered_across_an_early_reset(self):
        old_reset = wk(330)
        new_reset = old_reset + 3 * DAY
        readings = ((64, old_reset, old_reset - W + HOUR),
                    (100, old_reset, new_reset - W - 120),
                    (0, new_reset, new_reset - W))
        with isolated_anchor_store():
            for used, reset, now in readings:
                refresh.record_quota_readings({"codex": {"pw": used, "rw": reset}}, now)
            sliced = cycles_of(cycles_mod.load_anchors(), "codex", new_reset - W)
        self.assertEqual(len(sliced), 2)
        current, finished = sliced
        self.assertEqual((current[2], current[3]), (0, True))
        self.assertEqual((finished[1], finished[2]), (new_reset - W, 100))

    def test_stale_reading_cannot_raise_the_saved_peak(self):
        with isolated_anchor_store():
            refresh.record_quota_readings({"codex": {"pw": 63, "rw": wk(330)}}, wk(329))
            refresh.record_quota_readings(
                {"codex": {"pw": 100, "rw": wk(330), "pw_stale": True}}, wk(329, 90))
            self.assertEqual(cycles_mod.load_anchors()["codex"][0]["max_used"], 63)

    def test_parallel_threads_keep_the_highest_peak(self):
        with isolated_anchor_store():
            gate = threading.Barrier(3)

            def record(used):
                gate.wait()
                refresh.record_quota_readings({"codex": {"pw": used, "rw": wk(330)}},
                                                   wk(329))

            workers = [threading.Thread(target=record, args=(used,)) for used in (100, 71, 40)]
            for worker in workers:
                worker.start()
            for worker in workers:
                worker.join(timeout=30)
            self.assertEqual(cycles_mod.load_anchors()["codex"][0]["max_used"], 100)


_LOCK_PROBE = textwrap.dedent("""
    import sys

    root, reset, seen = sys.argv[1:4]
    sys.path.insert(0, root)
    from collector.commands import refresh
    sys.stdout.write("armed\\n")
    sys.stdout.flush()
    refresh.record_quota_readings({"codex": {"pw": 100, "rw": int(reset)}}, int(seen))
""")


class CrossProcessLockTests(unittest.TestCase):
    def test_second_process_blocks_until_the_file_lock_is_released_then_merges(self):
        root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
        with isolated_anchor_store():
            lock = cycles_mod.AnchorLock()
            lock.__enter__()
            holding = True
            child = None
            try:  # 子进程占着锁
                child = subprocess.Popen(
                    [sys.executable, "-c", _LOCK_PROBE, root, str(wk(330)), str(wk(329))],
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=dict(os.environ))
                self.assertEqual(child.stdout.readline().strip(), "armed")
                with self.assertRaises(subprocess.TimeoutExpired):  # 锁被占用时不该很快返回
                    child.wait(timeout=0.3)
                # 锁还在手里时写入较低的峰值，子进程拿到锁后必须在它之上合并。
                cycles_mod.save_anchors({"codex": [row(wk(330), 58)]})
                lock.__exit__(None, None, None)
                holding = False
                _out, err = child.communicate(timeout=20)
                self.assertEqual(child.returncode, 0, err)
                self.assertEqual(cycles_mod.load_anchors()["codex"][0]["max_used"], 100)
            finally:  # 无论成败都放开子进程
                if holding:
                    lock.__exit__(None, None, None)
                if child is not None:
                    if child.poll() is None:
                        child.kill()
                    child.communicate()


# ---------------------------------------------------------------- 用分钟历史补峰值


def minute(timestamp, remaining=None, **extra):
    point = {"timestamp": timestamp}
    if remaining is not None:
        point["codexWeekRemaining"] = remaining
    point.update(extra)
    return point


class MinuteHistoryPeakRepairTests(unittest.TestCase):
    """_reconcile_quota_anchor_peaks：只用真实分钟快照抬高已知周期的峰值。"""

    def reconcile(self, anchors, points, now, boundaries=None):
        with mock.patch.object(cycles_mod, "load_history_points", return_value=points):
            return cycles_mod.reconcile_peaks(
                anchors, anchors if boundaries is None else boundaries, now)

    def test_saved_minute_history_fixes_a_missed_peak_and_the_fix_is_persisted(self):
        new_reset = wk(340) + 2 * DAY
        boundary = new_reset - W
        now = boundary + 2 * HOUR
        stored = {"codex": [row(wk(340), 62), row(new_reset, 19)]}
        points = [minute(boundary - 90 * 60, 0), minute(boundary + 120, 100),
                  minute(boundary + 1800, 85)]
        with isolated_anchor_store() as anchor_path:
            Path(anchor_path).write_text(json.dumps({"anchors": stored}), encoding="utf-8")
            history = Path(cycles_mod.history_file())
            history.write_text(json.dumps({"version": 1, "points": points}), encoding="utf-8")
            _c, _m, repaired = quota_detail.cycle_specs({}, [(SELF, {}, None, {})], [], now)
            current, finished = cycles_of(repaired, "codex", now)
            self.assertEqual((finished[1], finished[2]), (boundary, 100))
            self.assertEqual(current[2], 19)
            # 分钟历史被清空后，补上的峰值仍留在锚点文件里。
            history.write_text(json.dumps({"version": 1, "points": []}), encoding="utf-8")
            reloaded = cycles_mod.load_anchors()
            self.assertEqual(reloaded["codex"][0]["max_used"], 100)
            self.assertEqual(cycles_of(reloaded, "codex", now)[1][2], 100)

    def test_a_single_sample_raises_the_peak_only_to_what_it_saw(self):
        anchors = {"codex": [row(wk(340), 64)]}
        self.assertTrue(self.reconcile(anchors, [minute(wk(339, 300), 31)], wk(339, 600)))
        self.assertEqual(anchors["codex"][0]["max_used"], 69)

    def test_peer_boundary_keeps_the_next_cycles_sample_out_of_local_rows(self):
        old, peer_reset, current = wk(340), wk(340) + DAY, wk(341)
        local = {"codex": [row(old, 62), row(current, 19)]}
        boundaries = {"codex": local["codex"] + [row(peer_reset, 80)]}
        changed = self.reconcile(local, [minute(peer_reset - W + 1800, 0)],
                                 current - W + 2 * HOUR, boundaries)
        self.assertFalse(changed)
        self.assertEqual([r["max_used"] for r in local["codex"]], [62, 19])

    def test_samples_before_the_new_windows_first_reading_are_ignored(self):
        old_reset = wk(340)
        new_start = old_reset - 3 * DAY
        first_seen = new_start + 2 * HOUR
        anchors = {"codex": [row(old_reset, 77), row(new_start + W, 12, first_seen)]}
        changed = self.reconcile(
            anchors, [minute(new_start + 120, 21), minute(first_seen + 120, 86)],
            first_seen + 240)
        self.assertTrue(changed)
        self.assertEqual([r["max_used"] for r in anchors["codex"]], [77, 14])

    def test_unusable_or_future_samples_change_nothing(self):
        anchors = {"codex": [row(wk(340), 64)]}
        inside = wk(339, 60)
        points = [None, "x", {}, minute(inside), minute(inside, False), minute(inside, True),
                  minute(inside, -5), minute(inside, 140), minute(inside, float("nan")),
                  minute("昨天", 0), minute(float("inf"), 0), minute(wk(340, 60), 0)]
        self.assertFalse(self.reconcile(anchors, points, wk(339, 240)))
        self.assertEqual(anchors["codex"][0]["max_used"], 64)


# ---------------------------------------------------------------- 同步目录里的设备


class SyncFolderDeviceTests(unittest.TestCase):
    def test_peer_anchors_are_collected_even_without_a_ledger(self):
        with tempfile.TemporaryDirectory() as folder:
            Path(folder, "laptop.json").write_text(json.dumps({
                "_device": "laptop",
                "_quota_anchors": {"codex": [row(wk(350), 52.0)]},
            }), encoding="utf-8")  # 对端快照一
            Path(folder, "studio.json").write_text(json.dumps({
                "_device": "studio",
                "_quota_anchors": {"codex": [row(wk(360), 52.0)]},
            }), encoding="utf-8")  # 对端快照二
            Path(folder, "broken.json").write_text("{not json", encoding="utf-8")
            Path(folder, "notes.txt").write_text("{}", encoding="utf-8")
            config = {"sync_dir": folder, "device_id": "studio"}
            devices, peer_anchors = quota_detail.device_ledgers({}, config)
        # 没带账本的设备不参与 token 合并，只有本机。
        self.assertEqual([entry[0] for entry in devices], [SELF])
        # 自己那份快照不算 peer；坏文件和非 json 文件跳过。
        self.assertEqual([len(peer_anchors)], [1])
        self.assertEqual([r["reset"] for r in peer_anchors[0]["codex"]], [wk(350)])


# ---------------------------------------------------------------- 详情输出


class NoEvents:
    """没有逐条事件：窗口里的用量全靠账本。"""

    def claude(self, with_path=False):
        return []

    def claude_paths(self):
        return []

    def codex(self, spans):
        return []

    def gemini_entries(self):
        return {}

    gemini_cost = None


class QuotaDetailOutputTests(unittest.TestCase):
    def detail(self, payload, devices, anchors, charted, window_tokens=None):
        patches = [
            mock.patch.object(quota_detail, "device_ledgers", return_value=(devices, [])),
            mock.patch.object(quota_detail, "cycle_specs", return_value=(charted, [], anchors)),
        ]
        if window_tokens is not None:
            patches.append(mock.patch.object(quota_detail, "window_tokens", return_value=window_tokens))
        for patcher in patches:
            patcher.start()
            self.addCleanup(patcher.stop)
        return quota_detail.build_quota_detail(payload, {}, NoEvents(), fixed_book(), {})["cycles"]

    def inflated_case(self, stale):
        now = int(time.time())
        reset, earlier = now + 5 * DAY, now + 2 * DAY
        anchors = {"codex": [row(earlier, 91), row(reset, 91)]}
        live = {"pw": 22, "rw": reset, "q_updated": now - 8}
        if stale:
            live["pw_stale"] = True
        devices = [(SELF, {}, None, {}),
                   ("mini", {}, {"codex": {"pw": 91, "rw": earlier, "q_updated": now}}, {})]
        return self.detail({"codex": live}, devices, anchors, ["codex"],
                           window_tokens=(987_654_321, {}, False, 42.5))

    def test_current_cycle_shows_the_live_percentage_not_the_saved_peak(self):
        current, finished = self.inflated_case(stale=False)
        self.assertEqual((current["used_pct"], current["tokens"]), (22, 987_654_321))
        self.assertTrue(current["projection_available"])
        self.assertEqual(finished["used_pct"], 91)
        self.assertFalse(finished["projection_available"])

    def test_stale_live_reading_leaves_the_current_percentage_unknown(self):
        current = self.inflated_case(stale=True)[0]
        self.assertIsNone(current["used_pct"])
        self.assertFalse(current["projection_available"])

    def test_peer_reading_fills_in_when_local_has_none(self):
        now = int(time.time())
        reset = now + W - 2 * HOUR
        snapshots = (
            {"codex": {"pw": 9, "rw": reset, "q_updated": now - 50}},
            {"codex": {"pw": 27, "rw": reset + 2, "q_updated": now - 5}},
            {"codex": {"pw": 88, "rw": reset, "q_updated": now, "pw_stale": True}},
        )
        devices = [(f"peer{i}", {}, snap, {}) for i, snap in enumerate(snapshots)]
        self.assertEqual(quota_detail.current_used({}, devices, "codex", reset, "week", now), 27)

    def test_local_reading_wins_over_a_newer_peer_reading(self):
        now = int(time.time() // 1)
        reset = now + 4 * DAY
        local = {"codex": {"pw": 4, "rw": reset, "q_updated": now - 600}}
        devices = [("peer", {}, {"codex": {"pw": 50, "rw": reset, "q_updated": now}}, {})]
        self.assertEqual(quota_detail.current_used(local, devices, "codex", reset, "week", now), 4)

    def test_reading_for_another_window_is_not_used(self):
        now = int(time.time() // 1)
        reset = now + 4 * DAY
        local = {"codex": {"pw": 4, "rw": reset + JITTER + 60, "q_updated": now}}
        self.assertIsNone(quota_detail.current_used(local, [], "codex", reset, "week", now))
        self.assertIsNone(quota_detail.current_used(local, [], "codex", reset + JITTER + 60,
                                                    "month", now))

    def test_each_cycle_reports_its_window_tokens_and_cost(self):
        reset = at(2026, 9, 18, 10)
        anchors = {"grok": [monthly(reset, 36.0)], "codex": [row(reset, 14.0)]}
        ledger = {"grok": {"2026-08-25": {"in": 650, "cost": 4.5}}}
        devices = [("mini", ledger, {}, quota_detail.daily_from_tools(ledger))]
        by_tool = {c["tool"]: c for c in self.detail({}, devices, anchors, ["grok", "codex"])}
        self.assertEqual(by_tool["grok"]["window"], "month")
        self.assertEqual(by_tool["grok"]["start"], at(2026, 8, 18, 10))
        self.assertEqual((by_tool["grok"]["tokens"], by_tool["grok"]["cost"]), (650, 4.5))
        self.assertEqual(by_tool["codex"]["window"], "week")


# ---------------------------------------------------------------- 周期成本


def ledger_devices(ledger, name="mini"):
    return [(name, ledger, {}, quota_detail.daily_from_tools(ledger))]


def claude_window(devices, start, end, events=None):
    return quota_detail.window_tokens(devices, "claude", "c", start, end, events)


class LedgerCostAllocationTests(unittest.TestCase):
    """只有账本（没有逐条事件）时：整日算全价，首尾不完整的日子按 token 占比分摊。"""

    def test_whole_days_cost_in_full_and_edge_days_by_token_share(self):
        hours = [0 for _ in range(24)]
        hours[3], hours[20] = 150, 450
        ledger = {"claude": {
            "2027-02-09": {"in": 600, "cost": 6.0, "hours": hours},
            "2027-02-10": {"in": 900, "cost": 4.0},
            "2027-02-11": {"in": 70, "cost": 77.0},
        }}  # 三天的账本
        start = quota_detail.local_day_range("2027-02-09")[0] + 12 * HOUR
        end = quota_detail.local_day_range("2027-02-11")[0]
        tokens, _per_device, approx, cost = claude_window(ledger_devices(ledger), start, end)
        self.assertEqual(tokens, 450 + 900)
        self.assertIs(approx, False)
        # 9 日下午占当天 450/600 的 token，成本摊 3/4；11 日不在窗口里。
        self.assertAlmostEqual(cost, 4.0 + 6.0 * 0.75)

    def test_partial_day_with_cost_but_no_tokens_adds_nothing(self):
        ledger = {"claude": {"2027-02-09": {"cost": 5.5}}}
        start = quota_detail.local_day_range("2027-02-09")[0] + 8 * HOUR
        self.assertEqual(claude_window(ledger_devices(ledger), start, start + 4 * HOUR)[3], 0.0)

    def test_whole_day_with_cost_but_no_tokens_adds_nothing(self):
        ledger = {"claude": {"2027-02-09": {"cost": 5.5}}}
        start, end = quota_detail.local_day_range("2027-02-09")
        self.assertEqual(claude_window(ledger_devices(ledger), start, end)[3], 0.0)

    def test_bad_cost_values_become_null_so_json_stays_valid(self):
        start, end = quota_detail.local_day_range("2027-02-09")
        for raw in (float("nan"), float("-inf"), "nan", "Infinity", "abc", -2.5, False,
                    10 ** 500):
            with self.subTest(raw=repr(raw)[:20]):
                ledger = {"claude": {"2027-02-09": {"in": 25, "cost": raw}}}
                self.assertIsNone(quota_detail.day_cost(ledger, "claude", "2027-02-09"))
                cost = claude_window(ledger_devices(ledger), start, end)[3]
                encoded = json.dumps({"cost": cost}, allow_nan=False)
                self.assertIsNone(json.loads(encoded)["cost"])

    def test_missing_cost_is_unknown_when_there_were_tokens_and_zero_otherwise(self):
        start, end = quota_detail.local_day_range("2027-02-09")
        for tokens, expected in ((25, None), (0, 0.0)):
            with self.subTest(tokens=tokens):
                ledger = {"claude": {"2027-02-09": {"in": tokens}}}
                self.assertEqual(claude_window(ledger_devices(ledger), start, end)[3], expected)


class EventCostAllocationTests(unittest.TestCase):
    """本机有逐条事件时：事件能完整对上账本就用逐条成本，否则退回按 token 占比。"""

    DAY_KEY = "2027-02-09"

    def own_day(self, requests, day_cost=10.0, day_tokens=400):
        """requests: [(小时, token, 成本或 None)] → (设备表, 事件 (时刻, 日期, token, 成本), 当日起, 当日止)。"""
        day_start, day_end = quota_detail.local_day_range(self.DAY_KEY)
        events, hours = [], [0] * 24
        for hour, tokens, cost in requests:
            events.append((day_start + hour * HOUR, self.DAY_KEY, tokens, cost))
            hours[hour] = hours[hour] + tokens
        ledger = {"claude": {self.DAY_KEY: {"in": day_tokens, "cost": day_cost, "hours": hours}}}
        devices = [(SELF, ledger, None, quota_detail.daily_from_tools(ledger))]
        return (devices, events, day_start, day_end)

    def test_matching_events_use_their_own_costs_for_a_partial_day(self):
        devices, events, start, end = self.own_day([(5, 240, 7.0), (19, 160, 3.0)])
        tokens, _d, _a, cost = claude_window(devices, start + 12 * HOUR, end, events)
        self.assertEqual((tokens, cost), (160, 3.0))

    def test_incomplete_or_uncosted_or_mismatched_events_fall_back_to_token_share(self):
        variants = {
            "只缓存到一部分": [(19, 160, 3.0)],
            "事件没有成本": [(5, 240, None), (19, 160, None)],
            "成本和账本对不上": [(5, 240, 70.0), (19, 160, 30.0)],
        }
        for label, requests in variants.items():
            with self.subTest(label):
                devices, events, start, end = self.own_day(requests)
                cost = claude_window(devices, start + 12 * HOUR, end, events)[3]
                self.assertEqual(cost, 10.0 * 160 / 400)

    def test_complete_events_prove_a_sub_hour_window_was_empty(self):
        devices, events, start, _end = self.own_day([(14, 400, 10.0)])
        window = (start + 14 * HOUR + 20 * 60, start + 15 * HOUR)
        tokens, _d, _a, cost = claude_window(devices, *window, events)
        self.assertEqual([tokens, cost], [0, 0.0])

class CodexEventTests(CodexTestCase):
    def test_codex_events_skip_the_reserve_model_and_count_cached_tokens(self):
        # 输入 140（含缓存 100）+ 输出 15：token 记 155，缓存不再加一次；Reserve 的 360 不进额度周期
        self.put("rollout-main.jsonl", session_meta("main"), turn_context("2026-12-15T01:00:00Z", "gpt-5.5"),
                 token_count("2026-12-15T01:30:00Z", (140, 100, 15, 0), (140, 100, 15, 0)))
        self.put("rollout-reserve.jsonl", session_meta("reserve"), turn_context("2026-12-15T02:00:00Z", "gpt-reserve"),
                 token_count("2026-12-15T02:30:00Z", (360, 0, 0, 0), (360, 0, 0, 0)))
        self.scan()
        events = EventSource(self.book, self.cache).codex([(1, 2_000_000_000)])
        self.assertEqual([e[2] for e in events], [155])
        self.assertAlmostEqual(events[0][3], self.book.codex_cost("gpt-5.5", 140, 100, 15))


# ---------------------------------------------------------------- 同步快照


class SyncSnapshotQuotaTests(unittest.TestCase):
    class Sources(sync.Sources):
        """账本和统计页换成假的（这里只看周期锚点），锚点走真实文件。"""

        def ledger(self):
            return {}

        def dashboard(self):
            return None

    def publish(self, content=None):
        with isolated_anchor_store() as path:
            sync_dir = os.path.join(os.path.dirname(path), "sync")
            os.makedirs(sync_dir)
            Path(os.path.dirname(path), "config.json").write_text(
                json.dumps({"sync_dir": sync_dir, "device_id": "dev"}), encoding="utf-8")
            if content is not None:
                Path(path).write_text(content, encoding="utf-8")
            self.assertEqual(sync.write_sync({}, self.Sources()), 0)
            return json.loads(Path(sync_dir, "dev.json").read_text(encoding="utf-8"))

    def test_local_anchors_are_published_with_the_snapshot(self):
        anchors = {"codex": [row(wk(350), 52.0)], "grok": [monthly(wk(352), 8.0)]}
        self.assertEqual(self.publish(json.dumps({"anchors": anchors}))["_quota_anchors"], anchors)

    def test_no_anchor_key_when_there_is_nothing_to_share(self):
        self.assertNotIn("_quota_anchors", self.publish(json.dumps({"anchors": {}})))
        self.assertNotIn("_quota_anchors", self.publish())

    def test_unreadable_anchor_file_is_left_out_of_the_snapshot(self):
        self.assertNotIn("_quota_anchors", self.publish("{坏了"))


if __name__ == '__main__':
    raise SystemExit(unittest.main())
