import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "Tokei" / "Sources" / "Tokei"


def read(name):
    if name == "PanelView.swift":
        return "\n".join(p.read_text(encoding="utf-8") for p in sorted((SRC).glob("PanelView*.swift")))
    return (SRC / name).read_text(encoding="utf-8")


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
        self.assertIn("ForEach(Array(tool.windows.enumerated())", dial)
        self.assertIn("windowStatus(w, now: now)", dial)
        self.assertIn('Text(L("已重置"))', dial, "没有结论的窗口：已重置也要写出来")
        self.assertIn(".fill(dialColor(w, tool: tool.tint))", dial, "圆点沿用窗口色")

    def test_dial_legend_lives_in_an_info_icon_not_on_the_whole_dial(self):
        panel, dial = read("PanelView.swift"), read("QuotaDial.swift")
        self.assertNotIn('.tip(L("表盘：外圈刻度', panel, "不再整块表盘挂提示")
        self.assertIn('.iconTip(L("表盘：\\n外圈刻度', dial)
        self.assertIn('Image(systemName: "info.circle")', dial)

    def test_settings_header_has_no_gear_tile_and_one_line_title(self):
        panel = read("PanelView.swift")
        start = panel.index("var settingsHeader: some View {")
        header = panel[start:start + 1400]
        self.assertNotIn("gearshape.fill", header)
        self.assertNotIn("显示、同步和诊断", header, "副标题已去掉：「大」字号下和 GitHub 按钮、版本标签挤不下")
        self.assertIn("Updater.releaseTag", header, "版本号完整保留")

    def test_small_text_bugs_found_on_a_real_run(self):
        """真机逐页点检发现的几处小问题，各留一条守卫。"""
        over, panel = read("OverviewComponents.swift"), read("PanelView.swift")
        self.assertIn("filter { $0.percent > 0 }", over, "四舍五入为 0% 的图例项不显示")
        for name in ("PanelView.swift", "UsageShareImage.swift"):
            self.assertNotIn('label: "Cache Hit"', read(name), "中文界面里不能硬编码英文")
        self.assertNotIn('sessions")', read("ProjectTrailView.swift"), "项目页的会话数走 L()")
        self.assertIn('L("%@ 个会话"', read("ProjectTrailView.swift"))
        wrapped = read("WrappedView.swift") + "\n" + read("DashboardModels.swift")
        self.assertIn("peakDate(d.busiest.date)", wrapped, "峰值日和巅峰日同一种日期写法")
        self.assertIn("readableProjects(p.projects)", wrapped, "巅峰日不展示原始会话 ID")
        self.assertIn("if let tokens, let template = tokens_template {\n            return L(template, Fmt.human(tokens))", wrapped,
                      "成就里的数字和回顾大数字走同一个 Fmt.human，四舍五入一致")
        self.assertIn('(\\\\d) (亿|万)', wrapped, "没有原始数的老缓存：至少去掉数字和单位之间的空格")
        self.assertIn('L("复制本页图")', panel, "相机按钮的提示要说清复制什么")
        # 工具行展开后，相机在详情顶部右侧，行头不为它让位（否则点开时金额会被挤左）
        overview = read("OverviewComponents.swift")
        self.assertNotIn("Color.clear.frame(width: 22, height: 1)", overview, "行头不再给相机留位置")
        self.assertIn(".padding(.top, hasCopy ? 24 : 0)", overview, "相机在详情区顶部单占一条")
        self.assertIn('("gemini", "Gemini / Antigravity", Theme.gemini', panel, "Antigravity 字样保留（显示卡片的药丸标签）")
        self.assertIn("表盘：\\n外圈刻度", read("QuotaDial.swift"), "ⓘ 提示分行，不在词中间断开")

    def test_copy_page_image_captures_the_live_page(self):
        """相机按钮截的是面板当前这一页的完整内容（不再另画一套总览图）。"""
        panel = read("PanelView.swift")
        share = read("PageShareImage.swift")
        self.assertIn("PageShareImage.copy(host: host, store: store, context: context)", panel)
        self.assertIn("if mode != .settings {", panel, "设置页没有可分享内容，相机按钮隐藏；工具页（2026-11-09 起）要显示")
        self.assertIn(".environment(\\.maskPersonalInfo, store.captureMode)", panel, "截图瞬间邮箱打码")
        self.assertIn("documentView", share, "取滚动区的完整内容，没滚出来的部分也在")
        self.assertIn("doc.cacheDisplay(in: r, to: rep)", share, "内容取自真实面板视图，数据已加载（按分享图倍数截）")
        self.assertIn("PanelBackdrop(tint: context.tint, opaqueBase: true, skin: SkinRuntime.current)", share,
                      "真实毛玻璃截不下来，另画不透明近似底")
        self.assertIn("PanelBrandLabel()", panel, "头部品牌标识和面板共用同一个视图")
        self.assertNotIn("CaptureHeightKey", panel, "不再靠 SwiftUI 报高度（真实窗口里读不到）")

    def test_dark_segment_thumb_is_brighter(self):
        self.assertIn("dark: .white.opacity(0.30)", read("Design.swift"))

    def test_followups_from_the_second_live_check(self):
        """装机后真机复核发现的三处遗留。"""
        self.assertIn('cost.components(separatedBy: " + ")', read("OverviewComponents.swift"),
                      "头卡成本：人民币放第二行，别把总量数字挤成「212…」")
        wrapped = read("WrappedView.swift") + "\n" + read("DashboardModels.swift")
        self.assertIn('#"\\d{4}-\\d{2}-\\d{2}"#', wrapped, "巅峰日：名字里夹着日期的也不展示")
        self.assertIn('#"\\d{10,}"#', wrapped, "巅峰日：连续 10 位以上数字的不展示")
        self.assertIn("projects.filter { !Self.isTemporary($0.path) }", read("ProjectTrailView.swift"),
                      "页脚的项目数只算可见的")

    def test_same_name_projects_show_the_parent_folder(self):
        """同名项目才在名字后追加灰色的上级目录名；美元加人民币的次段降色，并有悬停说明。"""
        project = read("ProjectTrailView.swift")
        self.assertIn("parentFolderName", project)
        self.assertIn("duplicateNames", project)
        self.assertIn("moneyText(", read("Design.swift"))
        self.assertIn("moneyText(", read("DashboardView.swift"))
        self.assertIn("moneyText(", project)
        self.assertIn('"美元与人民币各自计价，不折算"', (SRC.parent.parent / "Localization" / "en.lproj" / "Localizable.strings").read_text(),
                      "悬停说明的词条要在 en 词表里")


if __name__ == "__main__":
    unittest.main()
