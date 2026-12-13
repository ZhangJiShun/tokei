"""切换顺序：先把新内容搭好，再一起开始动（2026-12-03）。

用户反馈点底栏切页「卡一下」。在用户 Mac 上离屏实测：切到统计页一次占住界面线程 0.11–0.17 秒，
统计页里额度 ↔ 用量 0.07–0.12 秒，资讯切日报 0.06–0.09 秒；这期间 SwiftUI 的动画全部停住。
原来的顺序是镜片先动、下一轮再换内容，镜片刚起步就被冻在原地，换完一下子跳到半路。

用户看效果图（https://claude.ai/artifact/8eN84RzKQvhbWvQySZ1iHW）选了「改后」并要求整个面板统一：
1. 按下那一帧：新格子先变选中样式，镜片 / 高亮块不动；
2. 画出来后才换内容：整页切换时新页先在当前页后面悄悄搭好（看不见、不动画）；
3. 搭好、提交完，下一轮镜片滑过去、整条轻鼓、新页淡入同时开始。
所有横排切换条都走 `LiquidTrack`，不走它的（会换行的胶囊、经典皮肤的分段条）也用同一顺序；
整页切换的所有入口都走 `PanelView.go(to:)`。

2026-12-04 方案 4（效果图 https://claude.ai/artifact/7FSuau5xigMdfCHbGDht3m ，用户选定「常驻 + 收紧」）：
装机后用户反馈每次切换起步前「卡顿停滞」——上面那套每次都先等搭页，镜片要停 0.18 秒左右才动。现在按内容是否已经搭好分两条路：
- 已搭好（`ready`）：镜片按下当帧就起步，画出来后再换内容（只是换个显示，很轻）；
- 没搭好（第一次打开某页、某一半）：沿用上面三步。
内容一侧配合：总览、统计、资讯、账号常驻（切走只是藏起来）并在面板打开后空闲时预搭；统计页另一半也预搭。
节奏收紧：镜片弹簧 0.34/0.74、特效 0.42 秒、去掉整条鼓起、计时器跟随屏幕刷新率。
用户要求整个面板统一：这些都落在通用组件（`LiquidTrack`、`ChoiceSegmented`、`SegmentedTabs`、`KeepAliveSwitch`、`go(to:)`）里。
"""
import re
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tests") not in sys.path:
    sys.path.insert(0, str(ROOT / "tests"))

from _swift_harness import SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift

SRC = ROOT / "Tokei" / "Sources" / "Tokei"


def read(name):
    return (SRC / name).read_text(encoding="utf-8")


def panel():
    return "\n".join(p.read_text(encoding="utf-8") for p in sorted(SRC.glob("PanelView*.swift")))


def body(text, start, end):
    return text[text.index(start):text.index(end, text.index(start))]


