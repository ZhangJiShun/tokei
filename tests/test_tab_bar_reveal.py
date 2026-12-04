"""悬浮标签栏的出现规则与底部留白。

2026-12-02 用户看过四个方案的效果图后选定方案 B「整条滑出」：面板刚打开、页面在顶部时底栏整条藏起，
往下滚到能滚距离的 45% 整条滑上来完整展开，滚回去滑下去；只跟滚动走，不靠闲置计时自己收。
2026-12-03 用户嫌滚过线整条弹开怪，看效果图做了方案 A「圆钮」：滚过线只浮出一颗收起的圆钮，鼠标移上去才展开；
同一天又要求把 B 留着，在设置「标签栏动画」里二选一，最后选定整条滑出为默认；并把「出现线」换成跟滚动方向：
往下滚出现、往上滚藏起（同一方向连续 16pt 才算）。12-02 修好的动画细节两种都要继承。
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
        self.assertIn("static func contentInset(_ mode: TabBarReveal.Mode) -> CGFloat { CGFloat(TabBarReveal.contentInset(mode)) }", text,
                      "底部留白必须取 TabBarReveal.contentInset（有单测守着），不要在视图里另写数字")
        self.assertIn("static func hiddenOffset(_ mode: TabBarReveal.Mode) -> CGFloat { CGFloat(TabBarReveal.hiddenOffset(mode)) }", text)
        self.assertIn("static let margin = CGFloat(TabBarReveal.bottomMargin)", text)
        self.assertIn(".animation(model.animation, value: model.presence)", text, "藏起 / 显示要驱动动画")
        self.assertIn(".offset(y: hidden && !Motion.reduced ? Self.hiddenOffset(model.mode) : 0)", text, "藏起来是往下沉出面板底边")
        self.assertIn(".opacity(hidden ? 0 : 1)", text, "藏起时一起淡出（减弱动态效果时只淡出、不滑）")
        self.assertIn(".allowsHitTesting(!hidden)", text, "藏起来的底栏不能挡点击")
        self.assertNotIn("matchedGeometryEffect", text,
                         "圆钮 ↔ 展开是同一组视图改尺寸位置，不能两个视图互相顶替（12-02 下午那版图标叠两份、格子露在玻璃外）")
        model = text[text.index("final class TabBarFoldModel"):text.index("struct TabBarScrollProbe")]
        self.assertNotIn("idleDelay", model, "只跟着滚动走，不能再靠闲置计时自己收（苹果做法）")
        # 12/2 装机实测：点「统计」等标签换页后，底栏在鼠标底下立刻藏掉，像点完就消失；
        # 12/3 用户又定：切到模块页后不要一直显示，在顶部就藏、往下滚再出来。
        # 所以换页按「唤出」处理：鼠标还在底栏上就留着，离开底栏 0.5 秒后在顶部就滑下去。
        self.assertNotIn("pinned", model, "换页后不能一直留着底栏（12/3 用户定）")
        interacted = model[model.index("func interacted()"):model.index("private func zoneHover")]
        self.assertIn("holdUntilPointerLeaves()", interacted)
        self.assertIn("openedAt = CACurrentMediaTime()", interacted, "新页面数据晚到、页变长时也要能藏")
        hold = model[model.index("private func holdUntilPointerLeaves()"):model.index("private func zoneHover")]
        self.assertIn("peeking = true", hold, "换页时不能在鼠标底下立刻藏掉")
        self.assertIn("scheduleLeave()", hold, "鼠标离开底栏后要按位置藏回去")
        leave = model[model.index("private func scheduleLeave()"):model.index("private func scrollChanged()")]
        self.assertIn("guard peeking || deferredHide, !hovering", leave, "鼠标还停在底栏上不藏")
        # 场景清单 docs/floating-tabbar-scenarios.md 第 11 条：只认用户自己滚的方向，程序滚动只记位置。
        scroll = model[model.index("private func scrollChanged()"):model.index("private func contentResized()")]
        self.assertIn("guard now - lastWheel < Self.userScrollWindow else {\n            direction.reset(", scroll,
                      "程序滚动（切「热点 / 日报」回顶等）不算方向、不改显示")
        self.assertIn("direction.feed(", scroll)
        self.assertIn("apply(hidden: !show, animated: true)", scroll, "往下滚出现、往上滚藏起")
        # 第 12 条：内容变高变矮只在刚打开 / 刚换页 1 秒内按「在顶部就藏」重算，其余时候不收走底栏。
        self.assertIn("DispatchQueue.main.async { self?.contentResized() }", model)
        resized = model[model.index("private func contentResized()"):model.index("private func after(")]
        self.assertIn("CACurrentMediaTime() - openedAt < Self.openSettleWindow, restHidden() {\n            apply(hidden: true", resized,
                      "刚打开 / 刚换页 1 秒内只许藏、不许露：不在顶部时归滚动方向管（12-03 第二轮审查）")
        self.assertNotIn("apply(hidden: restHidden()", resized, "数据晚到不能把刚往上滚藏起的底栏又露出来")
        # 第 14 条：要藏时鼠标还停在底栏上 / 菜单开着 / 正在拖：记下来等结束再藏，不撑开圆钮、不在鼠标底下藏掉。
        apply = model[model.index("private func apply(hidden: Bool, animated: Bool)"):model.index("private func pointerChanged()")]
        self.assertIn("if hidden, !scrollHidden, hovering || menuOpen || dragging {\n            deferredHide = true", apply)
        # 触控板滚动时光标不动、底栏浮到光标下：要藏时按光标此刻位置再看一眼，只记「在上面」不排展开。
        self.assertIn("if hidden, !scrollHidden, !overZone, pointerInZoneNow() {", apply,
                      "任何时候都不在鼠标底下把底栏藏掉（光标停着不动时热区是旧的）")
        self.assertLess(apply.index("pointerInZoneNow()"), apply.index("deferredHide = true"))
        settle = model[model.index("private func settle()"):model.index("private func holdUntilPointerLeaves()")]
        self.assertIn("scrollHidden || deferredHide || restHidden()", settle, "鼠标移开后要把等着的藏起补上")
        self.assertIn("if !hidden { deferredHide = false }", apply, "又往下滚了就取消等着的藏起")
        core = (CORE_SRC / "TabBarRevealLogic.swift").read_text(encoding="utf-8")
        self.assertIn("public static let directionThreshold: Double = 16", core, "同一方向连续滚够 16pt 才算（用户选的「适中」）")
        for gone in ("revealRatio", "isNearTop", "maxRevealOffset"):
            self.assertNotIn(gone, core + model, f"出现线规则 {gone} 已换成跟滚动方向（12/3 用户定）")
        panel = (SRC / "PanelView.swift").read_text(encoding="utf-8")
        self.assertIn("usesFloatingTabBar ? FloatingTabBar.contentInset(tabBarMode) : 0", panel,
                      "底部留白按设置里选的动画留：圆钮放得下圆钮，整条滑出放得下整条胶囊")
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
        """方案 B：整条上下滑 + 淡入淡出，用不回弹的弹簧（等同 SwiftUI smooth 预设），能被中途打断；退场比进场快一点。"""
        motion = (SRC / "Motion.swift").read_text(encoding="utf-8")

        def spring(name):
            m = re.search(rf"static var {name}: Animation \{{([^\n]*)\}}", motion)
            self.assertIsNotNone(m, f"Motion.{name} 不见了")
            m = re.fullmatch(r"\s*reduced \? fade : \.spring\(response: ([0-9.]+), dampingFraction: ([0-9.]+)\)\s*", m.group(1))
            self.assertIsNotNone(m, f"Motion.{name} 只能是一条弹簧（减弱动态效果时淡入淡出）")
            self.assertEqual(float(m.group(2)), 1.0, f"Motion.{name} 不回弹")
            return float(m.group(1))

        show, hide = spring("tabBarSlide"), spring("tabBarSlideOut")
        self.assertTrue(0.35 <= show <= 0.5, "滑上来 0.35～0.5 秒")
        self.assertTrue(0.28 <= hide < show, "滑下去比滑上来快一点，但不能快到像闪掉")
        for old in ("tabBarExpand", "tabBarFold", "tabBarAppear", "tabBarHide"):
            self.assertNotIn(f"static var {old}:", motion, f"12-02 下午那版的圆钮动画 {old} 应已删掉")
        bar = (SRC / "FloatingTabBar.swift").read_text(encoding="utf-8")
        self.assertRegex(bar, r"\.compositingGroup\(\)\s*\.offset\(y: hidden && !Motion\.reduced \? Self\.hiddenOffset\(model\.mode\) : 0\)\s*\.opacity\(hidden \? 0 : 1\)",
                         "整组先拍成一层再沉下去、再淡出，不然淡出途中各部分叠出重影")
        m = re.search(r"static let leaveDelay: TimeInterval = ([0-9.]+)", bar)
        self.assertIsNotNone(m, "找不到 TabBarFoldModel.leaveDelay")
        self.assertLessEqual(float(m.group(1)), 0.5, "鼠标离开后最多等 0.5 秒就藏回去")

    def test_smooth_page_switch_and_no_panel_rerender(self):
        """装机实测：从「更多」菜单点页面像卡了一下；滑出 / 滑下时整个面板跟着重算。"""
        bar = (SRC / "FloatingTabBar.swift").read_text(encoding="utf-8")
        menu = bar[bar.index("private var moreMenu"):bar.index("/// 当前页那一格的图标中心")]
        # 2026-12-03 改顺序：先换页（新页在后面悄悄搭好，菜单不动），搭好、提交完菜单收起和新页淡入一起开始。
        # 原来先收菜单、下一轮再搭页，菜单收到一半被搭页冻住。
        self.assertNotIn("DispatchQueue.main.async", menu, "菜单不再先收起、下一轮才换页")
        self.assertLess(menu.index("onSelect(tab.id)"), menu.index("Motion.afterCommit { menuOpen = false }"),
                        "先换页，提交完再收菜单")
        panel = (SRC / "PanelView.swift").read_text(encoding="utf-8")
        self.assertIn("@State var tabFold = TabBarFoldModel()", panel,
                      "面板只持有底栏规则、不订阅，不然每次滑出 / 滑下整个面板都要重算")

    def test_orb_morph_keeps_icon_and_label_together(self):
        """12-03 方案 A 圆钮：效果图评论「图标明显滞后于文字」。收起 ↔ 展开时整排格子跟玻璃同一条弹簧平移，
        当前页图标不单独飞；别的格子、页名、选中块另走一次短的淡入淡出，不能把形变的弹簧换掉。"""
        bar = (SRC / "FloatingTabBar.swift").read_text(encoding="utf-8")
        view = bar[bar.index("struct FloatingTabBar: View"):bar.index("/// 当前页那一格的图标中心")]
        self.assertIn("withAnimation(Motion.tabBarContent(show: show)) { contentShown = show }", view,
                      "内容淡入淡出单独一次事务")
        self.assertNotRegex(view, r"\.animation\([^)]*,\s*value:\s*contentShown\)",
                            "不能用 .animation(value: contentShown)：会把同一帧里的平移也换成淡入淡出的节奏")
        self.assertIn("@State private var contentShown", view)
        self.assertIn(".offset(shift)", view, "收起时整排平移，当前页图标对准圆心")
        self.assertIn("FloatingIconCenterKey", bar, "当前页图标位置按排版量，不按动画中的样子量")
        motion = (SRC / "Motion.swift").read_text(encoding="utf-8")
        m = re.search(r"static func tabBarContent\(show: Bool\) -> Animation \{\s*reduced \? fade : \(show \? \.easeOut\(duration: ([0-9.]+)\)\.delay\(([0-9.]+)\) : \.easeOut\(duration: ([0-9.]+)\)\)\s*\}", motion)
        self.assertIsNotNone(m, "Motion.tabBarContent(show:) 应是展开稍等再淡进、收起很快淡掉")
        show, delay, hide = map(float, m.groups())
        self.assertLess(hide, show, "收起时内容先很快淡掉")
        self.assertLessEqual(show + delay, 0.3, "展开时内容在形变走完前淡进来")

    def test_orb_never_misfires_or_folds_under_pointer(self):
        """12-03 独立审查：圆钮模式下三条会在用户眼前出错的路径。"""
        bar = (SRC / "FloatingTabBar.swift").read_text(encoding="utf-8")
        model = bar[bar.index("final class TabBarFoldModel"):bar.index("struct TabBarScrollProbe")]
        # 圆钮露着时不能永远唤不出展开（退回旧写法 presence == .hidden 就会这样）。
        changed = model[model.index("private func pointerChanged()"):model.index("private func scheduleLeave()")]
        self.assertIn("guard presence != .expanded else { return }", changed, "藏起和圆钮都要能被鼠标停留唤出展开")
        # 停 0.12 秒就展开：「移过去再点」那一下不能落到展开后正中那一格上被带去别的页。
        self.assertIn(".allowsHitTesting(compact || orbCatch)", bar, "圆钮刚展开时圆钮那块仍由圆钮接住点击")
        self.assertIn("catchOrbTaps()", bar)
        # 圆钮露着时从别处换页（统计页切「额度 / 用量」、标题栏「主页」）：0.5 秒后在顶部就藏起，不撑开。
        interacted = model[model.index("func interacted()"):model.index("private func holdUntilPointerLeaves()")]
        self.assertLess(interacted.index("openedAt = CACurrentMediaTime()"), interacted.index("switch presence"),
                        "藏起、圆钮时换页也要重新计 1 秒（新页数据晚到变长仍按在顶部就藏）")
        self.assertIn("case .collapsed: settleLater()", interacted)
        # 触控板滚动时光标不动，底栏浮到光标下：点完要按光标此刻的位置重算热区，不能 0.5 秒后在鼠标底下收起。
        for name in ("private func holdUntilPointerLeaves()", "func tapExpand("):
            body = model[model.index(name):]
            body = body[:body.index("\n    }\n")]
            self.assertIn("recheckPointer()", body, f"{name} 排「离开就收」之前要先重算鼠标在不在底栏上")
            self.assertLess(body.index("recheckPointer()"), body.index("scheduleLeave()"))

    def test_motion_choice_in_settings_keeps_slide(self):
        """12-03 用户：现在这版（整条滑出）保留下来，设置里加一个标签栏动画的选择；之后选定整条滑出为默认。"""
        bar = (SRC / "FloatingTabBar.swift").read_text(encoding="utf-8")
        self.assertIn('static let motionKey = "tabBarMotion"', bar)
        self.assertIn("private var compact: Bool { model.mode == .orb && model.presence != .expanded }", bar,
                      "整条滑出那种一直按展开排，不变圆钮")
        self.assertIn("model.mode == .slide || model.presence == .expanded", bar, "整条滑出那种格子、页名一直露着")
        panel = (SRC / "PanelView.swift").read_text(encoding="utf-8")
        self.assertIn("@AppStorage(TabBarStyle.motionKey) var tabBarMotion = TabBarReveal.Mode.slide.rawValue", panel, "默认整条滑出（12/3 用户选定）")
        self.assertIn("TabBarReveal.Mode(rawValue: tabBarMotion) ?? .slide", panel)
        self.assertIn("var mode: TabBarReveal.Mode = .slide", bar)
        self.assertIn("tabFold.mode = tabBarMode", panel)
        self.assertIn(".onChange(of: tabBarMotion) { _ in syncTabFoldSettings() }", panel, "设置里换了要马上生效")
        settings = (SRC / "PanelView+Settings.swift").read_text(encoding="utf-8")
        self.assertIn('settingsControlRow(L("标签栏动画"))', settings)
        self.assertIn("TabBarReveal.Mode.allCases", settings)
        delegate = (SRC / "AppDelegate.swift").read_text(encoding="utf-8")
        self.assertIn('ud.string(forKey: "tabBarMotion")', delegate, "换动画会改底部留白，面板尺寸缓存要跟着作废")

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
