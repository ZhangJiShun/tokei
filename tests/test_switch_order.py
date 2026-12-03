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
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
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

    def test_liquid_track_highlights_then_selects_then_slides(self):
        track = body(read("LiquidGlass.swift"), "struct LiquidTrack<", "private struct LiquidLensTimeline")
        choose = body(track, "private func choose(", "private func settle(")
        self.assertNotIn("move(to:", choose, "按下时镜片不动")
        self.assertRegex(choose, r"pending = index[\s\S]*Motion\.switchInOrder\(select: \{ onSelect\(index\) \}",
                         "先高亮，画出来后换内容，提交完再滑")
        self.assertIn("serial == pressSerial", choose, "连点两格只认最后一次")
        self.assertNotIn("DispatchQueue.main.async { onSelect", track)
        self.assertIn("(pending ?? awaiting ?? selected)", track, "等待期间高亮留在新格子上")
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
        self.assertRegex(press, r"held = thumbAt\s*pending = id[\s\S]*Motion\.switchInOrder\(select: \{ selection = id \}",
                         "高亮块留在原处 → 画出来后改选中 → 提交完高亮块才滑（和 LiquidTrack 同一个入口）")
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
        self.assertIn("guard !shown, pageActive else { return }", stagger, "后面搭的页卡片先不浮现")
        self.assertIn(".onChange(of: pageActive)", stagger)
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
        self.assertIn("KeepAliveSwitch(selection: section, ids: [NewsSection.hot, NewsSection.daily])", news,
                      "热点 | 日报也是先排好再淡入，看过的留着")


    def test_review_fixes(self):
        """独立审查（2026-12-03）发现的几处。"""
        track = body(read("LiquidGlass.swift"), "struct LiquidTrack<", "private struct LiquidLensTimeline")
        self.assertIn("let effective = pending ?? awaiting ?? selected", track, "拖回原格子要和正在进行的选择比")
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
        self.assertIn("if serial == pressSerial { pending = nil }", bar)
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

    def test_keep_alive_switch_preserves_vertical_size_when_hidden(self):
        keep = body(read("Motion.swift"), "struct KeepAliveSwitch<", "// MARK: - 卡片依次浮现")
        self.assertIn(".fixedSize(horizontal: false, vertical: true)", keep,
                      "隐藏页压成 0 高度前必须保留纵向自然排版，避免切走/切回按 0 高度重排")

    def test_heatmap_uses_canvas_instead_of_per_cell_views(self):
        grid = body(read("DashboardView.swift"), "var heatmapGrid: some View", "static var heatColors")
        self.assertIn("Canvas {", grid)
        self.assertIn("SpatialTapGesture()", grid)
        self.assertNotIn("ForEach(0..<cols", grid, "热力图应整块用 Canvas 画，不再建几百个独立格子视图和焦点节点")

    def test_liquid_timelines_cap_at_60fps(self):
        glass = read("LiquidGlass.swift")
        fx = body(glass, "struct LiquidFXTimeline", "struct LiquidTrack<")
        lens = body(glass, "private struct LiquidLensTimeline", "private struct LiquidTrackWidthKey")
        self.assertIn("minimumInterval: 1.0 / 60", fx)
        self.assertIn("minimumInterval: 1.0 / 60", lens)

    def test_news_feed_stays_self_contained_without_fmt(self):
        self.assertNotIn("Fmt.", read("NewsFeed.swift"), "NewsCheck 独立编译不包含 Model.swift")


if __name__ == "__main__":
    unittest.main()
