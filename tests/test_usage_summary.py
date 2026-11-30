import unittest

from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift

TOKEI_SRC = SRC


class UsageSummaryBuilderTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_summary_builder_period_visibility_and_totals(self):
        result = run_swift_check(
            [
                TOKEI_SRC / "Model.swift",
                TOKEI_SRC / "L10n.swift",
                TOKEI_SRC / "Design.swift",
                TOKEI_SRC / "Skin.swift",
                TOKEI_SRC / "SkinBackdrop.swift",
                TOKEI_SRC / "SkinLayerBackdrop.swift",
                TOKEI_SRC / "SkinScenes.swift",
                TOKEI_SRC / "SkinSceneKit.swift",
                TOKEI_SRC / "SkinSceneMonTue.swift",
                TOKEI_SRC / "SkinSceneWedThu.swift",
                TOKEI_SRC / "SkinSceneFriSatSun.swift",
                TOKEI_SRC / "AccountQuotaLogic.swift",
                TOKEI_SRC / "Motion.swift",
                TOKEI_SRC / "PanelTypography.swift",
                TOKEI_SRC / "UsageSummaryBuilder.swift",
                TOKEI_SRC / "UsageShareImage.swift",
                SWIFT_TESTS_DIR / "UsageSummaryBuilderCheck.swift",
            ]
        )
        self.assertIn("usage summary builder checks passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
