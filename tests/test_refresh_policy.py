import tempfile
import unittest
from pathlib import Path

from _swift_harness import ROOT, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class RefreshPolicyTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_refresh_policy(self):
        r = run_swift_check(
            [
                SRC / "RefreshPolicy.swift",
                SWIFT_TESTS_DIR / "RefreshPolicyCheck.swift",
            ]
        )
        self.assertIn("refresh policy checks passed", r.stdout)

    @skip_unless_macos_swift()
    def test_tail_backoff_and_reset_clamping(self):
        driver = """
import Foundation

@main
struct TailBackoffCheck {
    static func main() {
        func check(_ c: Bool, _ m: String) {
            if !c {
                FileHandle.standardError.write(Data("FAIL: \\(m)\\n".utf8))
                exit(1)
            }
        }
        typealias P = RefreshPolicy

        // 15 分钟尾巴内：刚停手 (<60s) 保持 30s，之后无变动逐步退避到 60s -> 120s -> 240s -> 300s
        let t30 = P.interval(visible: false, watching: true, hadActivityEvent: false, sinceLastActive: 10)
        let t60 = P.interval(visible: false, watching: true, hadActivityEvent: false, sinceLastActive: 60)
        let t180 = P.interval(visible: false, watching: true, hadActivityEvent: false, sinceLastActive: 180)
        let t480 = P.interval(visible: false, watching: true, hadActivityEvent: false, sinceLastActive: 480)
        let t900 = P.interval(visible: false, watching: true, hadActivityEvent: false, sinceLastActive: 900)
        check(t30 == 30, "0..<60s keeps active 30s, got \\(t30)")
        check(t60 > t30 && t60 <= 60, "60..<180s backs off to ~60s, got \\(t60)")
        check(t180 > t60 && t180 <= 120, "180..<480s backs off to ~120s, got \\(t180)")
        check(t480 > t180 && t480 < 300, "480..<900s backs off between 120 and 300, got \\(t480)")
        check(t900 == 300, ">=900s reaches quiet 300s, got \\(t900)")

        // 有新写入事件时保持原活跃 30s 响应
        check(P.interval(visible: false, watching: true, hadActivityEvent: true, sinceLastActive: 120) == 30,
              "new activity event keeps 30s responsiveness")
        check(P.interval(visible: false, watching: true, hadActivityEvent: true, sinceLastActive: 500) == 30,
              "new activity event late in tail still keeps 30s")

        // 即将发生周期重置：即使处于退避期，也不错过重置后补刷（至少等到 activeInterval）
        let clamped = P.interval(
            visible: false, watching: true, hadActivityEvent: false,
            sinceLastActive: 500, nextResetAfterRefresh: 50
        )
        check(clamped >= 30 && clamped <= 60, "upcoming reset clamps 240s backoff to catch reset, got \\(clamped)")

        let clampedSoon = P.interval(
            visible: false, watching: true, hadActivityEvent: false,
            sinceLastActive: 500, nextResetAfterRefresh: 10
        )
        check(clampedSoon == 30, "very near reset never refreshes faster than activeInterval 30s, got \\(clampedSoon)")

        // 已经发生在上次刷新之前的重置不再缩短间隔
        let pastReset = P.interval(
            visible: false, watching: true, hadActivityEvent: false,
            sinceLastActive: 500, nextResetAfterRefresh: -10
        )
        check(pastReset == t480, "past reset before last refresh does not shorten interval, got \\(pastReset)")

        // 面板开着但无写入，同样会在即将重置时按需提前
        let visibleReset = P.interval(
            visible: true, watching: true, hadActivityEvent: false,
            sinceLastActive: 10, nextResetAfterRefresh: 35
        )
        check(visibleReset >= 30 && visibleReset <= 45, "visible quiet clamps to catch reset, got \\(visibleReset)")

        print("tail backoff and reset checks passed")
    }
}
"""
        with tempfile.TemporaryDirectory() as tmp:
            driver_path = Path(tmp) / "TailBackoffCheck.swift"
            driver_path.write_text(driver, encoding="utf-8")
            r = run_swift_check([SRC / "RefreshPolicy.swift", driver_path])
            self.assertIn("tail backoff and reset checks passed", r.stdout)

    def test_open_panel_refreshes_immediately(self):
        main = (SRC / "AppDelegate.swift").read_text()
        self.assertIn("store.refresh(prewarmQuotaDetail: true)", main)


if __name__ == "__main__":
    unittest.main()
