"""悬浮标签栏的出现规则与底部留白（2026-12-02 装机后用户指出两处）。

1. 圆钮是悬浮的，页面底部却按展开胶囊留了 76pt 空白，滚到底时圆钮单独占一大条。
2. 面板一打开在顶部时圆钮就压在内容上；应先不出现，往下滚到一定位置再弹出来。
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
                      "底部留白必须取 TabBarReveal.contentInset（有单测守着上限），不要在视图里另写数字")
        self.assertIn("static let foldedSize = CGFloat(TabBarReveal.foldedSize)", text)
        self.assertIn("static let margin = CGFloat(TabBarReveal.bottomMargin)", text)
        self.assertIn(".animation(model.animation, value: model.presence)", text,
                      "藏起来 / 圆钮 / 展开三种样子要一起驱动动画")
        self.assertRegex(text, r"\.opacity\(hidden \? 0 : 1\)", "页面在顶部时折叠圆钮要淡出")
        self.assertIn(".allowsHitTesting(!hidden)", text, "藏起来的圆钮不能挡点击")
        self.assertIn("model.presence == .hidden && !foldedBadged", text, "有新版本橙点时圆钮在顶部也不藏，不丢提示")
        panel = (SRC / "PanelView.swift").read_text(encoding="utf-8")
        self.assertIn("tabBarAutoFold ? FloatingTabBar.contentInset : FloatingTabBar.expandedContentInset", panel,
                      "关掉自动折叠时胶囊常驻展开，底部要按胶囊留空")

    def test_probe_reports_on_window_and_layout(self):
        text = (SRC / "FloatingTabBar.swift").read_text(encoding="utf-8")
        probe = text[text.index("struct TabBarScrollProbe"):text.index("/// 悬浮标签栏本体")]
        for hook in ("override func viewDidMoveToWindow()", "override func layout()"):
            self.assertIn(hook, probe, f"滚动区探针要在 {hook} 里上报，只在 updateNSView 里找一次会漏接")
        self.assertNotIn("DispatchQueue.main.async", probe, "探针不要靠下一轮异步找滚动区")
        self.assertIn("NSView.boundsDidChangeNotification", text, "要按滚动位置判断顶部，不能只看滚轮")

    def test_animations_snappy_but_smooth(self):
        """2026-12-02 用户装机后先嫌展开、折叠「有点慢，不够干脆」，改快后又嫌「太生硬」：
        外框动画一律用弹簧（不许用戛然而止的定时曲线），响应时间夹在 0.25～0.36 秒之间。"""
        motion = (SRC / "Motion.swift").read_text(encoding="utf-8")

        def line(name: str) -> str:
            m = re.search(rf"static var {name}: Animation \{{([^\n]*)\}}", motion)
            self.assertIsNotNone(m, f"Motion.{name} 不见了")
            return m.group(1)

        for name in ("tabBarExpand", "tabBarFold", "tabBarAppear", "tabBarHide"):
            m = re.fullmatch(r"\s*reduced \? fade : \.spring\(response: ([0-9.]+), dampingFraction: ([0-9.]+)\)\s*", line(name))
            self.assertIsNotNone(m, f"Motion.{name} 只能是一条弹簧（不许定时曲线，也不许再挂 delay / speed）")
            response, damping = float(m.group(1)), float(m.group(2))
            self.assertLessEqual(response, 0.36, f"Motion.{name} 弹簧响应不能超过 0.36 秒（会拖沓）")
            self.assertGreaterEqual(response, 0.25, f"Motion.{name} 弹簧响应不能低于 0.25 秒（会生硬）")
            self.assertGreaterEqual(damping, 0.78, f"Motion.{name} 回弹不能太大（阻尼不低于 0.78）")
        m = re.fullmatch(r"\s*reduced \? fade : \.easeOut\(duration: ([0-9.]+)\)\.delay\(([0-9.]+)\)\s*", line("tabBarContent"))
        self.assertIsNotNone(m, "Motion.tabBarContent 要是 easeOut(duration:).delay()，不再挂别的")
        self.assertTrue(0.15 <= float(m.group(1)) <= 0.25, "格子淡入 0.15～0.25 秒，和外框变形重叠")
        self.assertLessEqual(float(m.group(2)), 0.08, "格子淡入最多晚 0.08 秒，不然和外框脱节")
        bar = (SRC / "FloatingTabBar.swift").read_text(encoding="utf-8")
        m = re.search(r"static let leaveDelay: TimeInterval = ([0-9.]+)", bar)
        self.assertIsNotNone(m, "找不到 TabBarFoldModel.leaveDelay")
        self.assertLessEqual(float(m.group(1)), 0.5, "鼠标离开后最多等 0.5 秒就收起")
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
