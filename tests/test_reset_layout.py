"""额外重置提醒的排版护栏（2026-12-01 用户两次指出）。

1. 标题栏胶囊曾用 `.fixedSize()` 按全宽摆，统计页标题栏被撑出面板，Logo 和刷新按钮被裁掉、
   内容贴边。胶囊必须放不下就逐级变短（`ViewThatFits`），不能在外面再固定尺寸。
2. 工具行角标曾把「252.5万」挤成两行。Token 数字和金额必须固定一行；角标放不下要能缩成只有图标。
3. 工具行「$10.43 + ¥2.57」这种双币种金额曾在大字号下盖住左边的用量数字（2026-12-13）。
   金额要用 ViewThatFits 在一行放不下时把人民币叠到第二行。
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "Tokei" / "Sources" / "Tokei"


def struct_body(text: str, name: str) -> str:
    start = text.index(f"struct {name}")
    nxt = re.search(r"\n(struct|enum|extension|final class|// MARK:) ", text[start + 1:])
    return text[start: start + 1 + nxt.start()] if nxt else text[start:]


def chain_after(text: str, anchor: str, lines: int = 8) -> str:
    """anchor 那一行起往下几行（取修饰符链）。"""
    idx = text.index(anchor)
    return "\n".join(text[idx:].splitlines()[:lines])


def layout_problems(overview: str, reset_views: str, panel: str) -> list[str]:
    problems = []
    row = struct_body(overview, "ToolListRow")
    for anchor in ("Text(Fmt.compactCount(tokens))", "Text(text)"):
        if ".fixedSize()" not in chain_after(row, anchor, 7):
            problems.append(f"ToolListRow 的 {anchor} 要 .lineLimit(1).fixedSize()，数字不能被角标挤到换行")
    if "ViewThatFits(in: .horizontal)" not in chain_after(row, "if let cost = item.cost", 8):
        problems.append("ToolListRow 的金额要用 ViewThatFits(in: .horizontal)，双币种一行放不下时换两行，不能盖住用量数字")
    for name in ("ResetTitleCapsule", "ResetRowBadge"):
        if "ViewThatFits(in: .horizontal)" not in struct_body(reset_views, name):
            problems.append(f"{name} 要用 ViewThatFits(in: .horizontal) 逐级变短，放不下不能硬撑")
    capsule_call = chain_after(panel, "ResetTitleCapsule(", 4)
    if ".fixedSize(" in capsule_call or ".layoutPriority(" in capsule_call:
        problems.append("PanelView 标题栏里的 ResetTitleCapsule 外面不能再 fixedSize / 抬高优先级，会撑宽标题栏")
    if ".layoutPriority(-1)" not in chain_after(row, "ResetRowBadge(", 4):
        problems.append("ToolListRow 里的 ResetRowBadge 要 .layoutPriority(-1)，放不下时先让位")
    return problems


class ResetLayoutTests(unittest.TestCase):
    def test_title_capsule_and_row_badge_never_push_layout(self):
        problems = layout_problems(
            (SRC / "OverviewComponents.swift").read_text(encoding="utf-8"),
            (SRC / "ResetAnnouncementView.swift").read_text(encoding="utf-8"),
            (SRC / "PanelView.swift").read_text(encoding="utf-8"),
        )
        self.assertEqual(problems, [], "\n".join(problems))


if __name__ == "__main__":
    unittest.main()
