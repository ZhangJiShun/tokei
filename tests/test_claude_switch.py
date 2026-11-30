import unittest

from _swift_harness import CORE_SRC, ROOT, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class ClaudeDesktopSwitcherTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_slice_save_clear_restore_backup_and_rollback(self):
        result = run_swift_check(
            [
                CORE_SRC / "AtomicFileStore.swift",
                CORE_SRC / "TokeiPaths.swift",
                CORE_SRC / "ClaudeDesktopSwitcher.swift",
                SWIFT_TESTS_DIR / "ClaudeDesktopSwitcherCheck.swift",
            ]
        )
        self.assertIn("claude desktop switcher checks passed", result.stdout)

    def test_account_sync_wires_hot_switch_and_auto_sheet_confirm(self):
        src = (SRC / "AccountSync.swift").read_text(encoding="utf-8")
        self.assertIn("ClaudeDesktopSwitcher.saveCurrent", src)
        self.assertIn("ClaudeDesktopSwitcher.restore", src)
        self.assertIn("ClaudeDesktopSwitcher.prepareCapture", src)
        self.assertIn("ClaudeDesktopSwitcher.rollback", src)
        self.assertIn("tryConfirmQuitSheet", src)
        self.assertIn("clickQuitSheetViaAX", src)
        self.assertIn("clickQuitSheetViaCuaDriver", src)
        self.assertIn("emailCopyRow", src)
        self.assertIn('L("复制邮箱")', src)
        self.assertIn('L("重新登录")', src)
        self.assertIn("AccountSync.shared", (SRC / "AccountsPageView.swift").read_text(encoding="utf-8"))
        # 保留原有会话同步脚本路径检查，不破坏安装包兼容
        self.assertIn('res + "/sync-claude-sessions"', src)
        # 禁止写入个人 ~/.agents/ 路径
        self.assertNotIn(".agents/", src)
        self.assertNotIn(".agents/", (CORE_SRC / "ClaudeDesktopSwitcher.swift").read_text(encoding="utf-8"))
        # 界面文案不使用“快照”等技术词
        code_only = "\n".join(line.split("//")[0] for line in src.splitlines())
        self.assertNotIn("快照", code_only)
        # 仍保持只在本地操作，不出现 /logout 请求
        self.assertNotIn("/logout", code_only)

    def test_tokei_paths_exposes_claude_switch_directories(self):
        src = (CORE_SRC / "TokeiPaths.swift").read_text(encoding="utf-8")
        self.assertIn("claudeDesktopAppSupportDir", src)
        self.assertIn("claudeSwitchVaultDir", src)
        self.assertIn("claudeSwitchBackupsDir", src)


if __name__ == "__main__":
    unittest.main()
