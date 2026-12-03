"""日报「今天共 N 条」旁的分类比例条（2026-12-03 用户选定方案 C）。

用户先反馈绿色段偏上，又在效果图上看到「有的上凸、有的下凸」。逐像素量过各段上下边其实同一行，
是错觉：旧版段间 2pt 白缝把短段框成独立小块，亮色边缘显胀、深色显收。方案 C：色段无缝相接、
整条统一描 1 物理像素淡边 + 顶部淡高光、起止落在整物理像素、最小宽度 6pt，高度保持 7pt。
"""
import unittest

from _swift_harness import CORE_SRC, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class CategoryBarTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_layout_rules(self):
        result = run_swift_check([CORE_SRC / "CategoryBarLayout.swift", SWIFT_TESTS_DIR / "CategoryBarCheck.swift"])
        self.assertIn("category bar checks passed", result.stdout)

    def test_core_constants(self):
        core = (CORE_SRC / "CategoryBarLayout.swift").read_text(encoding="utf-8")
        self.assertIn("public static let segmentGap: Double = 0", core, "方案 C 段间无缝，不能加回白缝")
        self.assertIn("public static let height: Double = 7", core, "条高保持 7pt")
        self.assertIn("public static let minSegmentWidth: Double = 6", core)

    def test_view_draws_one_unified_bar(self):
        page = (SRC / "NewsPageView.swift").read_text(encoding="utf-8")
        view = page[page.index("private struct CategoryRatioBar"):page.index("struct NewsPageView: View {")]
        self.assertIn("CategoryBar.segments(", view, "排位必须走 TokeiCore 的 CategoryBar（有单测），不要在视图里另算")
        self.assertIn("CategoryBar.pixelSnapOffset(", view, "整条起点要对齐物理像素，避免交界糊出浅色竖缝")
        self.assertIn("@Environment(\\.displayScale)", view)
        self.assertIn(".clipShape(Capsule())", view, "整条一起裁成胶囊")
        self.assertIn("Capsule().strokeBorder(Self.rim, lineWidth: 1 / CGFloat(scale))", view, "整条统一描 1 物理像素淡边")
        self.assertIn("Theme.trackFill", view, "垫底轨：筛选时其它段变淡，整条形状仍完整")
        self.assertIn("LinearGradient", view, "顶部淡高光")
        self.assertNotIn("HStack(spacing: 2)", view, "不能加回段间 2pt 白缝")
        overview = page[page.index("private func categoryOverview"):page.index("private func chips")]
        self.assertIn("CategoryRatioBar(counts: counts, activeFilter: activeFilter)", overview)
        self.assertNotIn("HStack(spacing: 2)", overview, "旧版白缝写法不能回来")


if __name__ == "__main__":
    unittest.main()