class SwitchOrderTests(unittest.TestCase):
    def test_after_commit_runs_after_core_animation_commit(self):
        motion = read("Motion.swift")
        fn = body(motion, "static func afterCommit", "static let commitOrder")
        self.assertIn("CFRunLoopActivity.beforeWaiting", fn, "在主线程这一轮快要休眠（界面提交）时")
        self.assertIn("commitOrder + 1", fn, "排在 Core Animation 提交之后")
        self.assertIn("DispatchQueue.main.async(execute: body)", fn, "再排到下一轮执行")
        self.assertIn("CFRunLoopWakeUp", fn, "主线程可能正闲着，要叫醒它走到这一步")
        self.assertIn("static let commitOrder = 2_000_000", motion)
        # 顺序只写一处：所有切换控件都调它
        seq = body(motion, "static func switchInOrder", "\n    }\n}")
        self.assertRegex(seq, r"afterCommit \{\s*select\(\)\s*afterCommit\(settle\)")

    def test_liquid_track_moves_on_press_when_ready_else_waits(self):
        track = body(read("LiquidGlass.swift"), "struct LiquidTrack<", "private struct LiquidLensTimeline")
        choose = body(track, "private func choose(", "private func settle(")
        ready_path = body(choose, "if ready(index) {", "return\n")
        self.assertRegex(ready_path, r"leading = index\s*move\(to: CGFloat\(index\)\)\s*Motion\.switchInOrder\(select: \{ onSelect\(index\) \}",
                         "内容已搭好：按下当帧镜片起步，画出来后再换内容")
        self.assertIn("release(index)", ready_path)
        wait_path = choose[choose.index("return\n", choose.index("if ready(index) {")):]
        self.assertNotIn("move(to:", wait_path, "内容没搭好：按下时镜片不动")
        self.assertRegex(wait_path, r"pending = index[\s\S]*Motion\.switchInOrder\(select: \{ onSelect\(index\) \}[\s\S]*settle\(index\)",
                         "先高亮，画出来后换内容，提交完再滑")
        self.assertIn("serial == pressSerial", choose, "连点两格只认最后一次")
        self.assertIn("var ready: (Int) -> Bool = { _ in true }", track, "默认镜片先走：大多数切换只是换个数、换个显示")
        self.assertNotIn("DispatchQueue.main.async { onSelect", track)
        self.assertIn("(pending ?? awaiting ?? leading ?? selected)", track, "等待期间 / 镜片先走期间高亮留在新格子上")
        self.assertIn("if let leading, leading == value { return }", track, "外面跟上了镜片先走的那一格，不再滑第二次")
        self.assertIn("pending == nil && awaiting == nil", track, "等内容换好、镜片起步时才播图标动效")
        # 整页切换的第二步和 settle 在同一轮：外面一换过来镜片同一刻起步
        self.assertRegex(track, r"if let awaiting, awaiting == value \{\s*self\.awaiting = nil[\s\S]{0,120}?move\(to: CGFloat\(value\)\)",
                         "直接用传进来的 value 滑，不读回同一次更新里刚写的 @State")

    def test_callers_do_not_add_their_own_delay(self):
        """组件自己会等新格子画出来再通知；调用方再推一轮就多等一拍。"""
        bar = read("FloatingTabBar.swift")
        track = body(bar, "private var track: some View", "private func moreButton")
        self.assertIn("onSelect: { i in onSelect(mainTabs[i].id) }", track)
        self.assertNotIn("DispatchQueue.main.async", track)
        dock = body(read("OverviewComponents.swift"), "private var liquidBar: some View", "private var classicBar")
        self.assertIn("onSelect: { i in onSelect(tabs[i].id) }", dock)
        self.assertNotIn("DispatchQueue.main.async", dock)

    def test_choice_segmented_without_track_uses_same_order(self):
        seg = body(read("Design.swift"), "struct ChoiceSegmented<", "struct AccountBadge")
        press = body(seg, "private func press(", "\n    }\n}")
        self.assertNotIn("DispatchQueue.main.async", press)
        self.assertRegex(press, r"held = \(ready\?\(id\) \?\? true\) \? id : thumbAt\s*pending = id[\s\S]*Motion\.switchInOrder\(select: \{ selection = id \}",
                         "内容已搭好时高亮块当帧滑过去，没搭好留在原处 → 画出来后改选中（和 LiquidTrack 同一个入口）")
        self.assertIn("ready: { i in ready?(options[i].id) ?? true }", seg, "液态玻璃那种把 ready 交给 LiquidTrack")
        self.assertIn("value: thumbAt)", seg, "高亮块的动画跟着 thumbAt，不跟按下")

    def test_every_page_switch_goes_through_go_to(self):
        p = panel()
        go = body(p, "func go(to next: PanelMode", "/// 经典样式")
        self.assertIn("quiet.disablesAnimations = true", go, "第一步不动画")
        self.assertRegex(go, r"withTransaction\(quiet\) \{\s*prepare\(\)\s*incoming = next", "新页先在后面搭")
        self.assertRegex(go, r"Motion\.afterCommit \{[\s\S]*guard incoming == next[\s\S]*withAnimation\(Motion\.pageReveal\) \{\s*mode = next\s*incoming = nil",
                         "提交完再正式换页、淡入")
        # 入口：底栏 / 更多菜单（selectTab）、回主页、四家一览、设置跳转、额度提醒、关掉资讯、去更新
        self.assertGreaterEqual(p.count("go(to: "), 9)
        self.assertNotRegex(p, r"withAnimation\(Motion\.page\) \{\s*(prepare\(\)\s*)?mode = \.", "换页不能绕过 go(to:)")
        self.assertIn("ForEach(pageSlots, id: \\.pageKey)", p)
        container = body(p, "ForEach(pageSlots, id: \\.pageKey)", ".transition(Motion.pageTransition)")
        for needle in (".opacity(shown ? 1 : 0)", ".allowsHitTesting(shown)", ".environment(\\.tokeiPageActive, shown)"):
            self.assertIn(needle, container)
        self.assertIn("insertion: .identity", read("Motion.swift"), "新页不靠出现时的过渡淡入")

    def test_hidden_page_stays_quiet_until_shown(self):
        motion = read("Motion.swift")
        stagger = body(motion, "private struct StaggerIn", "\n}\n")
        self.assertIn(".onChange(of: pageActive) { start(active: $0) }", stagger,
                      "必须用 onChange 传入的新值启动浮现，不能丢掉新值回头读旧快照里的 self.pageActive")
        probe = body(read("FloatingTabBar.swift"), "struct TabBarScrollProbe", "/// 悬浮标签栏本体")
        self.assertIn("view.active = context.environment.tokeiPageActive", probe)
        self.assertIn("guard active,", probe, "看不见的页不把滚动区报给底栏")
        anchor = body(read("SkinScroller.swift"), "struct SkinSceneAnchor", "extension View")
        self.assertIn("view.active = context.environment.tokeiPageActive", anchor)
        self.assertIn("guard active,", anchor, "看不见的页不把滚动区报给皮肤背景")
        p = panel()
        self.assertIn("let scrollTarget = live ? resetScrollTarget : nil", p, "四家一览的滚动等新页正式换上来")
        self.assertRegex(p, r"\.task\(id: scrollTarget\) \{\s*guard let target = scrollTarget else",
                         "task 只认传进来的值：后面搭的页不能先读到目标、被取消时把它清掉")

    def test_in_page_switches_prepare_then_fade(self):
        keep = body(read("Motion.swift"), "struct KeepAliveSwitch<", "// MARK: - 卡片依次浮现")
        self.assertIn("let kept = on || id == leaving || id == preparing", keep, "新的那页先在后面排版")
        self.assertRegex(keep, r"preparing = next\s*Motion\.afterCommit \{[\s\S]*guard preparing == next[\s\S]*current = next",
                         "排好、提交完才换上来")
        self.assertIn(".environment(\\.tokeiPageActive, on && pageActive)", keep)
        news = read("NewsPageView.swift")
        self.assertIn("KeepAliveSwitch(selection: section, ids: [NewsSection.hot, NewsSection.daily]", news,
                      "热点 | 日报也是先排好再淡入，看过的留着")

    def test_daily_day_flip_prepares_then_fades(self):
        """2026-12-04 Jason 反馈日报 ‹ › 翻天很卡、文字「飘」，选效果图「方案 1 原地淡换」。"""
        news = read("NewsPageView.swift")
        go = body(news, "private func go(to date: String, latest: Bool)", "private func dayButton")
        swap = body(go, "withTransaction(quiet) {", "onScrollTop?()")
        self.assertIn("selectedDate = latest ? nil : date", swap)
        self.assertNotIn("withAnimation", go, "翻天不能把整期内容的替换包进动画：淡换交给 CrossfadeSwitch")
        self.assertIn("quiet.disablesAnimations = true", go, "换数据那一轮不做动画")
        page = body(news, "private var dailyPage: some View", "private func dailyHint")
        self.assertIn("CrossfadeSwitch(key: date, prewarm: neighborDays(of: date)", page, "翻天原地交叉淡换；前后一天先在后面搭好")
        self.assertIn("for day in neighbors { store.loadDaily(day, prefetch: true) }", news, "看着这一期时顺手拉好前后一天的数据")
        self.assertIn(".environment(\\.tokeiStaggerStill, true)", news, "资讯页卡片只淡入、不从下方浮起")
        mast = body(news, "private func masthead(", "private func go(to")
        self.assertIn("SwapIn(value: ch)", mast, "日期逐位原地淡换，不位移")
        self.assertNotIn(".offset(", mast)
        self.assertIn("CrossfadeSwitch(key: activeFilter)", news, "筛选后列表原地淡换")
        chips = body(news, "private func chips(", "private func itemList(")
        self.assertIn("FilterChipRow(", chips, "筛选胶囊走全面板共用组件")
        self.assertNotIn("withAnimation", chips, "分类筛选是行数增减，直接到位不做排版动画")
        self.assertIn("quiet.disablesAnimations = true", chips)

    def test_crossfade_components(self):
        """原地淡换的通用组件：先排好再淡换，只动透明度；连点只认最后一次。"""
        m = read("Motion.swift")
        cross = body(m, "struct CrossfadeSwitch<", "struct SwapIn<")
        self.assertIn("let entering = settled != nil && settled != key", cross, "换 key 的这一轮就地藏好新内容")
        self.assertIn(".environment(\\.tokeiPageActive, pageActive && front && !entering)", cross)
        self.assertRegex(cross, r"Motion\.afterCommit \{\s*guard mine == serial else \{ return \}[\s\S]*withAnimation\(Motion\.crossIn\) \{ settled = next \}",
                         "排好、提交完才淡换")
        self.assertIn(".onChange(of: WarmInput(keys: prewarm, active: pageActive && panelVisible)) { input in", cross,
                      "预搭只用传进来的新值（onChange 旧闭包坑）")
        self.assertIn("DispatchQueue.main.asyncAfter(deadline: .now() + Motion.pageSettle + 0.12) { warmStep(keys, mine) }", cross, "预搭等淡入跑完再搭"); self.assertIn("Motion.afterCommit { warmStep(keys, mine) }", cross, "一轮只搭一份")
        self.assertIn("fading.removeAll { $0.token == mine }", cross, "每份淡出的旧内容淡完拆自己那份，连点不会一下子消失")
        stagger_still = body(m, "private func start(active: Bool)", "extension View {")
        self.assertIn("if still {", stagger_still, "不浮起的页面卡片直接到位，不叠两层淡入")
        news = read("NewsPageView.swift")
        self.assertIn("@State private var dayUI: [String: DailyUI]", news, "每一期自己的筛选 / 展开状态：旧一期淡出时保持原样")
        self.assertNotIn("filter = nil", body(news, "private func go(to date: String, latest: Bool)", "private func dayButton"))
        for banned in (".offset(", ".blur(", ".scaleEffect(", ".shadow("):
            self.assertNotIn(banned, cross, "原地淡换只动透明度")
        swap = body(m, "struct SwapIn<", "// MARK: - 卡片依次浮现")
        self.assertIn("Motion.afterCommit", swap)
        self.assertNotIn(".offset(", swap, "日期不飘：只淡换不位移")
        stagger = body(m, "private struct StaggerIn", "extension View {")
        self.assertIn(".offset(y: shown || Motion.reduced || still ? 0 : 10)", stagger)
        chips = body(read("Design.swift"), "struct FilterChipRow<", "/// 一行放不下就折行的横排")
        self.assertIn("Motion.switchInOrder(select:", chips, "白块点下就换，画出来后才换列表")
        self.assertIn(".animation(Motion.swap, value: on)", chips, "白块原地淡换")
        for banned in ("matchedGeometryEffect", "LiquidSelectionLens", "LiquidFXTimeline"):
            self.assertNotIn(banned, chips, "分开、会换行的胶囊不用液态镜片滑动（2026-12-04 Jason 装机后反馈）")

    def test_review_fixes(self):
        """独立审查（2026-12-03）发现的几处。"""
        track = body(read("LiquidGlass.swift"), "struct LiquidTrack<", "private struct LiquidLensTimeline")
        self.assertIn("let effective = pending ?? awaiting ?? leading ?? selected", track, "拖回原格子要和正在进行的选择比")
        self.assertIn("if target != effective { choose(target) }", track)
        p = panel()
        self.assertIn("next != (incoming ?? mode)", p, "后面搭着别的页时再点当前页 = 取消那一页")
        self.assertIn("if (incoming ?? mode) != .cards { go(to: .cards) }", p)
        lens = body(read("LiquidGlass.swift"), "struct LiquidSelectionLens", "struct LiquidIconPop")
        self.assertIn(".frame(width: side, height: side)", lens, "彩虹边渐变按对角线画成正方形再转，宽镜片两头不漏")
        # 七曜（经典样式）的两个切换条也走同一顺序
        tabs = body(read("Design.swift"), "struct SegmentedTabs", "// 标题栏图标按钮")
        self.assertIn("Motion.switchInOrder(select: { withAnimation(Motion.value) { sel = k } }", tabs)
        bar = body(read("OverviewComponents.swift"), "struct PanelTabBar", "private struct TabBarItem")
        self.assertIn("Motion.switchInOrder(select: { onSelect(id) }", bar)
        self.assertIn("lit: tab.id == (pending ?? selected)", bar)

    def test_review_round_two(self):
        """第 2 轮审查（2026-12-03）：连点只认最后一次、双击不重复通知、额度画面缓存认数据版本。"""
        tabs = body(read("Design.swift"), "struct SegmentedTabs", "// 标题栏图标按钮")
        self.assertIn("guard serial == pressSerial else { return }", tabs, "连点时只有最后一次让高亮块滑")
        self.assertIn("guard pressed == nil, highlighted != value else { return }", tabs,
                      "连点 A→B→C 时 B 的换数据不算外部改动，高亮块不先跳到 B")
        bar = body(read("OverviewComponents.swift"), "struct PanelTabBar", "private struct TabBarItem")
        self.assertIn("guard id != pending else { return }", bar, "双击正在换过去的格子不在按下那一帧重复通知")
        self.assertIn("guard pending != nil || id != selected else { onSelect(id); return }", bar)
        self.assertIn("if serial == pressSerial { pending = nil; leading = nil }", bar)
        store = read("QuotaHistoryStore.swift")
        self.assertRegex(store, r"@Published private\(set\) var points: \[QuotaHistoryPoint\] \{\s*didSet \{ revision &\+= 1 \}",
                         "同一分钟的新读数合并进最后一点时点数和时间都不变，要靠版本号")
        make = body(read("QuotaHistoryView.swift"), "private func makeFrame()", "private func buildFrame()")
        self.assertIn('let key = "\\(history.revision)|\\(tool)|\\(span)|\\(effectiveAccount ?? "")|', make)


