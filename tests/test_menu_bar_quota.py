from unittest import TestCase
from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift
# 菜单栏额度来源：Codex 5h 默认不占位，要用户选了才出现，且不影响周额度
QUOTA_SOURCE_FILES = ("Model", "L10n", "Design", "Skin", "AccountQuotaLogic", "Motion", "PanelTypography",
                      "SubscriptionQuotaState", "MenuBarQuota", "ToolActivity")
class MenuBarQuotaSwiftTests(TestCase):
    @skip_unless_macos_swift()
    def test_codex_5h_menu_bar_source_needs_opt_in_and_leaves_weekly_alone(self):
        files = [SRC / f"{stem}.swift" for stem in QUOTA_SOURCE_FILES]
        files.append(SWIFT_TESTS_DIR / "MenuBarQuotaSourceCheck.swift")
        result = run_swift_check(files, module_name="MenuBarQuotaCheck")
        self.assertIn("menu bar quota source checks passed", result.stdout)
