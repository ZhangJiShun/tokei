import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "Tokei" / "Sources" / "Tokei"


def read(name):
    return (SRC / name).read_text()


class MotionTests(unittest.TestCase):
    def test_one_place_defines_every_curve(self):
        """曲线和时长只在 Motion.swift 里定义；各页面引用它，之后调一处全局生效。"""
        motion = read("Motion.swift")
        for name in ("page", "pageOut", "value", "ring", "tint", "expand", "spring", "stagger",
                     "pageTransition", "reduced"):
            self.assertIn(name, motion)
        # 系统「减少动态效果」：全部降级成短淡入，现读现用
        self.assertIn("accessibilityDisplayShouldReduceMotion", motion)
        self.assertIn("reduced ? fade", motion)
        # 只用 macOS 13 就有的接口
        for newer in ("phaseAnimator", "scrollTransition", "sensoryFeedback", "KeyframeAnimator"):
            self.assertNotIn(newer, motion)

    def test_pages_fade_and_cards_stagger(self):
        panel = read("PanelView.swift")
        self.assertIn("withAnimation(Motion.page) { mode = next }", panel)
        self.assertNotIn("withAnimation(.easeInOut(duration: 0.35))", panel, "切页不再各写各的时长")
        # 总览和设置：卡片依次浮现
        self.assertGreaterEqual(panel.count(".staggerIn("), 12)
        motion = read("Motion.swift")
        self.assertIn("RenderMode.offscreen", motion, "离屏截图里 onAppear 不触发，必须直接是最终状态")
        self.assertIn("staggerLimit = 6", motion)

    def test_numbers_roll_and_rings_grow(self):
        for name, needles in {
            "QuotaDial.swift": ("numberTransition(", "animation(Motion.ring, value: tool)", "animatableData"),
            "OverviewComponents.swift": ("numberTransition(total)", "Motion.expand", "matchedGeometryEffect(id: \"pill\"",
                                         "ForEach([tint]"),
            "Design.swift": ("Motion.spring", "matchedGeometryEffect(id: \"thumb\"", "Motion.ring"),
        }.items():
            text = read(name)
            for needle in needles:
                self.assertIn(needle, text, f"{name} 缺 {needle}")
        # 数字变化走统一的修饰器：值（文字本身）变了才动画，后台刷新值没变就不动
        self.assertIn("contentTransition(.numericText())", read("Motion.swift"))

    def test_first_load_shows_a_skeleton_not_a_spinner(self):
        for name in ("DashboardView.swift", "ProjectTrailView.swift", "QuotaHistoryView.swift"):
            self.assertIn("SkeletonBlock(", read(name), f"{name} 首次加载要有骨架屏")
        self.assertNotIn("ProgressView()", read("DashboardView.swift"))
        self.assertNotIn("ProgressView()", read("ProjectTrailView.swift"))
        self.assertIn("TimelineView", read("Motion.swift"), "微光用时间驱动，不靠 repeatForever 状态动画")

    def test_the_range_switch_no_longer_disables_animations(self):
        design = read("Design.swift")
        self.assertNotIn("disablesAnimations", design)
        self.assertIn("withAnimation(Motion.value) { sel = k }", design)


if __name__ == "__main__":
    unittest.main()