class SwitchWeightTests(unittest.TestCase):
    """减重（2026-12-03 在用户 Mac 上采样切换时的界面线程，按占用挑出来的几处）。"""

    def test_heatmap_cells_are_looked_up_not_searched(self):
        dash = read("DashboardView.swift")
        grid = body(dash, "var heatmapGrid: some View", "static var heatColors")
        self.assertNotIn("cells.first {", grid, "每格都在 371 天里从头找一遍，一次 body 约 7 万次比较")
        self.assertIn("let cell = grid[c][r]", grid)
        self.assertIn("palette: palette", grid, "颜色表一次算好，不每格新建")
        self.assertNotIn(".strokeBorder(selectedCell == ds ? Theme.tPrimary : .clear", grid, "只给选中的那格画描边")

    def test_daily_dates_reuse_one_formatter(self):
        news = read("NewsFeed.swift")
        for fn in ("static func shanghaiDate", "static func dayParts", "static func clock"):
            self.assertNotIn("DateFormatter()", body(news, fn, "\n    }\n"), f"{fn} 每次都新建格式器")
        self.assertIn("private static let shanghaiDayFormatter: DateFormatter", news)

    def test_quota_frame_is_cached(self):
        view = read("QuotaHistoryView.swift")
        self.assertIn("@State private var frameCache = FrameCache()", view)
        make = body(view, "private func makeFrame()", "private func buildFrame()")
        self.assertIn("if frameCache.key == key, let cached = frameCache.frame { return cached }", make)

    def test_rainbow_rim_rotates_instead_of_redrawing(self):
        lens = body(read("LiquidGlass.swift"), "struct LiquidSelectionLens", "struct LiquidIconPop")
        self.assertNotIn("angle: .degrees(fx.rimAngle)", lens, "每帧按新角度重画圆锥渐变")
        self.assertIn(".rotationEffect(.degrees(fx.rimAngle))", lens)

    def test_stats_halves_scroll_separately(self):
        """2026-12-04 实测：额度 | 用量两半叠在同一个滚动区里，藏着的那一半也跟着每次滚动重算，统计页一半的帧超过 120Hz 预算。"""
        p = panel()
        scroll = body(p, "func pageScroll(for m: PanelMode)", "func pageScrollArea(for m: PanelMode)")
        self.assertIn("fillsSpace: true", scroll, "统计页两半各自一个滚动区，藏着的保持撑满")
        self.assertIn("pageScrollArea(for: page)", scroll)
        content = body(p, "func pageContent(for m: PanelMode)", "} else if m == .accounts {")
        self.assertNotIn("KeepAliveSwitch", content, "不能再把两半叠进同一个滚动区")
        keep = body(read("Motion.swift"), "struct KeepAliveSwitch<", "// MARK: - 常驻页的「显示出来了」")
        self.assertRegex(keep, r"if fillsSpace \{\s*content\s*\} else", "自带滚动区的页藏着时不压成 0 高度")

    def test_hidden_subpages_stop_continuous_animations(self):
        """2026-12-04 滚动卡顿排查：外层常驻页藏起时关掉连续动画，KeepAliveSwitch 的子页漏了，
        藏着的统计页另一半、资讯页另一半里骨架微光仍按 24fps 跑。新页面用 KeepAliveSwitch 就自动继承。"""
        keep = body(read("Motion.swift"), "struct KeepAliveSwitch<", "// MARK: - 卡片依次浮现")
        self.assertIn(".environment(\\.tokeiPanelVisible, on && panelVisible)", keep)
        cross = body(read("Motion.swift"), "struct CrossfadeSwitch<", "// MARK:")
        self.assertIn(".environment(\\.tokeiPanelVisible, panelVisible && !isParked)", cross, "CrossfadeSwitch 藏着的几份同样关掉")
        scroll = panel()
        self.assertIn(".environment(\\.tokeiPanelVisible, shown &&", scroll, "外层常驻页同样关掉")

    def test_chart_overlays_do_not_rebuild_on_scroll(self):
        """2026-12-04 采样：滚动额度页时 chartOverlay 里的 GeometryReader 每帧重跑，悬停层、气泡跟着整块重建。
        所有图表悬停统一走 ChartHoverLayer（GeometryReader 里只量绘图区），新图表自动继承。"""
        for path in sorted(SRC.glob("*.swift")):
            text = path.read_text(encoding="utf-8")
            for m in re.finditer(r"\.chartOverlay \{ proxy in\s*\n\s*(\S+)", text):
                self.assertTrue(m.group(1).startswith("ChartHoverLayer("),
                                f"{path.name}: chartOverlay 里直接写 {m.group(1)}，改用 ChartHoverLayer")
        layer = read("ChartHoverLayer.swift")
        reader = body(layer, "GeometryReader { geometry in", "Rectangle()")
        self.assertIn("Color.clear.preference(", reader, "GeometryReader 里只量绘图区")
        self.assertNotIn("bubble", reader)

    def test_card_hover_uses_simple_shape(self):
        """2026-12-04 Mac 二分：额度曲线卡的悬停区域包着整张图表，滚动时每帧按内容逐个判定，额度页约一半的帧超时。
        Card 的悬停改用背景里的 AppKit 跟踪区域（所有用 Card 的页面自动继承）。"""
        card = body(read("Design.swift"), "struct Card<Content: View>: View", "/// 显影时传给")
        self.assertIn("HoverTracker(hover: $hover)", card, "卡片悬停走背景里的 AppKit 跟踪区域")
        self.assertIn("panelVisible && !RenderMode.offscreen", card, "藏着的页、离屏截图都不挂跟踪区域")
        self.assertNotIn(".onHover", card, "不用 onHover 包住卡片内容")
        tracker = body(read("Design.swift"), "struct HoverTracker: NSViewRepresentable", "/// 显影时传给")
        self.assertIn("scheduleRecheck()", tracker, "滚动期间不改悬停，停下后按光标位置补一次")

    def test_keep_alive_switch_preserves_vertical_size_when_hidden(self):
        keep = body(read("Motion.swift"), "struct KeepAliveSwitch<", "// MARK: - 卡片依次浮现")
        self.assertIn(".fixedSize(horizontal: false, vertical: true)", keep,
                      "隐藏页压成 0 高度前必须保留纵向自然排版，避免切走/切回按 0 高度重排")

    def test_heatmap_uses_canvas_instead_of_per_cell_views(self):
        grid = body(read("DashboardView.swift"), "var heatmapGrid: some View", "static var heatColors")
        self.assertIn("Canvas {", grid)
        self.assertIn("SpatialTapGesture()", grid)
        self.assertNotIn("ForEach(0..<cols", grid, "热力图应整块用 Canvas 画，不再建几百个独立格子视图和焦点节点")

    def test_liquid_timelines_follow_display_refresh(self):
        """2026-12-04 方案 4：特效计时器跟随屏幕刷新率（120Hz 屏 120 帧），和镜片位移同一个节拍。
        只在切换的 0.42 秒里跑，播完暂停，不常驻耗电。"""
        glass = read("LiquidGlass.swift")
        fx = body(glass, "struct LiquidFXTimeline", "struct LiquidTrack<")
        lens = body(glass, "private struct LiquidLensTimeline", "private struct LiquidTrackWidthKey")
        self.assertIn("minimumInterval: nil, paused: start == nil", fx)
        self.assertIn("minimumInterval: nil, paused: start == nil && heldSince == nil", lens)
        self.assertNotIn("1.0 / 60", fx + lens)

    def test_news_feed_stays_self_contained_without_fmt(self):
        self.assertNotIn("Fmt.", read("NewsFeed.swift"), "NewsCheck 独立编译不包含 Model.swift")


