import unittest

from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift

TOKEI_SRC = SRC


class MiniPanelTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_mini_panel_rows_verdict_and_identity(self):
        result = run_swift_check(
            [
                # QuotaPace.duration 转发到 Fmt（在 Model.swift）
                TOKEI_SRC / "Model.swift",
                TOKEI_SRC / "L10n.swift",
                TOKEI_SRC / "QuotaPace.swift",
                TOKEI_SRC / "MiniPanel.swift",
                SWIFT_TESTS_DIR / "MiniPanelCheck.swift",
            ],
            module_name="MiniPanelCheck",
        )
        self.assertIn("mini panel checks passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
