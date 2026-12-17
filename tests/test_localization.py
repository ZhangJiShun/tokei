"""纯中文界面的格式化与打包护栏（ADR-003）。
本 fork 已按产品决策收敛为纯中文版本，移除了 en/fr/ja/ko `.lproj` 词表与设置里的语言切换项，
保留 `L(...)` / `Lingo.data(...)` 兼容入口以便未来同步上游代码。
这个文件守住四件事：
1. 不允许重新引入废弃的多语言 `.lproj` 词表；
2. 不带参数的 `L("…")` 里不允许残存 `%@` 占位符；
3. `Lingo` 格式化、中文数字单位与星期标签行为正确；
4. `package.sh` 只声明 `zh-Hans`，不再复制 `Localization/*.lproj`。"""
import pathlib, re, unittest
from _swift_harness import SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift

REPO = pathlib.Path(__file__).resolve().parents[1]
ROOT = REPO
SRC = REPO.joinpath("Tokei", "Sources", "Tokei")
RESOURCES = REPO.joinpath("Tokei", "Localization")
class ChineseOnlyLocalizationTests(unittest.TestCase):
    def test_no_multilingual_lproj_tables_remain(self):
        lprojs = sorted(RESOURCES.glob("*.lproj")) if RESOURCES.exists() else []
        self.assertEqual(lprojs, [], f"纯中文版本不应保留废弃多语言词表：{lprojs}")
    def test_plain_l_keys_carry_no_format_placeholder(self):
        """L("…") 不带参数时原样返回，里面写了 %@ 就会原样露在界面上。"""
        literal = re.compile(r'\bL\("((?:[^"\\]|\\.)*)"\)')
        for path in sorted(SRC.rglob("*.swift")):
            for hit in literal.finditer(path.read_text(encoding="utf-8")):
                self.assertNotIn("%@", hit.group(1), f"{path.name}: {hit.group(0)}")
    def test_settings_page_offers_no_language_switch(self):
        text = (SRC / "PanelView+Settings.swift").read_text(encoding="utf-8")
        for leftover in ("AppLanguage.allCases", "语言、字体"):
            self.assertNotIn(leftover, text)

    @skip_unless_macos_swift()
    def test_swift_lookup_and_number_formatting_checks_pass(self):
        files = [SRC / "L10n.swift", SRC / "Model.swift", SWIFT_TESTS_DIR / "LocalizationCheck.swift"]
        self.assertIn("localization checks passed", run_swift_check(files).stdout)
class BundleLanguageTests(unittest.TestCase):
    def test_package_script_declares_only_zh_hans(self):
        text = REPO.joinpath("Tokei", "package.sh").read_text(encoding="utf-8")
        self.assertIn("<array><string>zh-Hans</string></array>", text)
        self.assertNotIn("Localization/*.lproj", text)
