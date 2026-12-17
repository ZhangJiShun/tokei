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


def panel_source():
    folder = ROOT / "Tokei/Sources/Tokei"
    return "\n".join(path.read_text(encoding="utf-8") for path in sorted(folder.glob("PanelView*.swift")))


def card_body(source, first, following):
    begin = source.index('card("%s"' % first)
    return source[begin:source.index('card("%s"' % following, begin)]


class ProviderQuotaPanelTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_provider_quota_model_decodes_in_swift(self):
        result = run_swift_check(
            [
                SRC / "Model.swift",
                SRC / "L10n.swift",
                SWIFT_TESTS_DIR / "ProviderQuotaModelCheck.swift",
            ]
        )
        self.assertIn("provider quota model checks passed", result.stdout)

    @skip_unless_macos_swift()
    def test_local_time_and_remaining_formatting(self):
        result = run_swift_check(
            [
                SRC / "L10n.swift",
                SRC / "Model.swift",
                SWIFT_TESTS_DIR / "FmtTimeCheck.swift",
            ]
        )
        self.assertIn("fmt time checks passed", result.stdout)

    def test_reset_cards_do_not_hardcode_beijing_time(self):
        for banned in ("北京时间", "beijingTime"):
            self.assertNotIn(banned, panel_source())

    def test_gemini_card_needs_usage_in_selected_range(self):
        body = card_body(panel_source(), "gemini", "cursor")
        self.assertIn("active: geminiR.hasUsage", body)
        self.assertNotIn("antigravity.available", body)
        self.assertNotIn("displayRange", panel_source())

    def test_cursor_card_needs_usage_in_selected_range(self):
        body = card_body(panel_source(), "cursor", "zed")
        self.assertIn("active: cursorUse.totalTokens > 0 || cursorUse.requestCount > 0", body)
        self.assertNotIn("u.cursor.available", body)

    @skip_unless_macos_swift()
    def test_provider_config_in_sync_manager_typechecks(self):
        typecheck_swift(
            [
                SRC / "Model.swift",
                SRC / "DashboardModels.swift",
                SRC / "L10n.swift",
                *SYNC_SOURCES,
                SWIFT_TESTS_DIR / "SyncManagerProviderConfigTypes.swift",
            ]
        )


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
