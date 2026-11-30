import re
import unittest
from pathlib import Path

SRC = Path(__file__).resolve().parents[1] / "Tokei" / "Sources" / "Tokei"
CORE_SRC = Path(__file__).resolve().parents[1] / "Tokei" / "Sources" / "TokeiCore"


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


if __name__ == "__main__":
    unittest.main()