class PlanFourTests(unittest.TestCase):
    """2026-12-04 方案 4「页面常驻 + 节奏收紧」：整个面板的切换入口共用同一套。"""

    def test_rhythm_is_tightened(self):
        motion = read("Motion.swift")
        self.assertIn("static var liquidSlide: Animation { reduced ? fade : .spring(response: 0.34, dampingFraction: 0.74) }", motion,
                      "镜片用弹簧：约 0.38 秒停稳，连点时接着当时的速度走")
        self.assertNotIn("liquidBulge", motion + read("LiquidGlass.swift"), "整条不再鼓一下")
        glass = read("LiquidGlass.swift")
        self.assertIn("static let duration: Double = 0.42", glass)
        self.assertNotIn("barScale: CGSize(width: curve", glass, "整条缩放恒为 1")
        track = body(glass, "struct LiquidTrack<", "private struct LiquidLensTimeline")
        self.assertNotIn("bulge", track)

    def test_rainbow_rim_keeps_original_strength(self):
        # 12-04 节奏收紧时把彩虹边、棱镜错位减半，用户反馈「彩虹弥散效果没了」，恢复原来的亮度，只跟着变短。
        glass = read("LiquidGlass.swift")
        self.assertIn("rim: curve([(0, 0), (0.12, 0.55), (0.7, 0.3), (1, 0)], t),", glass)
        self.assertIn("prism: curve([(0, 0), (0.2, 0.6), (0.35, 0.55), (0.6, 0), (1, 0)], t),", glass)

    def test_every_switch_entry_tells_the_track_whether_content_is_ready(self):
        bar = body(read("FloatingTabBar.swift"), "private var track: some View", "private func moreButton")
        self.assertIn("ready: { i in ready(mainTabs[i].id) }", bar, "悬浮底栏")
        dock = body(read("OverviewComponents.swift"), "private var liquidBar: some View", "private var classicBar")
        self.assertIn("ready: { i in ready(tabs[i].id) }", dock, "贴底底栏")
        classic = body(read("OverviewComponents.swift"), "private var classicBar: some View", "private struct LiquidDockCell")
        self.assertIn("leading = ready(id) ? id : nil", classic, "经典皮肤的贴底底栏也按目标页是否已搭好：搭好了高亮块当帧就滑")
        self.assertIn(".animation(Motion.spring, value: pillAt)", classic)
        p = panel()
        self.assertGreaterEqual(p.count("ready: { pageIsReady($0) }"), 2, "两种底栏都按页面是否已搭好")
        self.assertIn("ready: { statsBuilt.contains($0) }", p, "统计「额度 | 用量」")
        self.assertIn("ready: { newsBuilt.contains($0) }", p, "资讯「热点 | 日报」")
        # 时间段 6 档数据采集时已算好：经典分段条高亮块按下当帧就滑（液态玻璃那种走 LiquidTrack 默认 ready）
        tabs = body(read("Design.swift"), "struct SegmentedTabs", "// 标题栏图标按钮")
        self.assertRegex(tabs, r"withAnimation\(Motion\.spring\) \{ highlighted = k \}\s*Motion\.switchInOrder")

    def test_main_pages_stay_alive_and_switch_instantly(self):
        p = panel()
        keepable = re.search(r"static let keepablePageKeys: \[String\] = \[([^\]]*)\]", p).group(1)
        for page in ("PanelMode.cards.rawValue", "statsTabID", "PanelMode.news.rawValue", "PanelMode.accounts.rawValue"):
            self.assertIn(page, keepable)
        for page in ("projects", "tools", "settings"):
            self.assertNotIn(page, keepable, "进得少的页不常驻，省内存")
        go = body(p, "func go(to next: PanelMode", "/// 经典样式")
        self.assertRegex(go, r"keep\(mode\.pageKey\)[\s\S]*if keptPageKeys\.contains\(next\.pageKey\) \{[\s\S]*withAnimation\(Motion\.pageReveal\) \{ mode = next \}\s*return",
                         "已搭好的页直接换显示，不再等一轮")
        slots = body(p, "var pageSlots: [PanelMode] {", "static let pageOrder")
        self.assertIn("Self.pageOrder.compactMap", slots, "按固定顺序摆，不让滚动视图被搬动")
        container = body(p, "ForEach(pageSlots, id: \\.pageKey)", ".transition(Motion.pageTransition)")
        self.assertIn(".animation(shown ? Motion.pageReveal : Motion.pageOut, value: shown)", container, "藏起来的旧页仍很快淡出")
        self.assertIn(".environment(\\.tokeiPanelVisible, shown && (RenderMode.offscreen || gate.isOpen))", container,
                      "藏着的页不跑连续动画")
        self.assertIn("if m.pageKey != mode.pageKey { proxy.scrollTo(Self.pageTopID, anchor: .top) }", p,
                      "常驻页切走后滚回顶部，切回来和原来一样从顶部开始")

    def test_visited_pages_only_built_on_demand_and_trimmed_on_idle(self):
        p = panel()
        self.assertNotIn("func schedulePrewarm(", p, "取消空闲后台预搭未访问页面")
        self.assertNotIn("schedulePrewarm(", p)
        self.assertNotIn("DashboardRepository.shared.load(", read("PanelView.swift"), "不在切到统计页前预取用量统计")
        self.assertIn(".onReceive(store.panelTrimModel.$token) { trimKeptPages(token: $0) }", p, "面板关久了放掉常驻页")
        self.assertIn("trimModel.isTrimmed && !RenderMode.offscreen", body(p, "var pageSlots: [PanelMode]", "static let pageOrder"))
        for selection_state in ("dashboardSelection", "quotaSelection", "projectSelection"):
            self.assertIn(selection_state, p, "静置回收保留轻量统计区间与跨度选择")
        stats_switch = body(p, "KeepAliveSwitch(selection: m", "{ page in")
        self.assertNotIn("prewarm:", stats_switch, "统计页另一半不预搭")
        news = read("NewsPageView.swift")
        news_switch = body(news, "KeepAliveSwitch(selection: section", "{ s in")
        self.assertNotIn("prewarm:", news_switch, "日报那一边不预搭")
        keep = body(read("Motion.swift"), "struct KeepAliveSwitch<", "// MARK: - 常驻页的「显示出来了」")
        self.assertIn("id == selection || id == front || visited.contains(id)", keep, "只搭建当前及访问过的子页")
        self.assertIn("trimModel.isTrimmed && !RenderMode.offscreen", keep, "静置回收卸载子页视图树")
        self.assertIn("onBuilt(trimmed ? [] : [selection])", keep)
        for dead in ("var prewarm", "schedulePrewarm", "prewarmSerial"):
            self.assertNotIn(dead, keep, f"KeepAliveSwitch 死代码应已移除: {dead}")

    def test_hidden_pages_do_not_load_or_go_online(self):
        p = panel()
        self.assertIn("panelVisible: store.popoverVisible && m == mode", p, "资讯藏在后面时不联网、不算在看")
        self.assertIn(".onPageShown { sync.refresh() }", read("AccountsPageView.swift"))
        self.assertNotIn(".onAppear { sync.refresh() }", read("AccountsPageView.swift"))
        history = read("QuotaHistoryView.swift")
        self.assertRegex(history, r"\.onPageShown \{\s*guard Date\(\)\.timeIntervalSince\(loadRequestedAt\) > 30 else \{ return \}[\s\S]{0,80}onLoad\(\)",
                         "额度明细脚本等页面显示出来再跑；页内来回切 30 秒内不重复跑")
        dash = read("DashboardView.swift")
        self.assertIn(".onAppear { loadData(showLoading: true, fetch: false) }", dash, "预搭时只摆缓存，不跑采集")
        self.assertIn("if store.popoverVisible && pageShown {", dash, "藏着时数据更新不跑 --dashboard 采集")
        self.assertIn("if visible && pageShown {", dash)
        wrapped = read("WrappedView.swift")
        self.assertRegex(wrapped, r"\.onPageShown \{\s*if Self\.checkMilestone", "撒花、记成看过等真正显示出来")
        shown = body(read("Motion.swift"), "private struct PageShown", "private struct PageActivity")
        self.assertIn("@Environment(\\.tokeiPanelVisible)", shown)
        self.assertIn(".onChange(of: pageActive && panelVisible)", shown)
        self.assertIn("if active { fire() } else { cancel() }", shown, "等淡入期间又被切走、隐藏或卸载就不执行")
        self.assertIn(".onDisappear", shown)
        self.assertIn("workItem?.cancel()", shown)
        anchor = body(read("SkinScroller.swift"), "struct SkinSceneAnchor", "extension View")
        self.assertIn("didSet { if oldValue && !active { resignDial() } }", anchor, "总览藏到后面时近景跟着隐藏")

    def test_review_fixes_plan_four(self):
        """独立审查（2026-12-04）发现的几处：常驻页藏在后面也在窗口里、预搭的时机。"""
        share = read("PageShareImage.swift")
        self.assertIn("shownPageScroll(in: host) ?? pageScrollView(in: host)", share,
                      "复制页面图先认正在显示的那一页，不按视图树找第一个（会截到藏着的常驻页）")
        self.assertIn("guard active, window != nil, let scroll = enclosingScrollView", body(share, "struct PageScrollMarker", "\n}\n"))
        self.assertEqual(panel().count(".background(PageScrollMarker())"), 2, "两种页面滚动区都要报")
        wrapped = read("WrappedView.swift")
        badge = body(wrapped, "struct BadgeView", "struct ConfettiView")
        self.assertIn(".onChange(of: pageActive) { start(active: $0) }", badge, "新成就的金光、轻弹等真正显示出来再播")
        self.assertIn("guard active, !played, isNew, !Motion.reduced else { return }", badge)
        news = read("NewsPageView.swift")
        self.assertIn(".onPageShown { if !RenderMode.offscreen { store.loadDaily(date) } }", news, "日报藏在后面时不联网拉")
        self.assertNotIn(".onAppear { if !RenderMode.offscreen { store.loadDaily(date) } }", news)
        p = panel()
        self.assertIn("forgetKept(PanelMode.news.rawValue)", p, "关掉资讯时从常驻名单删掉")
        go = body(p, "func go(to next: PanelMode", "/// 经典样式")
        self.assertIn("keep(mode.pageKey)", go, "离开常驻页时记入已访问名单")
        self.assertIn("if keptPageKeys.contains(next.pageKey)", go, "已访问页直接切显示")
        self.assertRegex(go, r"incoming = next[\s\S]*Motion\.afterCommit", "未访问页先在后面搭好再提交切换")
        self.assertNotIn("schedulePrewarm", go)
        keep = body(read("Motion.swift"), "struct KeepAliveSwitch<", "// MARK: - 常驻页的「显示出来了」")
        self.assertIn(".environment(\\.tokeiPageActive, on && pageActive)", keep)
        self.assertIn(".environment(\\.tokeiPanelVisible, on && panelVisible)", keep)
        self.assertIn(".onChange(of: trimModel.token)", keep, "静置回收触发子页清理与重开重建")


