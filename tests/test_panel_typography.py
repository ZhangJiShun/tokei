import re
import unittest

from _swift_harness import ROOT, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift

# Non-panel files allowed to use fixed system font sizes (fullscreen overlays, status bar strip,
# standalone notification HUD, and app-icon offscreen renderer). Every other Swift file under
# Tokei/Sources/Tokei/ is automatically enforced to use Theme.fontSize(...).
NON_PANEL_FIXED_FONT_FILES = {
    "AppShotHarness.swift",
    "KeyboardLock.swift",
    "MenuBarIdle.swift",
    "SitReminder.swift",
    "WipeScreen.swift",
}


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
        for path in sorted(source_dir.glob("*.swift")):
            if path.name in NON_PANEL_FIXED_FONT_FILES:
                continue
            for line_number, line in enumerate(
                path.read_text(encoding="utf-8").splitlines(), start=1
            ):
                if raw_font.search(line.split("//")[0]):
                    violations.append(f"{path.name}:{line_number}")
        self.assertEqual([], violations, "unscaled panel fonts: " + ", ".join(violations))

    def test_setting_is_persistent_and_defaults_to_small(self):
        source = "\n".join(p.read_text() for p in sorted((ROOT / "Tokei/Sources/Tokei").glob("PanelView*.swift")))
        self.assertIn("@AppStorage(PanelFontSize.defaultsKey)", source)
        self.assertIn("PanelFontSize.small.rawValue", source)
        self.assertIn('settingsControlRow(L("字体大小"))', source)
        self.assertIn("selection: $panelFontSize", source)


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
