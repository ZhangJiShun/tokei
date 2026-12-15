import unittest

from _swift_harness import (
    ROOT,
    SRC,
    SWIFT_TESTS_DIR,
    SYNC_SOURCES,
    run_swift_check,
    skip_unless_macos_swift,
    typecheck_swift,
)


class ProviderQuotaModelTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_swift_model_decodes_provider_quota(self):
        result = run_swift_check(
            [
                SRC / "Model.swift",
                SRC / "L10n.swift",
                SWIFT_TESTS_DIR / "ProviderQuotaModelCheck.swift",
            ]
        )
        self.assertIn("provider quota model checks passed", result.stdout)

    @skip_unless_macos_swift()
    def test_fmt_local_time_and_remaining(self):
        result = run_swift_check(
            [
                SRC / "L10n.swift",
                SRC / "Model.swift",
                SWIFT_TESTS_DIR / "FmtTimeCheck.swift",
            ]
        )
        self.assertIn("fmt time checks passed", result.stdout)

    def test_codex_reset_cards_no_longer_pin_beijing_time(self):
        source = "\n".join(p.read_text(encoding="utf-8") for p in sorted((ROOT / "Tokei/Sources/Tokei").glob("PanelView*.swift")))
        self.assertNotIn("北京时间", source)
        self.assertNotIn("beijingTime", source)

    def test_gemini_card_requires_selected_range_usage(self):
        source = "\n".join(p.read_text(encoding="utf-8") for p in sorted((ROOT / "Tokei/Sources/Tokei").glob("PanelView*.swift")))
        start = source.index('ToolCardItem(id: "gemini"')
        end = source.index('ToolCardItem(id: "cursor"', start)
        gemini_card = source[start:end]

        self.assertIn("active: geminiRange.hasUsage", gemini_card)
        self.assertNotIn("antigravity.available", gemini_card)
        self.assertNotIn("displayRange", source)

    def test_cursor_card_requires_selected_range_usage(self):
        source = "\n".join(p.read_text(encoding="utf-8") for p in sorted((ROOT / "Tokei/Sources/Tokei").glob("PanelView*.swift")))
        start = source.index('ToolCardItem(id: "cursor"')
        end = source.index('ToolCardItem(id: "zed"', start)
        cursor_card = source[start:end]

        self.assertIn("active: cursorUsage.totalTokens > 0 || cursorUsage.requests > 0", cursor_card)
        self.assertNotIn("u.cursor.available", cursor_card)

    @skip_unless_macos_swift()
    def test_sync_manager_provider_config_typechecks(self):
        typecheck_swift(
            [
                SRC / "Model.swift",
                SRC / "DashboardModels.swift",
                SRC / "L10n.swift",
                *SYNC_SOURCES,
                SWIFT_TESTS_DIR / "SyncManagerProviderConfigTypes.swift",
            ]
        )


if __name__ == "__main__":
    unittest.main()
