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


if __name__ == "__main__":
    unittest.main()
