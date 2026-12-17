from unittest import TestCase
from _swift_harness import ROOT, SRC, SWIFT_TESTS_DIR, SYNC_SOURCES, run_swift_check, skip_unless_macos_swift
# 豆包 Work 的数据模型：解码、多端同步合并、零周期汇总由 Swift 检查程序跑；额度叫法用源码断言守住
class DoubaoWorkSwiftTests(TestCase):
    MODEL_FILES = ("Model.swift", "DashboardModels.swift", "L10n.swift", "Design.swift", "Skin.swift",
                   "SkinBackdrop.swift", "SkinLayerBackdrop.swift", "SkinScenes.swift", "SkinSceneKit.swift",
                   "SkinSceneMonTue.swift", "SkinSceneWedThu.swift", "SkinSceneFriSatSun.swift",
                   "AccountQuotaLogic.swift", "Motion.swift", "PanelTypography.swift",
                   "UsageSummaryBuilder.swift", "UsageCardOrdering.swift")
    @skip_unless_macos_swift("Swift/AppKit requires macOS")
    def test_decode_sync_deduplication_and_zero_period_summary(self):
        files = [SRC / name for name in self.MODEL_FILES] + SYNC_SOURCES + [SWIFT_TESTS_DIR / "DoubaoWorkCheck.swift"]
        output = run_swift_check(files, extra_flags=("-j", "1")).stdout
        self.assertIn("Doubao Work decoding, sync union and zero-period summary checks passed", output)
    # 额度叫法和 Claude / Codex 共用一套；已连接但读数过期时不能显示成「没连接」
    def test_quota_wording_and_stale_reading_follow_the_other_tools(self):
        read = lambda name: (SRC / name).read_text(encoding="utf-8")
        model, dial, dynamic = read("Model.swift"), read("QuotaDialModel.swift"), read("MenuBarDynamic.swift")
        panel = "\n".join(path.read_text(encoding="utf-8") for path in sorted(SRC.glob("PanelView*.swift")))
        for retired in ("当前时段额度", "7 天额度"):
            self.assertNotIn(retired, model)
        expectations = {
            "模型里的窗口名": (model, 'window_type == 1 ? "5h" : L("周")', True),
            "通用窗口读数认识豆包": (dial, 'case "doubaowork":', True),
            "过期读数保留并标过期": (dial, "stale: !q.isFresh()", True),
            "悬停和菜单栏没有自拼窗口": (dynamic, 'id: "doubao\\(', False),
            "菜单栏用统一的额度说明": (dynamic, "doubaoQuotaNote", True),
            "总览详情的窗口标题": (panel, 'window.window_type == 1 ? L("5h 剩余") : L("周 剩余")', True),
        }
        for label, (text, needle, present) in expectations.items():
            with self.subTest(label):
                self.assertEqual(needle in text, present)