def _extract_swift_blocks(text: str, header_re: re.Pattern[str]) -> list[tuple[str, int, str]]:
    """Return (name, start_line, block_text) for brace-balanced Swift blocks."""
    results: list[tuple[str, int, str]] = []
    for m in header_re.finditer(text):
        name = m.group(1)
        brace_open = text.find("{", m.end() - 1)
        if brace_open < 0:
            continue
        start_line = text.count("\n", 0, m.start()) + 1
        depth = 0
        i = brace_open
        n = len(text)
        while i < n:
            ch = text[i]
            if ch == "/" and i + 1 < n and text[i + 1] == "/":
                nl = text.find("\n", i + 2)
                i = n if nl < 0 else nl + 1
                continue
            if ch == '"':
                i += 1
                while i < n and text[i] != '"':
                    if text[i] == "\\":
                        i += 2
                    else:
                        i += 1
                i += 1
                continue
            if ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
                if depth == 0:
                    results.append((name, start_line, text[m.start():i + 1]))
                    break
            i += 1
    return results


def _iter_onchange_calls(block: str) -> list[tuple[int, str, str, str]]:
    """Parse `.onChange(of: <watched>) { [capture] [param in] <body> }` with balanced parens and braces.
    Returns (offset_in_block, watched_expr, param_name_or_empty, closure_body_after_in)."""
    out: list[tuple[int, int, str, str, str]] = []
    needle = ".onChange("
    pos = 0
    n = len(block)
    while True:
        idx = block.find(needle, pos)
        if idx < 0:
            break
        pos = idx + len(needle)
        # Balanced parens for (.onChange(of: ...))
        p_open = idx + len(".onChange")
        p_depth = 0
        i = p_open
        p_close = -1
        while i < n:
            if block[i] == "(":
                p_depth += 1
            elif block[i] == ")":
                p_depth -= 1
                if p_depth == 0:
                    p_close = i
                    break
            i += 1
        if p_close < 0:
            continue
        inside_parens = block[p_open + 1:p_close].strip()
        if not inside_parens.startswith("of:"):
            continue
        watched = inside_parens[3:].strip()
        # Find opening `{` of trailing closure
        j = p_close + 1
        while j < n and block[j].isspace():
            j += 1
        if j >= n or block[j] != "{":
            continue
        b_open = j
        b_depth = 0
        k = b_open
        b_close = -1
        while k < n:
            ch = block[k]
            if ch == "/" and k + 1 < n and block[k + 1] == "/":
                nl = block.find("\n", k + 2)
                k = n if nl < 0 else nl + 1
                continue
            if ch == '"':
                k += 1
                while k < n and block[k] != '"':
                    k += 2 if block[k] == "\\" else 1
                k += 1
                continue
            if ch == "{":
                b_depth += 1
            elif ch == "}":
                b_depth -= 1
                if b_depth == 0:
                    b_close = k
                    break
            k += 1
        if b_close < 0:
            continue
        raw_closure = re.sub(r"//[^\n]*", "", block[b_open + 1:b_close])
        # Optional capture list `[old = ...]` and parameter `param in`
        header_m = re.match(
            r"^\s*(?:\[[^\]]*\]\s*)?([A-Za-z_][A-Za-z0-9_]*)\s+in\b",
            raw_closure,
        )
        if header_m:
            param = header_m.group(1)
            body_text = raw_closure[header_m.end():]
        else:
            param = ""
            body_text = raw_closure
        out.append((idx, watched, param, body_text))
    return out


