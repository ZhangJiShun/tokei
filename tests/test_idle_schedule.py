import unittest

from _swift_harness import SRC


def _extract_swift_func(source: str, signature_prefix: str) -> str:
    start = source.index(signature_prefix)
    brace = source.index("{", start)
    depth = 0
    in_str = False
    escape = False
    for idx in range(brace, len(source)):
        ch = source[idx]
        if in_str:
            if escape:
                escape = False
            elif ch == "\\":
                escape = True
            elif ch == '"':
                in_str = False
            continue
        if ch == '"':
            in_str = True
        elif ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return source[start : idx + 1]
    raise AssertionError(f"Unclosed Swift function for {signature_prefix}")


class IdleScheduleGuardsTests(unittest.TestCase):
    def setUp(self):
        self.app = (SRC / "AppDelegate.swift").read_text(encoding="utf-8")

    def test_no_two_second_polling_when_usage_is_nil(self):
        sched = _extract_swift_func(self.app, "private func scheduleNextRefreshTimer(")
        self.assertNotIn("Timer(timeInterval: StatusTiming.tick", sched)

    def test_refresh_timer_coalesces_matching_deadlines_and_immediate_dispatch(self):
        sched = _extract_swift_func(self.app, "private func scheduleNextRefreshTimer(")
        self.assertIn("scheduledRefreshIsSafety", sched)
        self.assertIn("immediateRefreshQueued", sched)
        self.assertIn("fireDate.timeIntervalSince(", sched)

    def test_activity_redraw_throttled_per_tool_and_expiry_accounts_for_resets(self):
        handle = _extract_swift_func(self.app, "private func handleToolActivity(")
        self.assertIn("lastActivityRedrawAt", handle)
        expiry = _extract_swift_func(self.app, "private func scheduleDynamicExpiry(")
        self.assertIn("nextQuotaReset", expiry)
        self.assertIn("fireDate.timeIntervalSince(", expiry)

    def test_reset_aware_refresh_and_cached_quota_alert_tools(self):
        wanted = _extract_swift_func(self.app, "private func wantedRefreshInterval(")
        self.assertIn("nextResetAfterRefresh", wanted)
        self.assertIn("nextQuotaReset", wanted)
        digest = _extract_swift_func(self.app, "private static func relevantDefaultsDigest()")
        self.assertIn("AppPreferences.quotaAlertsEnabled", digest)
        self.assertIn("QuotaAlertCoordinator.windowsKey", digest)

    def test_dial_candidates_and_wake_activity_clock_not_filtered_out(self):
        handle = _extract_swift_func(self.app, "private func handleToolActivity(")
        self.assertLess(
            handle.index("activityTracker.note(event.tool, at: event.at)"),
            handle.index("guard refreshPauseReasons.isEmpty"),
        )
        self.assertIn("activityWatcher.refresh(tools: Set(ActivityTool.all))", self.app)
        watcher = (SRC / "ActivityWatcher.swift").read_text(encoding="utf-8")
        self.assertIn("ActivityClock.shared.record(tool, at: at)", watcher)


if __name__ == "__main__":
    unittest.main()
