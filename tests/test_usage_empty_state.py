import re
import unittest

from _swift_harness import ROOT, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class EmptyStateSwiftTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_empty_state_logic_passes_swift_checks(self):
        harness = SWIFT_TESTS_DIR / "UsageEmptyStateCheck.swift"
        outcome = run_swift_check([SRC / "Model.swift", SRC / "L10n.swift", SRC / "UsageEmptyState.swift", harness])
        self.assertIn("usage empty state checks passed", outcome.stdout)


class RefreshScheduleGuards(unittest.TestCase):
    """面板刷新调度的回归护栏：每一条都对应过真实故障，不是风格检查。"""

    SHORT_NAMES = {"visibleRefreshInterval": "visibleInterval", "idleRefreshInterval": "idleInterval",
                   "quietRefreshInterval": "quietInterval"}

    def setUp(self) -> None:
        self.main = "\n".join((SRC / name).read_text() for name in ("AppDelegate.swift", "AppStore.swift"))

    def seconds(self, label):
        key = self.SHORT_NAMES.get(label, label)
        found = re.search(rf"{key}:\s*TimeInterval\s*=\s*([0-9.]+)", (SRC / "RefreshPolicy.swift").read_text())
        self.assertIsNotNone(found, f"{key} not found")
        return float(found.group(1))

    def assertMainHas(self, *needles):
        for needle in needles:
            self.assertIn(needle, self.main)

    def test_refresh_timer_uses_common_run_loop_mode(self):
        """scheduledTimer 只挂 .default 模式：用户一滚动面板，run loop 切到 .eventTracking，
        自动刷新就停了，越盯着看越不更新。"""
        self.assertMainHas("RunLoop.main.add(tick, forMode: .common)")
        # 定时刷新不许退回 scheduledTimer
        leftovers = re.findall(r"Timer\.scheduledTimer\([^)]*\)\s*\{[^}]*store\.refresh\(\)", self.main)
        self.assertEqual(leftovers, [], "refresh timer must not use .default mode")

    def test_open_panel_polls_more_often_than_idle(self):
        faster, slower = self.seconds("visibleRefreshInterval"), self.seconds("idleRefreshInterval")
        self.assertLess(faster, slower, "an open panel must refresh more often than a closed one")

    def test_schedule_credits_the_refresh_opening_the_panel_caused(self):
        """打开面板会顺手刷一次；调度得认账，否则刚打开又重复刷一遍。"""
        self.assertMainHas("lastRefreshStartedAt = Date()",
                           "Date().timeIntervalSince(self.store.lastRefreshStartedAt) >= due")

    def test_ui_knows_when_a_refresh_is_running(self):
        """空态卡片靠它分清「真没用量」和「还没刷出来」。"""
        self.assertMainHas("@Published var isRefreshing", "didSet { syncRefreshingFlag() }",
                           "isRefreshing = refreshInFlight")

    def test_refresh_stops_while_the_user_is_away(self):
        """锁屏、屏幕睡眠、系统睡眠时，不该每隔几十秒拉起一次 Python。"""
        self.assertMainHas("screensDidSleepNotification", "willSleepNotification", "com.apple.screenIsLocked",
                           "refreshPauseReasons.isEmpty")

    def test_quiet_mode_polls_less_often_than_idle(self):
        self.assertLess(self.seconds("idleRefreshInterval"), self.seconds("quietRefreshInterval"))

    def test_failed_refresh_still_records_its_duration(self):
        """退避用 lastRefreshDuration * 2；失败时时长仍是 0 的话，慢失败会立刻重刷。"""
        begin = self.main.index("guard let loaded = u else {")
        branch = self.main[begin:self.main.index("let local = loaded.quotasForPresentation()")]
        for needle in ("self.lastRefreshDuration = Date().timeIntervalSince(startedAt)",
                       "DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.refresh() }"):
            self.assertIn(needle, branch)
        self.assertNotIn("hadPendingRefresh", branch)

    def test_finishing_a_refresh_never_restarts_one(self):
        """收尾只清 in-flight 标记。过去扫描中途 tick 会记一个 pending，结束就立刻再开，
        结果和自己抢采集器锁。"""
        begin = self.main.index("private func finishRefresh()")
        body = self.main[begin:self.main.index("private static func liveClaudeOrg")]
        self.assertIn("refreshInFlight = false", body)
        self.assertNotIn("performRefresh()", body)
        self.assertNotIn("refreshPending", self.main)

    def test_collector_launches_queue_up_one_at_a_time(self):
        """多个页面同时拉采集器，会在 Python 文件锁上干等，等待时间算进超时，偶发超时就是这么来的。"""
        loader = (SRC / "DataLoader.swift").read_text()
        raw = loader[loader.index("static func runScriptRaw("):]
        before_process = raw[:raw.index("let proc = Process()")]
        self.assertIn("collectorQueueLock.lock()", before_process)


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