class OnChangeSnapshotGuardTests(unittest.TestCase):
    """机械守卫：SwiftUI（macOS 13）单参数 `.onChange(of: X) { ... }` 闭包捕获的是变更前的 View/ViewModifier 值快照。
    1. 丢掉新值 `{ _ in ... }` 后再回头读 `self` 上的值属性/`@Environment`/`@Binding`，读到的是变更前旧值；
    2. 即使接收了单参数 `{ next in ... }`，若顺手直接读 `self` 上另一个会同帧变化的可变值快照属性（如 `MiniBar.Fill` 在
       `onChange(of: shown)` 里读 `target`/`delay`、在 `onChange(of: target)` 里读 `shown`），同帧更新时也会读到旧值。"""

    _STRUCT_RE = re.compile(
        r"(?:private\s+|fileprivate\s+|internal\s+)?struct\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?:<[^>]+>)?\s*:\s*[^{]*\b(?:View|ViewModifier)\b[^{]*\{"
    )
    _FUNC_RE = re.compile(r"func\s+([A-Za-z_][A-Za-z0-9_]*)\s*\(([^)]*)\)[^{]*\{")
    _REF_WRAPPER_RE = re.compile(r"@(?:State|AppStorage|ObservedObject|StateObject|EnvironmentObject)\b")
    _REF_TYPE_NAMES = {
        "Store", "StoreGate", "PanelLayoutContext", "TabBarFoldModel", "PanelTrimModel",
        "NewsStore", "QuotaHistoryStore", "Updater", "LoginItemManager", "AccountSync",
        "MonitorKeyControl", "BrightnessModel", "RefreshTimestampModel", "ToolScrollMetrics",
        "DerivedCache", "FrameCache",
    }
    # 静态样式/几何配置常量（建好视图后不会随状态切换翻转）与动作回调闭包
    _STATIC_CONFIG_PROPS = {
        "index", "intensity", "spacing", "padding", "lensOutset", "tint", "color",
        "radius", "bleed", "inset", "width", "height", "prominent", "capsule",
    }

    def test_no_onchange_reads_stale_struct_snapshot(self):
        offenders: list[str] = []
        for path in sorted(SRC.glob("*.swift")):
            source = path.read_text(encoding="utf-8")
            for struct_name, struct_line, block in _extract_swift_blocks(source, self._STRUCT_RE):
                direct_snapshot_props: set[str] = set()
                binding_props: set[str] = set()
                computed_candidates: list[tuple[str, str]] = []
                depth = 0
                lines = block.splitlines()
                for idx, raw in enumerate(lines):
                    clean_line = raw.split("//")[0]
                    stripped = clean_line.strip()
                    if depth == 1 and stripped and not self._REF_WRAPPER_RE.search(stripped) and "static " not in stripped:
                        m = re.match(
                            r"(?:@\w+(?:\([^)]*\))?\s+)*(?:private\s+|fileprivate\s+)?(var|let)\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?::\s*([^={]+))?(.*)",
                            stripped,
                        )
                        if m:
                            kind, prop, typ, rest = m.group(1), m.group(2), (m.group(3) or "").strip(), m.group(4)
                            base_typ = typ.split(".")[0].strip()
                            is_closure = "->" in typ
                            if (
                                prop != "body"
                                and not is_closure
                                and prop not in self._STATIC_CONFIG_PROPS
                                and base_typ not in self._REF_TYPE_NAMES
                                and prop not in {"store", "gate", "layout", "model", "trimModel", "updater", "loginItem", "sync"}
                            ):
                                if "@Binding" in stripped or base_typ.startswith("Binding<"):
                                    binding_props.add(prop)
                                elif "{" in rest and kind == "var" and "@Environment" not in stripped:
                                    # 收集单行或多行计算属性完整花括号体
                                    comp_lines = [rest]
                                    c_depth = rest.count("{") - rest.count("}")
                                    look = idx + 1
                                    while c_depth > 0 and look < len(lines):
                                        seg = lines[look].split("//")[0]
                                        comp_lines.append(seg)
                                        c_depth += seg.count("{") - seg.count("}")
                                        look += 1
                                    computed_candidates.append((prop, "\n".join(comp_lines)))
                                else:
                                    direct_snapshot_props.add(prop)
                    depth += clean_line.count("{") - clean_line.count("}")

                snapshot_props = set(direct_snapshot_props) | set(binding_props)
                for prop, expr in computed_candidates:
                    if any(re.search(r"(?<![.\w])" + re.escape(dp) + r"\b", expr) for dp in snapshot_props):
                        snapshot_props.add(prop)

                if not snapshot_props:
                    continue

                methods: dict[str, str] = {}
                for fn_name, _, fn_block in _extract_swift_blocks(block, self._FUNC_RE):
                    if fn_name != "body":
                        brace = fn_block.find("{")
                        methods[fn_name] = fn_block[brace + 1:-1] if brace >= 0 else ""

                for offset, watched_expr, param, closure_clean in _iter_onchange_calls(block):
                    watches_snapshot = any(
                        re.search(r"(?<![.\w])" + re.escape(p) + r"\b", watched_expr) for p in snapshot_props
                    )
                    if not watches_snapshot:
                        continue

                    expanded = closure_clean
                    for call in re.findall(r"\b([A-Za-z_][A-Za-z0-9_]*)\s*\(\s*\)", closure_clean):
                        if call in methods:
                            expanded += "\n" + re.sub(r"//[^\n]*", "", methods[call])

                    # 允许与新参数做显式新旧对比（如 `next.trigger != trigger`、`next.tools.map(\.id) != tools.map(\.id)`）
                    if param and param != "_":
                        expanded = re.sub(
                            rf"\b{re.escape(param)}(?:\.[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?)*\s*[!=]=\s*[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?)*",
                            " ",
                            expanded,
                        )
                        # 允许收起弹层时把刚展示过的静态列表记已读（`!isOpen ... visible = sources`）与幂等关闭 `@Binding`（`if open { open = false }`）
                        for bp in binding_props:
                            expanded = re.sub(rf"\bif\s+{re.escape(bp)}\s*\{{\s*{re.escape(bp)}\s*=\s*false\s*\}}", " ", expanded)
                        expanded = re.sub(r"\bvisible\s*=\s*sources\b", " ", expanded)

                    stale_reads = sorted(
                        p for p in snapshot_props
                        if p != param
                        and re.search(r"(?<![.\w])" + re.escape(p) + r"\b(?!\s*:(?!=))(?!\s*=[^=])", expanded)
                    )
                    if stale_reads:
                        abs_line = struct_line + block.count("\n", 0, offset)
                        offenders.append(
                            f"{path.name}:{abs_line} ({struct_name}.onChange(of: {watched_expr}) 闭包参数 `{param or '$0'}` 中读取了 self 旧快照属性 {', '.join(stale_reads)})"
                        )

        self.assertEqual(
            [],
            offenders,
            "禁止在 View/ViewModifier 的 `.onChange(of:)` 闭包中直接读取 self 上的可变值快照/@Environment/@Binding 属性；"
            "请从闭包新值参数读取，多属性联动时合为 Equatable 状态键监听：\n  "
            + "\n  ".join(offenders),
        )


