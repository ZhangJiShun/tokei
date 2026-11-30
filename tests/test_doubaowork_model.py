import tempfile
import unittest
from pathlib import Path

from _swift_harness import ROOT, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class DoubaoWorkModelTests(unittest.TestCase):
    @skip_unless_macos_swift("Swift/AppKit requires macOS")
    def test_decode_sync_deduplication_and_native_share(self):
        with tempfile.TemporaryDirectory(prefix="tokei-doubao-native-") as tmp:
            sources = [SRC / name for name in (
                "Model.swift", "DashboardModels.swift", "L10n.swift", "Design.swift", "Skin.swift", "SkinBackdrop.swift", "SkinLayerBackdrop.swift", "SkinScenes.swift", "SkinSceneKit.swift", "SkinSceneMonTue.swift", "SkinSceneWedThu.swift", "SkinSceneFriSatSun.swift", "AccountQuotaLogic.swift", "Motion.swift",
                "PanelTypography.swift",
                "UsageSummaryBuilder.swift", "UsageShareImage.swift", "UsageCardOrdering.swift", "SyncManager.swift",
            )]
            sources.append(SWIFT_TESTS_DIR / "DoubaoWorkCheck.swift")
            image = Path(tmp) / "card.png"
            result = run_swift_check(
                sources,
                args=(str(image),),
                extra_flags=("-j", "1"),
            )
            self.assertIn("Doubao Work decoding, sync union, zero-period sharing and native PNG checks passed", result.stdout)
            self.assertEqual(image.read_bytes()[:8], b"\x89PNG\r\n\x1a\n")

    def test_quota_wording_and_stale_reading_follow_the_other_tools(self):
        """豆包额度和 Claude / Codex 用同一套窗口叫法与同一条悬停/菜单栏路径；已连接但读数过期不能说成「没连接」。"""
        model = (SRC / "Model.swift").read_text()
        dial = (SRC / "QuotaDialModel.swift").read_text()
        dynamic = (SRC / "MenuBarDynamic.swift").read_text()
        panel = "\n".join(p.read_text(encoding="utf-8") for p in sorted((SRC).glob("PanelView*.swift")))
        for gone in ("当前时段额度", "7 天额度"):
            self.assertNotIn(gone, model)
        self.assertIn('window_type == 1 ? "5h" : L("周")', model)
        # 窗口读数走通用的 QuotaDialBuilder，过期时保留、标成过期
        self.assertIn('case "doubaowork":', dial)
        self.assertIn("stale: !q.isFresh()", dial)
        # 悬停卡片 / 菜单栏不再有豆包自己的窗口拼装
        self.assertNotIn('id: "doubao\\(', dynamic)
        self.assertIn("doubaoQuotaNote", dynamic)
        # 总览详情的窗口标题和 Claude / Codex 一致
        self.assertIn('window.window_type == 1 ? L("5h 剩余") : L("周 剩余")', panel)


if __name__ == "__main__":
    unittest.main()
