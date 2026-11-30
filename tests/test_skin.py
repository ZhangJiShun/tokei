import unittest

from _swift_harness import ROOT, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class SkinScheduleTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_weekday_rotation_and_fixed_choice(self):
        result = run_swift_check(
            [
                SRC / "Skin.swift",
                SRC / "L10n.swift",
                SRC / "Model.swift",
                SWIFT_TESTS_DIR / "SkinScheduleCheck.swift",
            ],
            module_name="SkinScheduleCheck",
        )
        self.assertIn("skin schedule checks passed", result.stdout)

    def test_panel_wires_skin_into_backdrop_and_settings(self):
        panel = "\n".join(p.read_text(encoding="utf-8") for p in sorted((SRC).glob("PanelView*.swift")))
        self.assertIn("skin: store.skin", panel)
        # 皮肤选择从下拉改成三张大卡 + 七日色块（SkinPicker），绑定的仍是同一个 skinChoice。
        self.assertIn("SkinPicker(selection: $skinChoice", panel)
        self.assertIn(".id(contentIdentity)", panel)
        main = (SRC / "AppDelegate.swift").read_text(encoding="utf-8")
        self.assertIn(".NSCalendarDayChanged", main)


if __name__ == "__main__":
    unittest.main()
