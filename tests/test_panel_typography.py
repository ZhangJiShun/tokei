import re
import unittest

from _swift_harness import ROOT, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift

PANEL_FILES = [
    "PanelView.swift",
    "PanelView+ToolCards.swift",
    "PanelView+Tools.swift",
    "PanelView+Settings.swift",
    "PanelView+Actions.swift",
    "DashboardView.swift",
    "ProjectTrailView.swift",
    "QuotaHistoryView.swift",
    "Theme.swift",
    "LiquidGlass.swift",
    "Design.swift",
    "AccountQuotaCards.swift",
    "AccountSync.swift",
    "WrappedView.swift",
    "OverviewComponents.swift",
    "QuotaDial.swift",
    "StatusHoverCard.swift",
]


class PanelTypographyTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_two_bounded_font_sizes(self):
        result = run_swift_check(
            [
                SRC / "PanelTypography.swift",
                SRC / "L10n.swift",
                SWIFT_TESTS_DIR / "PanelTypographyCheck.swift",
            ]
        )
        self.assertIn("panel typography checks passed", result.stdout)

    def test_panel_numeric_fonts_use_the_shared_scale(self):
        raw_font = re.compile(r"\.font\(\.system\(size:\s*[0-9]")
        violations = []
        source_dir = ROOT / "Tokei/Sources/Tokei"
        for name in PANEL_FILES:
            for line_number, line in enumerate(
                (source_dir / name).read_text().splitlines(), start=1
            ):
                if raw_font.search(line):
                    violations.append(f"{name}:{line_number}")
        self.assertEqual([], violations, "unscaled panel fonts: " + ", ".join(violations))

    def test_setting_is_persistent_and_defaults_to_small(self):
        source = "\n".join(p.read_text() for p in sorted((ROOT / "Tokei/Sources/Tokei").glob("PanelView*.swift")))
        self.assertIn("@AppStorage(PanelFontSize.defaultsKey)", source)
        self.assertIn("PanelFontSize.small.rawValue", source)
        self.assertIn('settingsControlRow(L("字体大小"))', source)
        self.assertIn("selection: $panelFontSize", source)


if __name__ == "__main__":
    unittest.main()
