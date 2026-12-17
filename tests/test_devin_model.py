from unittest import TestCase
from _swift_harness import ROOT, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift
# Devin 有两个互不相干的数据源：命令行的 token 账本和桌面端的额度库
class DevinModelSwiftTests(TestCase):
    @skip_unless_macos_swift()
    def test_devin_stat_decodes_token_ledger_and_quota_separately(self):
        files = [SRC / "Model.swift", SRC / "L10n.swift", SWIFT_TESTS_DIR / "DevinUsageModelCheck.swift"]
        self.assertIn("devin usage model checks passed", run_swift_check(files).stdout)
    def test_devin_model_never_fills_one_half_from_the_other(self):
        text = (ROOT / "Tokei/Sources/Tokei/Model.swift").read_text(encoding="utf-8")
        begin = text.index("struct DevinReport")
        stat_body = text[begin:text.index("struct UsageSnapshot", begin)]
        for key in ("forKey: .periods", "forKey: .quotaSnapshot"):
            self.assertIn(key, stat_body)
        # 缺哪一半就解码成空，不拿另一半顶上
        self.assertNotIn("quota.ranges", stat_body)
