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
        seq = body(motion, "static func switchInOrder", "static let preparingOpacity")
        self.assertRegex(seq, r"afterCommit \{\s*select\(\)\s*afterCommit\(settle\)")

    def test_hidden_content_is_drawn_before_it_shows(self):
        """设备上实测：只是排好版、完全透明藏着，换上来那一刻照样卡——SwiftUI 不给完全透明的视图生成画面。"""
        motion = read("Motion.swift")
        self.assertIn("static let preparingOpacity = 0.001", motion)
        self.assertIn(".opacity(on ? 1 : (id == preparing ? Motion.preparingOpacity : 0))", motion)
        self.assertIn(".opacity(shown ? 1 : Motion.preparingOpacity)", motion, "卡片浮现前也先生成画面")
        self.assertIn(".opacity(shown ? 1 : Motion.preparingOpacity)", panel(), "后面搭的整页也先生成画面")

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
        self.assertRegex(track, r"if let awaiting, awaiting == value \{\s*self\.awaiting = nil\s*slideToCurrent\(\)")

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
        for needle in (".opacity(shown ? 1 : Motion.preparingOpacity)", ".allowsHitTesting(shown)", ".environment(\\.tokeiPageActive, shown)"):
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
        self.assertIn(".task(id: live ? resetScrollTarget : nil)", p, "四家一览的滚动等新页正式换上来")

    def test_in_page_switches_prepare_then_fade(self):
        keep = body(read("Motion.swift"), "struct KeepAliveSwitch<", "// MARK: - 卡片依次浮现")
        self.assertIn("let kept = on || id == leaving || id == preparing", keep, "新的那页先在后面排版")
        self.assertRegex(keep, r"preparing = next\s*Motion\.afterCommit \{[\s\S]*guard preparing == next[\s\S]*current = next",
                         "排好、提交完才换上来")
        self.assertIn(".environment(\\.tokeiPageActive, on && pageActive)", keep)
        news = read("NewsPageView.swift")
        self.assertIn("KeepAliveSwitch(selection: section, ids: [NewsSection.hot, NewsSection.daily])", news,
                      "热点 | 日报也是先排好再淡入，看过的留着")


if __name__ == "__main__":
    unittest.main()
