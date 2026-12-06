import unittest

from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class MonitorKeyControlTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_timeout_backoff_and_fast_filter(self):
        result = run_swift_check([SRC / "BrightnessLogic.swift", SRC / "SystemEventTap.swift", SWIFT_TESTS_DIR / "MonitorKeyControlCheck.swift"])
        self.assertIn("monitor key checks passed", result.stdout)

    def test_monitor_uses_background_event_tap(self):
        source = (SRC / "MonitorKeyControl.swift").read_text()
        self.assertIn("mode: .background", source)
        self.assertNotIn("CFRunLoopGetMain", source)
        # 快照靠变化通知更新，不许用常驻轮询定时器把后台开销加回来。
        self.assertNotIn("Timer.scheduledTimer", source)
        self.assertIn("didChangeScreenParametersNotification", source)
        self.assertIn("objectWillChange", source)
        self.assertIn("CGEvent(source: nil)?.location", source)


if __name__ == "__main__":
    unittest.main()
