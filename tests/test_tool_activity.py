import unittest

from _swift_harness import ROOT, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class ToolActivityTests(unittest.TestCase):
    """菜单栏动态显示里「判断正在用哪个工具」的纯逻辑。"""

    @skip_unless_macos_swift()
    def test_activity_tracking_log_classification_and_window_choice(self):
        result = run_swift_check(
            [
                SRC / "ToolActivity.swift",
                SWIFT_TESTS_DIR / "ToolActivityCheck.swift",
            ]
        )
        self.assertIn("tool activity checks passed", result.stdout)

    def test_session_log_roots_match_the_collector(self):
        """各工具的会话目录要和采集器认的一致，否则「在用」永远认不出来。"""
        tools = ROOT / "collector" / "tools"
        claude, codex, grok, workbuddy, doubao = (
            (tools / f"{name}.py").read_text() for name in ("claude", "codex", "grok", "workbuddy", "doubaowork"))
        activity = (ROOT / "Tokei/Sources/Tokei/ToolActivity.swift").read_text()
        self.assertIn('os.path.join(paths.home(), ".claude", "projects")', claude)
        self.assertIn('os.path.join(home, ".codex", "sessions")', codex)
        self.assertIn('"GROK_HOME"', grok)
        self.assertIn('"sessions"', grok)
        kimi = (tools / "kimicode.py").read_text()
        for needle in ('"TOKEI_KIMI_DIR"', '".kimi-code"', '".kimi"'):
            self.assertIn(needle, kimi)
        for needle in ('"/.claude/projects"', '"/.codex/sessions"', '"GROK_HOME"',
                       '"/.kimi-code/sessions"', '"/.kimi/sessions"', '"TOKEI_KIMI_DIR"',
                       '"/.workbuddy/projects"', '"/.workbuddy-ai/projects"'):
            self.assertIn(needle, activity)
        # WorkBuddy 的目录采集器也读同一个
        for needle in ('os.path.join(home, ".workbuddy", "projects")',
                       'os.path.join(home, ".workbuddy-ai", "projects")'):
            self.assertIn(needle, workbuddy)
        # 豆包工作：采集器按 `Profile *` 找数据库，监听也要认（数据在 `Profile 1/`，`Default/` 自 9 月起不再写入）
        self.assertIn('glob.glob(os.path.join(root, "Profile *"))', doubao)
        self.assertIn('hasPrefix("Profile ")', activity)
        self.assertIn('"/IndexedDB"', activity)

    def test_tools_are_a_registry_not_scattered_switches(self):
        """接新应用只改登记表：监听、绘制、设置里的胶囊都从 ActivityTool.all 生成，不再逐个工具写 switch。"""
        activity = (ROOT / "Tokei/Sources/Tokei/ToolActivity.swift").read_text()
        self.assertIn("static let all: [ActivityTool] = [", activity)
        self.assertIn("ActivityTool.all.flatMap", activity, "监听目录从登记表来")
        dyn = (ROOT / "Tokei/Sources/Tokei/ToolIcons.swift").read_text() + "\n" + (ROOT / "Tokei/Sources/Tokei/MenuBarDynamic.swift").read_text()
        self.assertIn("switch tool.icon", dyn, "绘制按登记项的 icon 类型走")
        self.assertNotIn("case .claude:", dyn)
        panel = "\n".join(p.read_text(encoding="utf-8") for p in sorted((ROOT / "Tokei/Sources/Tokei").glob("PanelView*.swift")))
        # 2026-11-26 起表按工具分组：每个登记项一组（ActivityTool.all.map），组里是它的额度窗口。
        self.assertIn("ActivityTool.all.map", panel, "设置里「哪些窗口参与」那张表的工具行从登记表生成")
        self.assertIn("dynamicToolBinding(", panel, "表里「用它时换图标」列绑定的还是原来的参与开关")
        self.assertNotIn("dynamicClaude", panel)
        # 登记项引用的图标文件都要存在
        icons = ROOT / "Tokei/Sources/Tokei/Resources/icons"
        for name in ("claude-color", "codex-color", "grok", "kimi-dot", "kimi-mark", "workbuddy"):
            self.assertTrue((icons / f"{name}.png").exists(), name)

    def test_dynamic_status_is_wired_into_the_app_and_stays_cheap_when_idle(self):
        app = (ROOT / "Tokei/Sources/Tokei/AppDelegate.swift").read_text() + "\n" + (ROOT / "Tokei/Sources/Tokei/AppStore.swift").read_text()
        # 动态分支在前，空闲时走同一套图标环的静音版
        self.assertIn("dynamicStatusResult()", app)
        self.assertIn("MenuBarIdle.presentation(plan:", app)
        self.assertNotIn("MenuBarTitleRenderer", app)
        # 兜底信号来自本机数据，不是合并后的多设备数据
        self.assertIn("onLocalUsageObserved?(local)", app)
        self.assertIn("observeToolTotals(", app)
        # 空闲时不留周期性开销：只有一个「到点重画」的一次性定时器，没有任何动画
        self.assertIn("activityExpiryTimer?.invalidate()", app)
        self.assertNotIn("breathTimer", app)
        self.assertNotIn("breathPhase", app)
        # 显示哪个工具走带粘滞的 ordered()，不是「最近优先」
        self.assertIn("activityTracker.ordered(", app)
        dynamic = (ROOT / "Tokei/Sources/Tokei/MenuBarDynamic.swift").read_text()
        self.assertNotIn("breath", dynamic)

    def test_first_frame_is_the_new_style_not_the_old_one(self):
        """首次启动先出现旧样式「T …」：第一帧画在读缓存之前、活动记录又是空的。"""
        app = (ROOT / "Tokei/Sources/Tokei/AppDelegate.swift").read_text() + "\n" + (ROOT / "Tokei/Sources/Tokei/AppStore.swift").read_text()
        launch = app[app.index("func applicationDidFinishLaunching"):]
        # 先读缓存，再画第一帧
        self.assertLess(launch.index("store.primeCachedUsage()"), launch.index("updateStatusTitle()"))
        # 用各工具会话日志的最后修改时间恢复「刚刚在用谁」，放后台线程，不卡启动
        self.assertIn("seedToolActivityFromLogs()", app)
        self.assertIn("ActivityLogLocations.latestModifications(", app)
        seed = app[app.index("private func seedToolActivityFromLogs"):]
        seed = seed[:seed.index("private func refreshToolActivityWatcher")]
        self.assertIn("DispatchQueue.global", seed)
        self.assertIn("activityTracker.note(", seed)

    def test_dial_follows_the_tool_in_use_when_the_panel_opens(self):
        """打开面板时表盘先停在正在用的工具上：不受菜单栏「参与的工具」限制，不写回手动选的偏好，额度提醒跳转优先。"""
        app = (ROOT / "Tokei/Sources/Tokei/AppDelegate.swift").read_text() + "\n" + (ROOT / "Tokei/Sources/Tokei/AppStore.swift").read_text()
        show = app[app.index("private func showPanel(anchorButton"):]
        show = show[:show.index("panelController.show(")]
        self.assertIn("store.dialAutoCandidates = activityTracker.dialCandidates(", show, "候选要在面板显示之前算好")
        handle = app[app.index("private func handleToolActivity"):]
        handle = handle[:handle.index("guard (settings.enabled")]
        self.assertIn("activityTracker.note(event.tool", handle, "所有工具的活动都要记，不能先被菜单栏设置挡掉")
        self.assertIn("activityWatcher.refresh(tools: Set(ActivityTool.all))", app)
        panel = (ROOT / "Tokei/Sources/Tokei/PanelView.swift").read_text()
        self.assertIn("ActivityDialChoice.pick(candidates: dialAuto", panel)
        self.assertIn("set: { dialToolID = $0; dialAuto = [] }", panel, "手动切换后不再自动")
        self.assertNotIn("dialToolID = store.dialAutoCandidates", panel, "自动选择不写回偏好")

    def test_the_old_icon_styles_are_gone(self):
        """旧的 7 种图标样式（经典白/彩色/刻度/圆点/数字/星轨/椰影）整体删除，只剩一套图标环。"""
        sources = "".join(p.read_text() for p in (ROOT / "Tokei/Sources/Tokei").glob("*.swift"))
        for gone in ("MenuBarStyle", "MenuBarArtwork", "MenuBarTitleRenderer", "menuBarStyle",
                     "starTrail", "palm("):
            self.assertNotIn(gone, sources, f"{gone} 应该已删除")
        self.assertFalse((ROOT / "Tokei/Sources/Tokei/MenuBarStyle.swift").exists())
        panel = "\n".join(p.read_text(encoding="utf-8") for p in sorted((ROOT / "Tokei/Sources/Tokei").glob("PanelView*.swift")))
        self.assertNotIn('L("样式")', panel)
        # 「信息」「额度来源」保留：它们决定空闲时显示几个环、哪些窗口
        self.assertIn("MenuBarDensity.allCases", panel)
        self.assertIn("MenuBarQuotaSource.allCases", panel)
        # 空闲环 = 动态显示的环 + 静音参数，一套绘制代码
        dynamic = (ROOT / "Tokei/Sources/Tokei/MenuBarDynamic.swift").read_text()
        self.assertIn("muted: Bool = false", dynamic)
        idle = (ROOT / "Tokei/Sources/Tokei/MenuBarIdle.swift").read_text()
        self.assertIn("MenuBarDynamic.ringImage(", idle)
        self.assertIn("muted: true", idle)

    def test_hover_card_replaces_the_flickering_system_tooltip(self):
        """系统提示每次重设内容都会重新计时，所以不能周期性地设置；卡片确认能收到悬停事件后才撤掉它。"""
        app = (ROOT / "Tokei/Sources/Tokei/AppDelegate.swift").read_text() + "\n" + (ROOT / "Tokei/Sources/Tokei/AppStore.swift").read_text()
        card = (ROOT / "Tokei/Sources/Tokei/StatusHoverCard.swift").read_text()
        self.assertIn("hoverCard.update(hover)", app)
        self.assertIn("b.toolTip != hover.plainText", app, "只在内容变了才设置系统提示")
        self.assertIn("hoverCard.hide()", app, "点击菜单栏项时卡片要先收起")
        self.assertIn("hasReceivedHover", card)
        # 卡片的大小由内容量出来：关掉 sizingOptions 会让 fittingSize 变成 0（曾经的坑）
        self.assertNotIn("host.sizingOptions = []", card)
        self.assertIn("ignoresMouseEvents = false", card, "卡片要吃掉点击，不能让点击落到后面别的应用上")
        self.assertNotIn("ignoresMouseEvents = true", card)
        # macOS 26/27 的菜单栏项窗口收不到 NSTrackingArea / toolTip 事件，只有全局鼠标移动监视能用（真机实测）
        self.assertIn("addGlobalMonitorForEvents(matching: .mouseMoved)", card)
        self.assertNotIn("NSTrackingArea(", card)
        self.assertIn("removeMonitor", card, "销毁时撤掉监视")

    def test_refresh_button_only_spins_for_a_manual_click(self):
        panel = "\n".join(p.read_text(encoding="utf-8") for p in sorted((ROOT / "Tokei/Sources/Tokei").glob("PanelView*.swift")))
        design = (ROOT / "Tokei/Sources/Tokei/Design.swift").read_text()
        self.assertIn("spinning: refreshSpin", panel)
        self.assertNotIn("store.isRefreshing && store.popoverVisible", panel, "自动刷新不再触发转动")
        # 只转图标本身，不转整个按钮（悬停底色不能跟着歪）；24fps 上限与骨架屏一致
        self.assertIn("TimelineView", design)
        self.assertIn("TimelineView(.animation", design)
        self.assertIn("minimumInterval: 1.0 / 24", design)
        block = panel[panel.index("private struct RefreshToolbarButton"):]
        block = block[:block.index("struct CycleSpendRow")]
        self.assertNotIn("repeatForever", block, "刷新按钮不用状态动画（它曾经停不下来）")

    def test_icons_are_bundled_with_their_license(self):
        icons = ROOT / "Tokei/Sources/Tokei/Resources/icons"
        for name in ("claude-color", "codex-color", "kimi-dot", "kimi-mark", "grok"):
            self.assertTrue((icons / f"{name}.png").is_file(), name)
        self.assertIn("MIT", (icons / "LICENSE.txt").read_text())
        package = (ROOT / "Tokei/package.sh").read_text()
        self.assertIn("Resources/icons", package)


if __name__ == "__main__":
    unittest.main()
