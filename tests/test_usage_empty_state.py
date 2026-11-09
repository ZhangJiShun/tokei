import sys
import re
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "Tokei" / "Sources" / "Tokei"


class UsageEmptyStateTests(unittest.TestCase):
    @unittest.skipUnless(sys.platform == "darwin", "Native Swift app tests require macOS")
    def test_swift_empty_state_checks(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / "usage-empty-state-check"
            result = subprocess.run(
                [
                    "swiftc",
                    "-parse-as-library",
                    str(SRC / "Model.swift"),
                    str(SRC / "L10n.swift"),
                    str(SRC / "UsageEmptyState.swift"),
                    str(ROOT / "tests/swift/UsageEmptyStateCheck.swift"),
                    "-o",
                    str(binary),
                ],
                capture_output=True,
                text=True,
                cwd=ROOT,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            result = subprocess.run([str(binary)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("usage empty state checks passed", result.stdout)


class RefreshSchedulingTests(unittest.TestCase):
    """面板的刷新调度。这些是真实故障的回归护栏，不是风格检查。"""

    def setUp(self):
        self.main = (SRC / "main.swift").read_text()

    def test_timer_runs_in_common_mode(self):
        """Timer.scheduledTimer 只注册 .default 模式：用户一滚动面板，
        runloop 进入 .eventTracking，自动刷新就停摆——越盯着看越不更新。"""
        self.assertIn("RunLoop.main.add(tick, forMode: .common)", self.main)
        # 定时刷新不能再退回 scheduledTimer
        refresh_timers = re.findall(
            r"Timer\.scheduledTimer\([^)]*\)\s*\{[^}]*store\.refresh\(\)", self.main
        )
        self.assertEqual(refresh_timers, [], "refresh timer must not use .default mode")

    def test_panel_open_refreshes_faster_than_idle(self):
        self.assertLess(
            self._interval("visibleRefreshInterval"),
            self._interval("idleRefreshInterval"),
            "an open panel must refresh more often than a closed one",
        )

    def test_scheduling_counts_the_refresh_the_panel_itself_triggered(self):
        """打开面板会顺手刷一次；调度要认这一次，否则开完面板马上又刷一遍。"""
        self.assertIn("lastRefreshStartedAt = Date()", self.main)
        self.assertIn(
            "Date().timeIntervalSince(self.store.lastRefreshStartedAt) >= due", self.main
        )

    def test_ui_can_tell_a_refresh_is_in_flight(self):
        """空态卡片要靠它区分「真没用量」和「还没刷出来」。"""
        self.assertIn("@Published var isRefreshing", self.main)
        self.assertIn("didSet { syncRefreshingFlag() }", self.main)
        self.assertIn("isRefreshing = refreshInFlight", self.main)

    def test_refresh_pauses_while_user_is_away(self):
        """锁屏、屏幕睡眠、系统睡眠时不该每隔几十秒拉起一次 Python。"""
        for name in ("screensDidSleepNotification", "willSleepNotification", "com.apple.screenIsLocked"):
            self.assertIn(name, self.main)
        self.assertIn("refreshPauseReasons.isEmpty", self.main)

    def test_quiet_refresh_is_slower_than_idle(self):
        self.assertLess(self._interval("idleRefreshInterval"), self._interval("quietRefreshInterval"))

    def test_failed_refresh_records_duration_for_backoff(self):
        """失败也要记下耗时。tick 用 lastRefreshDuration * 2 退避，
        失败后 duration 仍是 0 的话，慢失败会立刻再刷。"""
        start = self.main.index("guard let loaded = u else {")
        end = self.main.index("let local = loaded.quotasForPresentation()")
        failure_branch = self.main[start:end]
        self.assertIn(
            "self.lastRefreshDuration = Date().timeIntervalSince(startedAt)",
            failure_branch,
        )
        self.assertIn(
            "DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.refresh() }",
            failure_branch,
        )
        self.assertNotIn("hadPendingRefresh", failure_branch)

    def test_finish_refresh_does_not_immediately_restart(self):
        """一轮结束只清 in-flight，不要立刻再 performRefresh。
        以前 tick 在扫描中会置 pending、结束立刻再开，和自己抢采集器锁。"""
        start = self.main.index("private func finishRefresh()")
        end = self.main.index("private static func liveClaudeOrg")
        body = self.main[start:end]
        self.assertIn("refreshInFlight = false", body)
        self.assertNotIn("performRefresh()", body)
        self.assertNotIn("refreshPending", self.main)

    def test_collector_runs_are_serialized(self):
        """几个页面同时拉起采集器会在 Python 文件锁上干等，干等时间算进超时，导致偶发超时。"""
        loader = (SRC / "DataLoader.swift").read_text()
        body = loader[loader.index("static func runScriptRaw("):]
        self.assertIn("collectorQueueLock.lock()", body[:body.index("let proc = Process()")])

    def _interval(self, name):
        policy = (SRC / "RefreshPolicy.swift").read_text()
        name = {"visibleRefreshInterval": "visibleInterval", "idleRefreshInterval": "idleInterval",
                "quietRefreshInterval": "quietInterval"}.get(name, name)
        match = re.search(rf"{name}:\s*TimeInterval\s*=\s*([0-9.]+)", policy)
        self.assertIsNotNone(match, f"{name} not found")
        return float(match.group(1))


if __name__ == "__main__":
    unittest.main()
