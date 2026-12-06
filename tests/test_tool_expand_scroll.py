"""总览工具卡展开后自动滚到整张露出的护栏（2026-12-06 用户指出）。

自动滚动做于 12-01，当时是贴底的经典底栏；12-02 换成叠在内容上的悬浮底栏后，滚动仍把卡片底边
对齐到可视区最下沿，卡片最后一截（「额外重置」那一行）被悬浮底栏盖住，看着像功能没了。
展开时的「要不要滚 / 滚到哪」必须把悬浮底栏占的高度（`floatingTabBarInset`）让出来。
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PANEL = ROOT / "Tokei" / "Sources" / "Tokei" / "PanelView.swift"


def func_body(text: str, name: str) -> str:
    start = text.index(f"func {name}(")
    nxt = re.search(r"\n    (?:@\w+\s+)*(?:func|var|static|private|struct|enum) ", text[start + 1:])
    return text[start: start + 1 + nxt.start()] if nxt else text[start:]


class ToolExpandScrollTests(unittest.TestCase):
    def test_opening_scroll_leaves_room_for_floating_tab_bar(self):
        body = func_body(PANEL.read_text(encoding="utf-8"), "followToolDisclosure")
        opening = body[body.index("if opening"): body.index("let delta")]
        self.assertIn(
            "floatingTabBarInset", body,
            "followToolDisclosure 展开分支要扣掉悬浮底栏的高度（floatingTabBarInset），"
            "不然卡片底部会滚到底栏下面被盖住",
        )
        self.assertIn("visible", opening, "展开分支判断要不要滚、滚多高要按扣掉底栏后的可见高度（visible）算")
        self.assertNotIn(
            "anchor: .bottom", opening,
            "展开时不能直接 scrollTo(..., anchor: .bottom)：那是对齐可视区最下沿，会落在悬浮底栏下面；"
            "改用扣掉底栏高度后算出的锚点",
        )


if __name__ == "__main__":
    unittest.main()