class SwitchVisibilityRuntimeTests(unittest.TestCase):
    """真实 AppKit NSHostingView + NSPanel 运行时回归（RenderMode.offscreen = false）：
    验证整页两步切换、KeepAliveSwitch 子页切换后 StaggerIn 卡片真正变为不透明，以及 LiquidFXTimeline 同帧启用不漏播。"""

    @skip_unless_macos_swift()
    def test_live_window_switch_visibility_and_fx_timeline(self):
        res = run_swift_check(
            [
                SRC / "L10n.swift",
                SRC / "PanelTypography.swift",
                SRC / "Skin.swift",
                SRC / "Theme.swift",
                SRC / "Motion.swift",
                SRC / "LiquidGlass.swift",
                SWIFT_TESTS_DIR / "SwitchVisibilityCheck.swift",
            ],
            frameworks=["AppKit", "SwiftUI", "QuartzCore"],
            run_timeout=30,
        )
        self.assertIn("OK", res.stdout)

    @skip_unless_macos_swift()
    def test_page_shown_cancels_on_hide_and_unmount_and_reloads_on_reopen(self):
        swift_check = """
import AppKit
import SwiftUI

@MainActor
private final class PageShownProbeModel: ObservableObject {
    @Published var pageActive = true
    @Published var panelVisible = true
    @Published var mounted = true
    @Published var loadRequestedAt = Date.distantPast
    var fireCount = 0
    var throttledLoadCount = 0
    var unmountFireCount = 0
    var offscreenFireCount = 0
}

private struct PageShownProbeView: View {
    @ObservedObject var model: PageShownProbeModel

    var body: some View {
        VStack {
            if model.mounted {
                Color.clear
                    .frame(width: 80, height: 40)
                    .onPageShown {
                        model.fireCount += 1
                        if Date().timeIntervalSince(model.loadRequestedAt) > 30 {
                            model.loadRequestedAt = Date()
                            model.throttledLoadCount += 1
                        }
                    }
                    .environment(\\.tokeiPageActive, model.pageActive)
                    .environment(\\.tokeiPanelVisible, model.panelVisible)
            }
        }
        .frame(width: 120, height: 80)
    }
}

private struct UnmountProbeView: View {
    @ObservedObject var model: PageShownProbeModel

    var body: some View {
        VStack {
            if model.mounted {
                Color.clear
                    .frame(width: 80, height: 40)
                    .onPageShown {
                        model.unmountFireCount += 1
                    }
                    .environment(\\.tokeiPageActive, true)
                    .environment(\\.tokeiPanelVisible, true)
            }
        }
        .frame(width: 120, height: 80)
    }
}

private struct OffscreenProbeView: View {
    @ObservedObject var model: PageShownProbeModel

    var body: some View {
        Color.clear
            .frame(width: 80, height: 40)
            .onPageShown {
                model.offscreenFireCount += 1
            }
    }
}

@MainActor
private func spin(_ seconds: TimeInterval) {
    RunLoop.current.run(until: Date().addingTimeInterval(seconds))
}

@MainActor
private func waitUntil(_ label: String, timeout: TimeInterval = 3, _ condition: () -> Bool) {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return }
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
    }
    preconditionFailure("timed out waiting for \\(label)")
}

@main
struct PageShownCancelCheck {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        RenderMode.offscreen = false

        let window = NSPanel(
            contentRect: NSRect(x: 40, y: 40, width: 160, height: 100),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.alphaValue = 0.01
        window.isReleasedWhenClosed = false

        // 1. 切到页面后在 Motion.pageSettle 内收起面板，延迟回调必须取消，隐藏期间不得触发；重开后按需刷新一次。
        let model = PageShownProbeModel()
        let host = NSHostingView(rootView: PageShownProbeView(model: model))
        host.frame = NSRect(x: 0, y: 0, width: 160, height: 100)
        window.contentView = host
        window.orderFrontRegardless()
        spin(0.05)
        precondition(model.fireCount == 0, "onPageShown must respect Motion.pageSettle before firing")

        model.panelVisible = false
        spin(Motion.pageSettle + 0.15)
        precondition(model.fireCount == 0, "closing panel before pageSettle must cancel pending onPageShown, got \\(model.fireCount)")

        // Reopen: must respect pageSettle order first, then fire once and trigger throttled load once.
        model.panelVisible = true
        spin(0.05)
        precondition(model.fireCount == 0, "reopened onPageShown must still wait Motion.pageSettle")
        waitUntil("reopen onPageShown fires") { model.fireCount == 1 && model.throttledLoadCount == 1 }

        // Re-closing and reopening within 30s triggers onPageShown again without duplicating throttled load.
        model.panelVisible = false
        spin(0.04)
        model.panelVisible = true
        waitUntil("second reopen onPageShown fires") { model.fireCount == 2 }
        precondition(model.throttledLoadCount == 1, "reopen within 30s must not duplicate forced quota load, got \\(model.throttledLoadCount)")

        // 2. 卸载（onDisappear / idle trim）在 pageSettle 内也必须取消延迟任务。
        let unmountModel = PageShownProbeModel()
        let unmountHost = NSHostingView(rootView: UnmountProbeView(model: unmountModel))
        unmountHost.frame = NSRect(x: 0, y: 0, width: 160, height: 100)
        window.contentView = unmountHost
        spin(0.05)
        unmountModel.mounted = false
        spin(Motion.pageSettle + 0.15)
        precondition(unmountModel.unmountFireCount == 0, "unmounting before pageSettle must cancel pending onPageShown, got \\(unmountModel.unmountFireCount)")

        // 3. 离屏模式下默认环境仍正常按 pageSettle 触发。
        RenderMode.offscreen = true
        let offscreenModel = PageShownProbeModel()
        let offscreenHost = NSHostingView(rootView: OffscreenProbeView(model: offscreenModel))
        offscreenHost.frame = NSRect(x: 0, y: 0, width: 160, height: 100)
        window.contentView = offscreenHost
        waitUntil("offscreen onPageShown fires") { offscreenModel.offscreenFireCount == 1 }
        RenderMode.offscreen = false

        window.orderOut(nil)
        print("page_shown_cancel_ok")
    }
}
"""
        with tempfile.TemporaryDirectory() as tmp:
            check_path = Path(tmp) / "PageShownCancelCheck.swift"
            check_path.write_text(swift_check, encoding="utf-8")
            res = run_swift_check(
                [
                    SRC / "L10n.swift",
                    SRC / "PanelTypography.swift",
                    SRC / "Skin.swift",
                    SRC / "Theme.swift",
                    SRC / "Motion.swift",
                    check_path,
                ],
                frameworks=["AppKit", "SwiftUI"],
                module_name="PageShownCancelCheck",
                run_timeout=30,
            )
            self.assertIn("page_shown_cancel_ok", res.stdout)


if __name__ == "__main__":
    unittest.main()
