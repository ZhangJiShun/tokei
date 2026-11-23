import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "Tokei/Sources/Tokei"


class SkinScheduleTests(unittest.TestCase):
    @unittest.skipUnless(sys.platform == "darwin", "Native Swift app tests require macOS")
    def test_weekday_rotation_and_fixed_choice(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / "skin-check"
            subprocess.run(
                [
                    "swiftc",
                    "-parse-as-library",
                    "-module-name", "SkinScheduleCheck",
                    "-module-cache-path", str(Path(tmp) / "module-cache"),
                    str(SRC / "Skin.swift"),
                    str(SRC / "L10n.swift"),
                    str(SRC / "Model.swift"),
                    str(ROOT / "tests/swift/SkinScheduleCheck.swift"),
                    "-o", str(binary),
                ],
                check=True,
                cwd=ROOT,
            )
            result = subprocess.run([str(binary)], check=True, capture_output=True, text=True)
            self.assertIn("skin schedule checks passed", result.stdout)

    def test_panel_wires_skin_into_backdrop_and_settings(self):
        panel = "\n".join(p.read_text(encoding="utf-8") for p in sorted((SRC).glob("PanelView*.swift")))
        self.assertIn("skin: store.skin", panel)
        # 皮肤选择从下拉改成三张大卡 + 七日色块（SkinPicker），绑定的仍是同一个 skinChoice。
        self.assertIn("SkinPicker(selection: $skinChoice", panel)
        self.assertIn(".id(contentIdentity)", panel)
        main = (SRC / "main.swift").read_text(encoding="utf-8")
        self.assertIn(".NSCalendarDayChanged", main)


if __name__ == "__main__":
    unittest.main()
