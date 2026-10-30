import re
import unittest
from pathlib import Path

SRC = Path(__file__).resolve().parents[1] / "Tokei" / "Sources" / "Tokei"


class LoadFailureHandlingTests(unittest.TestCase):
    def test_projects_failure_keeps_old_list(self):
        s = (SRC / "ProjectTrailView.swift").read_text()
        self.assertNotIn("?? []\n            DispatchQueue.main.async", s)
        self.assertRegex(s, r"let list: \[TrailProject\]\? =")
        self.assertRegex(s, r"if let list \{\s*cached = list")
        self.assertIn("guard !inFlight else { return }", s)
        self.assertIn("scheduleRetry()", s)
        self.assertIn("asyncAfter(deadline: .now() + 30)", s)

    def test_projects_failure_state_not_skeleton_forever(self):
        s = (SRC / "ProjectTrailView.swift").read_text()
        self.assertRegex(s, r"cached == nil && loadFailed && !loading")
        self.assertIn('L("加载失败")', s)

    def test_dashboard_failure_ends_skeleton_and_retries(self):
        s = (SRC / "DashboardView.swift").read_text()
        self.assertIn("failedPeriods", s)
        self.assertRegex(s, r"failedPeriods\.insert\(key\)")
        self.assertRegex(s, r"failedPeriods\.remove\(key\)")
        self.assertIn("scheduleRetry(period)", s)
        self.assertRegex(s, r"if loading && !loadFailed")
        self.assertRegex(s, r"\$failedPeriods")

    def test_open_in_editor_uses_open_a(self):
        s = (SRC / "ProjectTrailView.swift").read_text()
        self.assertIn('openWithApp("Visual Studio Code", path)', s)
        self.assertIn('openWithApp("Ghostty", path)', s)
        self.assertIn('URL(fileURLWithPath: "/usr/bin/open")', s)
        self.assertNotRegex(s, r'arguments = \["(code|ghostty)"')
        self.assertIn("fputs(\"Tokei open -a", s)


if __name__ == "__main__":
    unittest.main()
