import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "Tokei" / "Sources" / "Tokei"


class LiquidDarkSurfaceTests(unittest.TestCase):
    def test_views_never_use_raw_glass_surface(self):
        """深色下白玻璃层层叠会把面板提灰（2026-11-30 用户两次指出卡片、筛选胶囊发白）。
        视图里只许用分层后的底：内容卡片 `LiquidContentSurface`、分段槽 `LiquidTrackSurface`、
        单独小控件 `LiquidControlSurface`；`LiquidGlassSurface` 只在 LiquidGlass.swift 里给这几个当浅色底。"""
        offenders = []
        for path in sorted(SRC.glob("*.swift")):
            if path.name == "LiquidGlass.swift":
                continue
            for no, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
                if re.search(r"\bLiquidGlassSurface\s*\(", line):
                    offenders.append(f"{path.name}:{no}")
        self.assertEqual(offenders, [], "改用 LiquidContentSurface / LiquidTrackSurface / LiquidControlSurface："
                         + ", ".join(offenders))

    def test_layered_surfaces_have_dark_branch(self):
        """三种分层底都要有深色分支，浅色退回原玻璃面（浅色观感不变）。"""
        text = (SRC / "LiquidGlass.swift").read_text(encoding="utf-8")
        for name in ("LiquidContentSurface", "LiquidTrackSurface", "LiquidControlSurface"):
            start = text.index(f"struct {name}")
            body = text[start:text.index("\n}\n", start)]
            self.assertIn("scheme == .dark", body, name)
            self.assertIn("LiquidGlassSurface(", body, name)


if __name__ == "__main__":
    unittest.main()
