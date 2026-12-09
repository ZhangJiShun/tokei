"""工具卡小相机「复制此工具用量图」：从面板原样截整张卡，额度部分不进图。"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "Tokei" / "Sources" / "Tokei"

# 这些调用画的是额度（剩余百分比、额度提示、套餐、额外重置预告）。
QUOTA_CALLS = ("quotaRow(", "providerQuotaContent(", "quotaStateNotice(", "resetAnnouncements(",
               "claudeAccountQuotas(", "staleQuotaFootnote(", "codexResetCardsRow(", "grokProductShareRow(")
# 额度组件自己的实现、没有小相机的卡片（千问办公只有额度）里出现上面的调用不算。
HELPER_FUNCS = {
    "resetAnnouncements", "providerQuotaContent", "claudeAccountQuotas", "claudeQuotaStatus",
    "grokQuotaStatus", "grokAuthExpiredNotice", "qwenWorkBlock", "qwenWorkSegmentRow",
    "qwenWorkSharedBlock", "qwenWorkQuotaStatus", "quotaRow", "staleQuotaFootnote", "codexResetCardsRow",
}


def _matching_brace(src, open_idx):
    depth = 0
    for i in range(open_idx, len(src)):
        if src[i] == "{":
            depth += 1
        elif src[i] == "}":
            depth -= 1
            if depth == 0:
                return i
    raise AssertionError("括号不配对")


def _excluded_ranges(src):
    """`Group { … }.cardShareExcluded()` 的范围，以及直接挂了 `.cardShareExcluded()` 的那一行。"""
    ranges = []
    for m in re.finditer(r"\bGroup \{", src):
        close = _matching_brace(src, m.end() - 1)
        if re.match(r"\s*\.cardShareExcluded\(\)", src[close + 1:]):
            ranges.append((m.start(), close))
    for m in re.finditer(r"\.cardShareExcluded\(\)", src):
        line_start = src.rfind("\n", 0, m.start())
        prev_line_start = src.rfind("\n", 0, line_start)
        ranges.append((prev_line_start, m.start()))
    return ranges


def _enclosing_func(src, idx):
    funcs = list(re.finditer(r"\bfunc (\w+)\(", src[:idx]))
    return funcs[-1].group(1) if funcs else ""


class CardShareImageTests(unittest.TestCase):
    def test_card_copy_captures_the_real_card(self):
        actions = (SRC / "PanelView+Actions.swift").read_text(encoding="utf-8")
        body = actions[actions.index("func copySingleToolImage("):actions.index("func loadProviderSettings(")]
        self.assertIn("PageShareImage.copyCard(", body, "小相机要从面板上原样截整张卡")
        self.assertNotIn("UsageShareImage", body, "不要回到另画的精简摘要图")
        self.assertFalse((SRC / "UsageShareImage.swift").exists(), "旧的精简摘要图已删除，不要再加回来")
        overview = (SRC / "OverviewComponents.swift").read_text(encoding="utf-8")
        self.assertIn("ToolCardMarker(id: item.id)", overview, "工具卡行要报出自己的位置")

    def test_quota_parts_are_marked_out_of_card_image(self):
        src = (SRC / "PanelView+ToolCards.swift").read_text(encoding="utf-8")
        ranges = _excluded_ranges(src)
        missing = []
        for call in QUOTA_CALLS:
            for m in re.finditer(r"(?<![\w.])" + re.escape(call), src):
                line_start = src.rfind("\n", 0, m.start()) + 1
                if re.match(r"\s*(@ViewBuilder\s*)?(private |fileprivate )?func ", src[line_start:m.start()] + " "):
                    continue  # 定义本身
                if src[line_start:m.start()].lstrip().startswith("func "):
                    continue
                if _enclosing_func(src, m.start()) in HELPER_FUNCS:
                    continue
                if any(a <= m.start() <= b for a, b in ranges):
                    continue
                line = src.count("\n", 0, m.start()) + 1
                missing.append(f"PanelView+ToolCards.swift:{line} {call}")
        self.assertEqual(
            missing, [],
            "卡片里的额度部分没标「不进单张卡片图」：把它（连同上面的 thinDivider）包进 "
            "`Group { … }.cardShareExcluded()`，复制单张卡时才会拿掉。\n" + "\n".join(missing))

    def test_camera_row_leaves_no_gap_in_card_image(self):
        src = (SRC / "PanelView+ToolCards.swift").read_text(encoding="utf-8")
        for fn in ("func cardHead(", "func cardHeadPlain("):
            body = src[src.index(fn):]
            body = body[:body.index("\n    }\n")]
            self.assertIn(".cardShareExcluded()", body, f"{fn} 嵌在列表里只放相机按钮，复制成图时要整行拿掉")


if __name__ == "__main__":
    unittest.main()
