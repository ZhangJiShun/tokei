"""纯中文界面的格式化与打包护栏（ADR-003）。

本 fork 已按产品决策收敛为纯中文版本，移除了 en/fr/ja/ko `.lproj` 词表与设置里的语言切换项，
保留 `L(...)` / `L10n.data(...)` 兼容入口以便未来同步上游代码。

这里卡住四件事：
1. 不允许重新引入废弃的多语言 `.lproj` 词表；
2. 不带参数的 `L("…")` 里不允许残存 `%@` 占位符；
3. `L10n` 格式化、中文数字单位与星期标签行为正确；
4. `package.sh` 只声明 `zh-Hans`，不再复制 `Localization/*.lproj`。
"""
import re
import unittest
from pathlib import Path

from _swift_harness import SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "Tokei" / "Sources" / "Tokei"
RESOURCES = ROOT / "Tokei" / "Localization"


class LocalizationTests(unittest.TestCase):
    def test_no_multilingual_lproj_tables_remain(self):
        lprojs = sorted(RESOURCES.glob("*.lproj")) if RESOURCES.exists() else []
        self.assertEqual(lprojs, [], f"纯中文版本不应保留废弃多语言词表：{lprojs}")

    def test_keys_without_arguments_never_contain_placeholders(self):
        """不带参数的 L("…") 原样返回，写了 %@ 会直接露在界面上。"""
        for path in sorted(SRC.glob("*.swift")):
            src = path.read_text(encoding="utf-8")
            for m in re.finditer(r'\bL\("((?:[^"\\]|\\.)*)"\)', src):
                self.assertNotIn("%@", m.group(1), f"{path.name}: {m.group(0)}")

    def test_settings_has_no_language_picker(self):
        settings = (SRC / "PanelView+Settings.swift").read_text(encoding="utf-8")
        self.assertNotIn("AppLanguage.allCases", settings)
        self.assertNotIn("语言、字体", settings)

    @skip_unless_macos_swift()
    def test_the_swift_lookup_behaves(self):
        result = run_swift_check(
            [
                SRC / "L10n.swift",
                SRC / "Model.swift",
                SWIFT_TESTS_DIR / "LocalizationCheck.swift",
            ]
        )
        self.assertIn("localization checks passed", result.stdout)


class PackagingTests(unittest.TestCase):
    def test_the_app_bundle_ships_chinese_only(self):
        script = (ROOT / "Tokei" / "package.sh").read_text(encoding="utf-8")
        self.assertNotIn("Localization/*.lproj", script)
        self.assertIn("<array><string>zh-Hans</string></array>", script)


if __name__ == "__main__":
    unittest.main()
