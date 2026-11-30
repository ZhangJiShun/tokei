import unittest

from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift

TOKEI_SRC = SRC


class MenuBarQuotaSourceTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_codex_5h_source_is_opt_in_and_does_not_disturb_weekly(self):
        result = run_swift_check(
            [
                TOKEI_SRC / "Model.swift",
                TOKEI_SRC / "L10n.swift",
                TOKEI_SRC / "Design.swift",
                TOKEI_SRC / "Skin.swift",
                TOKEI_SRC / "AccountQuotaLogic.swift",
                TOKEI_SRC / "Motion.swift",
                TOKEI_SRC / "PanelTypography.swift",
                TOKEI_SRC / "SubscriptionQuotaState.swift",
                TOKEI_SRC / "MenuBarQuota.swift",
                TOKEI_SRC / "ToolActivity.swift",
                SWIFT_TESTS_DIR / "MenuBarQuotaSourceCheck.swift",
            ],
            module_name="MenuBarQuotaCheck",
        )
        self.assertIn("menu bar quota source checks passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
