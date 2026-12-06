import re
import unittest

from _swift_harness import CORE_SRC, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class KeyboardLockSettingsTests(unittest.TestCase):
    def test_auto_unlock_defaults_to_two_minutes_with_2_5_10_choices(self):
        lock = (SRC / "KeyboardLock.swift").read_text()
        prefs = (CORE_SRC / "AppPreferences.swift").read_text()
        self.assertIn('keyboardLockMinutes = PrefKey("keyboardLockMinutes", default: 2)', prefs)
        self.assertIn("static let defaultMinutes = AppPreferences.keyboardLockMinutes.defaultValue", lock)
        self.assertIn("static let minuteChoices = [2, 5, 10]", lock)
        self.assertIn("return v > 0 ? v : defaultMinutes", lock)
        panel = "\n".join(p.read_text(encoding="utf-8") for p in sorted((SRC).glob("PanelView*.swift")))
        self.assertIn("keyboardLockMinutes = KeyboardLock.defaultMinutes", panel)
        self.assertIn("KeyboardLock.minuteChoices.map", panel)
        self.assertFalse(re.search(r"\[5, 10, 20\]", panel), "旧的 5 / 10 / 20 选项不该再出现")

    def test_screen_changes_are_observed_and_removed(self):
        source = (SRC / "KeyboardLock.swift").read_text()
        self.assertIn("didChangeScreenParametersNotification", source)
        self.assertIn("removeObserver", source)

    @skip_unless_macos_swift()
    def test_system_event_tap_consumes_events_and_keyboard_lock_decisions(self):
        result = run_swift_check(
            [
                SRC / "L10n.swift",
                SRC / "KeyboardLock.swift",
                SWIFT_TESTS_DIR / "SystemEventTapCheck.swift",
            ]
        )
        self.assertIn("system event tap and keyboard lock checks passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
