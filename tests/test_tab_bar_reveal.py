"""悬浮标签栏的出现规则与底部留白。

2026-12-02 用户看过四个方案的效果图后选定方案 B「整条滑出」：面板刚打开、页面在顶部时底栏整条藏起，
往下滚到能滚距离的 45% 整条滑上来完整展开，滚回去滑下去；只跟滚动走，不靠闲置计时自己收。
另外装机实测：滚动区只在 SwiftUI 刷新时找一次会漏接，往回滚、滚到底的规则都没生效，
探针必须像 SkinSceneAnchor 一样在进窗口、每次布局时上报，并按滚动位置（不是只按滚轮）判断。
"""
import re
import unittest

from _swift_harness import CORE_SRC, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class TabBarRevealTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_reveal_rules(self):
        result = run_swift_check([CORE_SRC / "TabBarRevealLogic.swift", SWIFT_TESTS_DIR / "TabBarRevealCheck.swift"])
        self.assertIn("tab bar reveal checks passed", result.stdout)

    def test_bar_uses_shared_metrics_and_hides_at_top(self):
        text = (SRC / "FloatingTabBar.swift").read_text(encoding="utf-8")
        self.assertIn("static let contentInset = CGFloat(TabBarReveal.contentInset)", text,
                      "底部留白必须取 TabBarReveal.contentInset（有单测守着），不要在视图里另写数字")
        self.assertIn("static let hiddenOffset = CGFloat(TabBarReveal.hiddenOffset)", text)
        self.assertIn("static let margin = CGFloat(TabBarReveal.bottomMargin)", text)
        self.assertIn(".animation(model.animation, value: model.presence)", text, "藏起 / 显示要驱动动画")
        self.assertIn(".offset(y: hidden && !Motion.reduced ? Self.hiddenOffset : 0)", text, "藏起来是整条往下滑出（方案 B）")
        self.assertIn(".opacity(hidden && Motion.reduced ? 0 : 1)", text, "减弱动态效果时只淡出、不滑")
        self.assertIn(".allowsHitTesting(!hidden)", text, "藏起来的底栏不能挡点击")
        self.assertNotIn("matchedGeometryEffect", text, "方案 B 不再有圆钮变形")
        model = text[text.index("final class TabBarFoldModel"):text.index("struct TabBarScrollProbe")]
        self.assertNotIn("idleDelay", model, "只跟着滚动走，不能再靠闲置计时自己收（苹果做法）")
        # 装机实测：点「统计」等标签换页后，新页面在顶部，底栏一点完就藏掉。点过标签栏后要留着。
        self.assertIn("peeking: peeking || pinned", model, "点过标签栏后底栏要留着不藏")
        interacted = model[model.index("func interacted()"):model.index("private func zoneHover")]
        self.assertIn("pinned = true", interacted)
        self.assertNotIn("scheduleLeave", interacted, "换页后的「不藏」不能随鼠标移开撤掉")
        # 场景清单 docs/floating-tabbar-scenarios.md 第 11、12 条：只有用户自己滚回顶部才藏。
        self.assertIn("allowHide: CACurrentMediaTime() - lastWheel < Self.userScrollWindow", model,
                      "程序滚动（切「热点 / 日报」回顶等）不能收走底栏")
        self.assertIn("DispatchQueue.main.async { self?.contentResized() }", model,
                      "内容变高变矮只许让底栏出来，不能收走")
        self.assertIn("if top, !allowHide, presence == .expanded { return }", model)
        core = (CORE_SRC / "TabBarRevealLogic.swift").read_text(encoding="utf-8")
        self.assertIn("public static let revealRatio: Double = 0.45", core, "出现线是能滚距离的 45%（用户定的）")
        panel = (SRC / "PanelView.swift").read_text(encoding="utf-8")
        self.assertIn("usesFloatingTabBar ? FloatingTabBar.contentInset : 0", panel,
                      "滚到底时胶囊一定出来，底部要按整条胶囊留空")
        self.assertRegex(panel, r"floatingTabBar\.frame\(width: geo\.size\.width, height: geo\.size\.height, alignment: \.bottom\)\s*(//[^\n]*\s*)*\.clipped\(\)",
                         "滑出去的底栏要裁掉，不能画到面板外")

    def test_probe_reports_on_window_and_layout(self):
        text = (SRC / "FloatingTabBar.swift").read_text(encoding="utf-8")
        probe = text[text.index("struct TabBarScrollProbe"):text.index("/// 悬浮标签栏本体")]
        for hook in ("override func viewDidMoveToWindow()", "override func layout()"):
            self.assertIn(hook, probe, f"滚动区探针要在 {hook} 里上报，只在 updateNSView 里找一次会漏接")
        self.assertNotIn("DispatchQueue.main.async", probe, "探针不要靠下一轮异步找滚动区")
        self.assertIn("NSView.boundsDidChangeNotification", text, "要按滚动位置判断顶部，不能只看滚轮")

    def test_slide_animation_is_smooth_spring(self):
        """方案 B 只有一条动画：整条上下滑，用不回弹的弹簧（等同 SwiftUI smooth 预设），能被中途打断。"""
        motion = (SRC / "Motion.swift").read_text(encoding="utf-8")
        m = re.search(r"static var tabBarSlide: Animation \{([^\n]*)\}", motion)
        self.assertIsNotNone(m, "Motion.tabBarSlide 不见了")
        m = re.fullmatch(r"\s*reduced \? fade : \.spring\(response: ([0-9.]+), dampingFraction: ([0-9.]+)\)\s*", m.group(1))
        self.assertIsNotNone(m, "Motion.tabBarSlide 只能是一条弹簧（减弱动态效果时淡入淡出）")
        self.assertTrue(0.35 <= float(m.group(1)) <= 0.5, "滑动弹簧响应 0.35～0.5 秒")
        self.assertEqual(float(m.group(2)), 1.0, "滑出 / 滑下不回弹")
        for old in ("tabBarExpand", "tabBarFold", "tabBarAppear", "tabBarHide", "tabBarContent"):
            self.assertNotIn(f"static var {old}:", motion, f"旧的圆钮动画 {old} 应已删掉")
        bar = (SRC / "FloatingTabBar.swift").read_text(encoding="utf-8")
        m = re.search(r"static let leaveDelay: TimeInterval = ([0-9.]+)", bar)
        self.assertIsNotNone(m, "找不到 TabBarFoldModel.leaveDelay")
        self.assertLessEqual(float(m.group(1)), 0.5, "鼠标离开后最多等 0.5 秒就藏回去")

    def test_hover_zone_uses_global_mouse_monitor(self):
        """macOS 26/27 菜单栏面板收不到 NSTrackingArea：装机实测鼠标一下子移到底部正中唤不出底栏，
        点击穿到后面的工具行。热区必须像悬停卡片一样用全局 + 本地 mouseMoved 监视，不能靠 SwiftUI 悬停。"""
        bar = (SRC / "FloatingTabBar.swift").read_text(encoding="utf-8")
        model = bar[bar.index("final class TabBarFoldModel"):bar.index("struct TabBarScrollProbe")]
        self.assertIn("addGlobalMonitorForEvents(matching: .mouseMoved", model)
        self.assertIn("addLocalMonitorForEvents(matching: .mouseMoved", model)
        self.assertNotIn("barHover", bar, "展开 / 收起不能再靠 onHover 进出（离开事件会丢，底栏卡住不收）")
        panel = (SRC / "PanelView.swift").read_text(encoding="utf-8")
        self.assertNotIn("tabZoneHover", panel, "热区不能再用 onContinuousHover 判断")

    def test_dark_bar_has_backing_in_every_frame(self):
        """装机逐帧实测：深色底栏垫系统毛玻璃时，毛玻璃跟不上胶囊变形，展开前几帧图标直接压在页面字上。"""
        bar = (SRC / "FloatingTabBar.swift").read_text(encoding="utf-8")
        self.assertNotRegex(bar, r"\.(ultraThin|thin|regular|thick|ultraThick)Material",
                            "悬浮底栏不能用系统毛玻璃（变形动画里会掉帧没底色），深色底用 Theme.floatingBarFillDark")
        self.assertIn("surface: { FloatingTrackBacking() }", bar,
                      "胶囊里的格子要自带同色底，和格子一起淡入淡出，任何一帧格子底下都有底色")
        theme = (SRC / "Theme.swift").read_text(encoding="utf-8")
        m = re.search(r"static let floatingBarFillDark = (.+)", theme)
        self.assertIsNotNone(m, "找不到 Theme.floatingBarFillDark")
        self.assertNotIn(".opacity(", m.group(1), "深色底栏底色要完全不透明：「更多」菜单只有一层底，半透明时底下的字会透出来")

    def test_panel_returns_to_top_after_close(self):
        """装机实测：面板视图关上后一直留着，下次打开停在上次滚到的地方，看着像一打开就在底部，
        「在顶部先藏起底栏」也就失效。关上后必须滚回页面顶部。"""
        panel = (SRC / "PanelView.swift").read_text(encoding="utf-8")
        m = re.search(r"\.onChange\(of: store\.popoverVisible\) \{ visible in\s*guard !visible, usesFloatingTabBar else \{ return \}(.*?)\n                \}",
                      panel, re.S)
        self.assertIsNotNone(m, "页面滚动区要在面板关上（popoverVisible 变 false）时处理滚回顶部")
        self.assertIn("proxy.scrollTo(Self.pageTopID, anchor: .top)", m.group(1))


if __name__ == "__main__":
    unittest.main()
