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


class PanelFontScaleTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_font_size_choices_are_bounded(self):
        result = run_swift_check(
            [
                SRC / "PanelTypography.swift",
                SRC / "L10n.swift",
                SWIFT_TESTS_DIR / "PanelTypographyCheck.swift",
            ]
        )
        self.assertIn("panel typography checks passed", result.stdout)

    def test_no_raw_fixed_font_sizes_outside_the_allowlist(self):
        violations = []
        source_dir = ROOT.joinpath("Tokei", "Sources", "Tokei")
        raw_font = re.compile(r"\.font\(\.system\(size:\s*\d")
        checked = [p for p in sorted(source_dir.glob("*.swift")) if p.name not in NON_PANEL_FIXED_FONT_FILES]
        for path in checked:
            rows = path.read_text(encoding="utf-8").splitlines()
            violations += [f"{path.name}:{n}" for n, row in enumerate(rows, 1) if raw_font.search(row.split("//")[0])]
        self.assertFalse(violations, "unscaled panel fonts: " + ", ".join(violations))

    def test_font_size_setting_persists_with_small_default(self):
        parts = sorted((ROOT / "Tokei/Sources/Tokei").glob("PanelView*.swift"))
        source = "\n".join(p.read_text() for p in parts)
        for needle in ("@AppStorage(TextScaleChoice.defaultsKey)", "TextScaleChoice.small.rawValue",
                       'settingsControlRow(L("字体大小"))', "selection: $panelFontSize"):
            self.assertIn(needle, source)


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
