import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "Tokei" / "Sources" / "Tokei"


def read(name):
    return (SRC / name).read_text()


class OverviewLayoutTests(unittest.TestCase):
    def test_total_card_legend_merges_tiny_shares_but_not_the_bar(self):
        """占比条按真实占比分段；图例里小于 5% 的至少两项才合并成「其他」。"""
        source = read("OverviewComponents.swift")
        self.assertIn("static let mergeBelowPercent = 5.0", source)
        self.assertIn("guard small.count >= 2 else", source, "只有一项小于 5% 时不合并")
        self.assertIn("ForEach(segments) { s in\n                            RoundedRectangle", source,
                      "占比条仍按每个 segment 画，不合并")

    def test_every_window_keeps_one_row_and_pills_are_gone(self):
        """药丸行去掉后，每个窗口仍要有一行（偏旧、已重置、没有结论的也一样），否则它的数字就看不到了。"""
        dial = read("QuotaDial.swift")
        self.assertNotIn("private func legend(", dial)
        self.assertIn("windowRows(tool)", dial)
        self.assertIn("ForEach(Array(tool.windows.prefix(3).enumerated())", dial)
        self.assertIn("windowStatus(w, now: now)", dial)
        self.assertIn('Text(L("已重置"))', dial, "没有结论的窗口：已重置也要写出来")
        self.assertIn("Circle().fill(dialColor(w, tool: tool.tint))", dial, "圆点沿用窗口色")

    def test_dial_legend_lives_in_an_info_icon_not_on_the_whole_dial(self):
        panel, dial = read("PanelView.swift"), read("QuotaDial.swift")
        self.assertNotIn('.tip(L("表盘：外圈刻度', panel, "不再整块表盘挂提示")
        self.assertIn('.iconTip(L("表盘：外圈刻度', dial)
        self.assertIn('Image(systemName: "info.circle")', dial)

    def test_settings_header_has_no_gear_tile_and_one_line_title(self):
        panel = read("PanelView.swift")
        start = panel.index("var settingsHeader: some View {")
        header = panel[start:start + 1400]
        self.assertNotIn("gearshape.fill", header)
        self.assertIn('Text(L("显示、同步和诊断"))', header)
        self.assertIn(".layoutPriority(-1)", header, "窄时先截断副标题")

    def test_dark_segment_thumb_is_brighter(self):
        self.assertIn("dark: .white.opacity(0.30)", read("Design.swift"))


if __name__ == "__main__":
    unittest.main()
