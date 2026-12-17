from unittest import TestCase
from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift
# 用量汇总：周期显隐与合计由 Swift 检查程序执行
SUMMARY_SOURCES = [
    "Model", "L10n", "Design", "Skin", "SkinBackdrop", "SkinLayerBackdrop", "SkinScenes", "SkinSceneKit",
    "SkinSceneMonTue", "SkinSceneWedThu", "SkinSceneFriSatSun", "AccountQuotaLogic", "Motion",
    "PanelTypography", "UsageSummaryBuilder",
]
class SummaryBuilderSwiftTests(TestCase):
    @skip_unless_macos_swift()
    def test_period_visibility_and_totals_match_the_swift_builder(self):
        files = [SRC / f"{stem}.swift" for stem in SUMMARY_SOURCES]
        files.append(SWIFT_TESTS_DIR / "UsageSummaryBuilderCheck.swift")
        self.assertIn("usage summary builder checks passed", run_swift_check(files).stdout)
