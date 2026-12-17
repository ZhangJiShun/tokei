import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "Tokei" / "Sources" / "Tokei"


def read(name):
    if name == "PanelView.swift":
        return "\n".join(p.read_text(encoding="utf-8") for p in sorted((SRC).glob("PanelView*.swift")))
    return (SRC / name).read_text(encoding="utf-8")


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

    def test_no_view_writes_its_own_animation_curve(self):
        """除 Motion.swift 外，任何文件都不许自己写 withAnimation(.easeInOut(…)) / .animation(.spring(…)) 之类。"""
        import re
        raw = re.compile(r"(withAnimation|\.animation)\(\s*\.(easeInOut|easeOut|easeIn|linear|spring|interactiveSpring|timingCurve|bouncy|smooth|snappy)\b")
        offenders = []
        for path in sorted(SRC.glob("*.swift")):
            if path.name == "Motion.swift":
                continue
            for number, line in enumerate(path.read_text().splitlines(), start=1):
                code = line.split("//")[0]
                if raw.search(code):
                    offenders.append(f"{path.name}:{number}")
        self.assertEqual([], offenders, "动画曲线只能引用 Motion.swift：" + ", ".join(offenders))

    def test_reduce_motion_silences_the_loud_animations(self):
        """刷新转圈在系统「减少动态效果」下要停；「有新版本」圆环不再无限旋转（2026-11-04 改为静止，省 CPU）。
        成就弹跳 / 扫光和撒花是用户明确要保留的庆祝效果（只在打开回顾页时播一次），不降级。"""
        panel, design = read("PanelView.swift"), read("Design.swift")
        wrapped = read("WrappedView.swift") + "\n" + read("WrappedPieces.swift")  # 徽章、撒花在零件文件里
        self.assertNotIn("repeatForever", panel, "面板里不要无限循环的动画：它会让整块面板每一帧都重算")
        self.assertNotIn("Motion.spin", panel)
        self.assertIn("if spinning && !Motion.reduced", design)
        self.assertIn("Motion.pop", wrapped)
        self.assertIn("Motion.fall(", wrapped)

    def test_pages_fade_and_cards_stagger(self):
        panel = read("PanelView.swift")
        # 换页统一走 go(to:)：先在后面搭好，下一轮再淡入（2026-12-03，见 test_switch_order.py）
        self.assertIn("withAnimation(Motion.pageReveal)", panel)
        self.assertNotRegex(panel, r"withAnimation\(Motion\.page\) \{ mode = ", "换页不能绕过 go(to:) 直接带动画改 mode")
        self.assertNotIn("withAnimation(.easeInOut(duration: 0.35))", panel, "切页不再各写各的时长")
        # 总览和设置：卡片依次浮现
        self.assertGreaterEqual(panel.count(".staggerIn("), 12)
        motion = read("Motion.swift")
        self.assertIn("RenderMode.offscreen", motion, "离屏截图里 onAppear 不触发，必须直接是最终状态")
        self.assertIn("staggerLimit = 6", motion)

    def test_numbers_roll_and_rings_grow(self):
        for name, needles in {
            "QuotaDial.swift": ("numberTransition(", "animation(Motion.ring, value: tool)", "animatableData"),
            "OverviewComponents.swift": ("numberTransition(total)", "DisclosureReveal(open: open, style: .edge, measureID: item.id)", "matchedGeometryEffect(id: \"pill\"",
                                         "ForEach([tint]"),
            "Design.swift": ("Motion.spring", "matchedGeometryEffect(id: \"thumb\"", "Motion.ring"),
        }.items():
            text = read(name)
            for needle in needles:
                self.assertIn(needle, text, f"{name} 缺 {needle}")
        # 数字变化走统一的修饰器：值（文字本身）变了才动画，后台刷新值没变就不动
        self.assertIn("contentTransition(.numericText())", read("Motion.swift"))

    def test_every_disclosure_uses_the_one_component(self):
        """折叠 / 展开只有一个组件（2026-11-18 效果图 v8「A 平滑」）：内容区高度从 0 长开并裁切，箭头只有右箭头转 90°。"""
        motion, disclosure = read("Motion.swift"), read("Disclosure.swift")
        self.assertIn("func disclose(opening: Bool)", motion)
        self.assertIn("dampingFraction: 1", motion, "平滑弹簧：不回弹")
        self.assertIn("opening ? 0.42 : 0.30", motion, "收起比展开快")
        for needle in ("struct RevealLayout: Layout", "animatableData", ".clipped()", "allowsHitTesting(open)",
                       "struct DisclosureChevron", "rotationEffect(.degrees(open ? 90 : 0))"):
            self.assertIn(needle, disclosure)
        users = {
            "OverviewComponents.swift": 1, "PanelView.swift": 6, "DashboardRankings.swift": 2, "ActivityHeatmapView.swift": 1,
            "QuotaHistoryView.swift": 1,
            "WrappedView.swift": 1, "AccountQuotaCards.swift": 2, "AccountSync.swift": 1, "WakeSectionView.swift": 1,
        }
        for name, count in users.items():
            self.assertGreaterEqual(read(name).count("DisclosureReveal("), count, f"{name} 的折叠没换成统一组件")
        # 旧写法：箭头上下互换、右箭头换下箭头
        import re
        swap = re.compile(r'"chevron\.(down|up)"\s*:\s*"chevron\.(right|up|down)"')
        for path in sorted(SRC.glob("*.swift")):
            self.assertIsNone(swap.search(path.read_text()), f"{path.name} 还在用换图标的箭头，改用 DisclosureChevron")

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

    def test_reveal_grow_does_not_hijack_layout_animation_or_clip_width(self):
        """边缘显影里的环/条不得直接把 Motion.revealGrow 挂在视图修饰器上，否则会接管外层位置动画导致脱离文字飘动；
        折叠布局收起无子视图时须保留建议宽度（仅高度为 0），避免首次展开从中间往两边裁切。"""
        design = read("Design.swift")
        disclosure = read("Disclosure.swift")
        overview = read("OverviewComponents.swift")
        self.assertNotIn(
            ".animation(Motion.revealGrow(",
            design,
            "RingFigureCell/MiniBar 不要用 .animation(Motion.revealGrow(...)) 挂在视图上，改在 onChange 里用 withAnimation 单独驱动进度",
        )
        self.assertNotIn(
            "guard let child = subviews.first else { return .zero }",
            disclosure,
            "RevealLayout 无子视图时须保留 proposal.width，不能返回 .zero 导致首次展开横向裁切",
        )
        self.assertNotIn(
            "HasEmbeddedCopyButtonKey",
            overview,
            "列表嵌入工具详情的相机按钮留白应直接由 CardHeadRow 占位，不再靠 preference 二次下推 24pt",
        )


if __name__ == "__main__":
    unittest.main()
