import unittest

from _swift_harness import ROOT, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class DevinUsageModelTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_devin_stat_decodes_tokens_and_quota_independently(self):
        result = run_swift_check(
            [
                SRC / "Model.swift",
                SRC / "L10n.swift",
                SWIFT_TESTS_DIR / "DevinUsageModelCheck.swift",
            ]
        )
        self.assertIn("devin usage model checks passed", result.stdout)

    def test_the_two_devin_sources_stay_separate_in_the_model(self):
        """CLI 的 token 和桌面端的额度是两个互不相干的库，模型上也不能互相兜底。"""
        source = (ROOT / "Tokei/Sources/Tokei/Model.swift").read_text()
        start = source.index("struct DevinStat")
        body = source[start:source.index("struct Usage", start)]

        self.assertIn("forKey: .ranges", body)
        self.assertIn("forKey: .quota", body)
        # 任何一半缺席都解码成空，而不是拿另一半顶上
        self.assertNotIn("quota.ranges", body)


if __name__ == "__main__":
    unittest.main()
