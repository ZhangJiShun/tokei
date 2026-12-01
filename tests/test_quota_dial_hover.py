import re
import unittest

from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


def read(name):
    return (SRC / name).read_text(encoding="utf-8")


class QuotaDialHoverTests(unittest.TestCase):
    """表盘悬停「轨道吸附标签」（2026-12-01 效果图方案 B）：通用，所有工具的表盘自动带上。"""

    @skip_unless_macos_swift()
    def test_hit_testing_geometry(self):
        result = run_swift_check([SRC / "QuotaDialGeometry.swift", SWIFT_TESTS_DIR / "QuotaDialGeometryCheck.swift"])
        self.assertIn("quota dial geometry checks passed", result.stdout)

    def test_geometry_is_pure(self):
        text = read("QuotaDialGeometry.swift")
        for bad in ("import SwiftUI", "import AppKit"):
            self.assertNotIn(bad, text)

    def test_dial_and_hover_share_one_geometry(self):
        """表盘画图和悬停命中用同一套半径 / 线宽，圈数变了不会对不上。"""
        dial = read("QuotaDial.swift")
        self.assertIn("QuotaDialGeometry.radii(count: wins.count)", dial)
        self.assertIn("QuotaDialGeometry.strokes(count: wins.count)", dial)
        self.assertIsNone(re.search(r"\[100, 84, 68\]|\[103, 90, 77, 64\]", dial), "半径只在 QuotaDialGeometry 里定义")

    def test_hover_lives_in_the_shared_dial(self):
        """悬停装在所有工具共用的 QuotaDialView 里，而不是某个工具的页面。"""
        dial = read("QuotaDial.swift")
        self.assertIn(".onContinuousHover(coordinateSpace: .local)", dial)
        self.assertIn("QuotaDialOrbitOverlay(", dial)
        self.assertIn("QuotaDialGeometry.unwrap(", dial, "角度连续，跨 12 点钟不绕圈")
        self.assertIn(".zIndex(1)", dial, "标签压在转盘之上")
        hover = read("QuotaDialHover.swift")
        self.assertIn("allowsHitTesting(false)", hover, "标签不挡点击")
        self.assertIn("struct OrbitPlacement: GeometryEffect", hover, "标签沿圆弧走，不走直线")

    def test_follow_curves_come_from_motion(self):
        motion = read("Motion.swift")
        self.assertIn("static var ringHoverFollow", motion)
        self.assertIn("static var ringHoverFade", motion)
        dial = read("QuotaDial.swift")
        self.assertIn("withAnimation(Motion.ringHoverFollow)", dial)


if __name__ == "__main__":
    unittest.main()
