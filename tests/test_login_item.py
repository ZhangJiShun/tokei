from unittest import TestCase
from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift
# 登录项：注册意图与修复，由 Swift 检查程序执行，这里只确认它报告通过
class LoginItemTests(TestCase):
    SOURCES = ("LoginItemManager.swift", "L10n.swift")
    @skip_unless_macos_swift()
    def test_registration_intent_and_repair_checks_pass(self):
        files = [SRC / name for name in self.SOURCES]
        files.append(SWIFT_TESTS_DIR / "LoginItemManagerCheck.swift")
        result = run_swift_check(files, frameworks=("Combine", "ServiceManagement"))
        self.assertIn("login item manager checks passed", result.stdout)
