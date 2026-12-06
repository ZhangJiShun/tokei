import unittest
from pathlib import Path

SRC = Path(__file__).resolve().parents[1] / "Tokei" / "Sources" / "Tokei"


class StatusHoverBehaviourTests(unittest.TestCase):
    """悬停卡片的移入、收起逻辑（AppKit 控制器，没法单独编译，按源码约定检查）。"""

    def setUp(self):
        self.card = (SRC / "StatusHoverCard.swift").read_text()
        start = self.card.index("final class StatusHoverCardController")
        self.ctl = self.card[start:]

    def test_pointer_on_the_card_counts_as_inside(self):
        """鼠标从按钮移进卡片不能当成「离开」：卡片的矩形也算在里面。"""
        start = self.ctl.index("private func pointerMoved()")
        block = self.ctl[start:start + 900]
        self.assertIn("window.isVisible && window.frame", block)
        self.assertIn("inButton || inCard", block)

    def test_hide_waits_a_grace_period_and_can_be_cancelled(self):
        """两处都不在了才开始收起，且有一小段延迟（斜着穿过缝隙不闪）；回来了要能取消。"""
        self.assertIn("static let hideGrace", self.ctl)
        start = self.ctl.index("func pointerExited()")
        block = self.ctl[start:start + 700]
        self.assertIn("Self.hideGrace", block)
        self.assertNotIn("hide()\n    }", block.split("RunLoop")[0])
        self.assertIn("cancelHide()", self.ctl[self.ctl.index("func pointerEntered()"):])

    def test_card_already_visible_is_not_reanimated_on_reentry(self):
        start = self.ctl.index("func pointerEntered()")
        self.assertIn("if window.isVisible { return }", self.ctl[start:start + 700])

    def test_local_monitor_covers_events_sent_to_our_own_windows(self):
        self.assertIn("addLocalMonitorForEvents(matching: .mouseMoved)", self.ctl)
        self.assertIn("removeMonitor(localMoveMonitor)", self.ctl)

    def test_live_dot_timeline_is_capped(self):
        """呼吸绿点用 TimelineView，帧率上限和骨架屏一样 24fps；卡片收起或减少动态效果时不转。"""
        self.assertIn("TimelineView", self.card)
        self.assertIn("TimelineView(.animation", self.card)
        self.assertIn("minimumInterval: 1.0 / 24", self.card)
        self.assertIn("visible && !Motion.reduced", self.card)

    def test_bar_animation_does_not_drift_on_open(self):
        """悬停进度条不能直接把 .animation(Motion.ring, ...) 挂在视图上（否则 show 时调窗口高度会拖着线条从上往下飘）；
        打开换入 pending 内容时须先关动画、摆好位置再显示。"""
        code_only = "\n".join(line.split("//")[0] for line in self.card.splitlines())
        self.assertNotIn(".animation(Motion.ring,", code_only)
        self.assertIn("withAnimation(Motion.ring)", code_only)
        show_start = self.ctl.index("private func show()")
        show_block = self.ctl[show_start:show_start + 500]
        self.assertIn("model.animateUpdates = false", show_block)
        self.assertLess(show_block.index("model.animateUpdates = false"), show_block.index("model.content = pending"))
        self.assertLess(show_block.index("place()"), show_block.index("model.visible = true"))

    def test_global_mouse_monitor_retained_and_cleaned_up(self):
        """macOS 状态栏窗口收不到 NSTrackingArea，悬停卡片必须保留全局鼠标监视并在 deinit 释放。"""
        attach_start = self.ctl.index("func attach(to button: NSStatusBarButton)")
        deinit_start = self.ctl.index("deinit {")
        attach_block = self.ctl[attach_start:deinit_start]
        deinit_block = self.ctl[deinit_start:self.ctl.index("private func refreshMenuBarBands()")]
        self.assertIn("addGlobalMonitorForEvents(matching: .mouseMoved)", attach_block)
        self.assertIn("removeMonitor(moveMonitor)", deinit_block)

    def test_hover_card_hosting_view_keeps_sizing_options_for_fitting_size(self):
        """悬停卡片依赖 fittingSize 量尺寸，不能把 NSHostingView.sizingOptions 置空。"""
        code_only = "\n".join(line.split("//")[0] for line in self.card.splitlines())
        self.assertNotRegex(code_only, r"\bsizingOptions\s*=\s*\[\s*\]")
        self.assertIn("fittingSize", code_only)


if __name__ == "__main__":
    unittest.main()
