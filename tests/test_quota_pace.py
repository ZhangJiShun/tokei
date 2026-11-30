import unittest

from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class QuotaPaceTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_pace_derivation(self):
        result = run_swift_check(
            [
                SRC / "QuotaPace.swift",
                # QuotaPace.duration 转发到 Fmt.span（时长写法只有一处）
                SRC / "Model.swift",
                SRC / "L10n.swift",
                SWIFT_TESTS_DIR / "QuotaPaceCheck.swift",
            ]
        )
        self.assertIn("quota pace checks passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
