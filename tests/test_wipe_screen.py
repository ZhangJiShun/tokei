import unittest

from _swift_harness import ROOT, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class WipeScreenTests(unittest.TestCase):
    def test_screen_changes_are_observed_and_removed(self):
        source = (SRC / "WipeScreen.swift").read_text()
        self.assertIn("didChangeScreenParametersNotification", source)
        self.assertIn("removeObserver", source)

    @skip_unless_macos_swift()
    def test_screen_layout_selection(self):
        result = run_swift_check([SRC / "FullscreenCoverWindow.swift", SWIFT_TESTS_DIR / "FullscreenCoverWindowCheck.swift"])
        self.assertIn("screen layout checks passed", result.stdout)

    @skip_unless_macos_swift()
    def test_restore_rules(self):
        result = run_swift_check(
            [
                SRC / "WipeScreenGuard.swift",
                SWIFT_TESTS_DIR / "WipeScreenGuardCheck.swift",
            ]
        )
        self.assertIn("wipe screen guard checks passed", result.stdout)

    def test_wipe_screen_is_wired_in_and_never_prompts_for_permission(self):
        wipe = (SRC / "WipeScreen.swift").read_text()
        # 键盘只有已授权时才拦；没授权就只黑屏，不弹授权框
        self.assertIn("if AXIsProcessTrusted() { installKeyboardTap() }", wipe)
        self.assertNotIn("NSAlert", wipe)
        # 黑屏期间不让显示器空闲睡眠，恢复时释放
        self.assertIn(".idleDisplaySleepDisabled", wipe)
        self.assertIn("endActivity", wipe)
        # 不能调用系统的隐藏 / 显示指针：后台应用调用它既藏不住，又会让恢复后指针十几二十秒不出现
        code = "\n".join(l for l in wipe.splitlines() if not l.strip().startswith("//"))
        self.assertNotIn("CGDisplayHideCursor", code)
        self.assertNotIn("CGDisplayShowCursor", code)
        # 点击被遮罩吃掉，不穿透到后面的应用
        self.assertIn("return nil", wipe)
        # 保护期、阈值都来自纯逻辑
        self.assertIn("WipeScreenGuard(", wipe)
        panel = "\n".join(p.read_text(encoding="utf-8") for p in sorted((SRC).glob("PanelView*.swift")))
        # 标题栏的擦屏幕按钮已收进「快捷」弹层（QuickTile），工具页也有「开始」按钮
        quick = (SRC / "BrightnessPopover.swift").read_text()
        self.assertIn('QuickTile(icon: "display"', quick)
        self.assertIn("store.wipeScreen.start()", quick)
        self.assertIn("store.wipeScreen.start()", panel)
        self.assertIn("WipeScreenGuard.minuteChoices", panel)
        main = (SRC / "AppStore.swift").read_text()
        # 和清洁键盘互斥，双向
        self.assertIn("wipeScreen.isBlocked = { [weak self] in self?.keyboardLock.locked", main)
        self.assertIn("keyboardLock.isBlocked = { [weak self] in self?.wipeScreen.active", main)
        self.assertIn("guard !locked, !isBlocked()", (SRC / "KeyboardLock.swift").read_text())


if __name__ == "__main__":
    unittest.main()
