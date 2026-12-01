import subprocess
import tempfile
import unittest
from pathlib import Path

from _swift_harness import CORE_SRC, SRC, SWIFT_TESTS_DIR, compile_swift, skip_unless_macos_swift

ROOT = Path(__file__).resolve().parents[1]


@skip_unless_macos_swift("macOS Swift/Foundation networking fixtures")
class AIHotNewsTests(unittest.TestCase):
    """底栏「资讯」页：AIHOT 热点榜与日报的解析、联网节流、限流、缓存、「新」标记和安全限制。"""

    def test_parsing_store_and_network_rules(self):
        binary = compile_swift(
            [
                CORE_SRC / "AppPreferences.swift",
                CORE_SRC / "TokeiPaths.swift",
                SRC / "L10n.swift",
                SRC / "AIHotClient.swift",
                SRC / "NewsFeed.swift",
                SRC / "NewsStore.swift",
                SWIFT_TESTS_DIR / "NewsCheck.swift",
            ]
        )
        with tempfile.TemporaryDirectory() as temp:
            result = subprocess.run([str(binary), temp], capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("news checks passed", result.stdout)


class AIHotNewsWiringTests(unittest.TestCase):
    """接线：开关、底栏、设置说明、联网登记要一起在。"""

    def read(self, name):
        return (SRC / name).read_text(encoding="utf-8")

    def test_tab_only_when_enabled_and_page_routed(self):
        panel = self.read("PanelView.swift")
        self.assertIn("aihotNewsEnabled ? [", panel, "关掉资讯后底栏不显示这一格")
        self.assertIn('PanelTab(id: PanelMode.news.rawValue, icon: "newspaper", label: L("资讯"))', panel)
        self.assertIn("NewsPageView(store: NewsStore.shared", panel)

    def test_setting_switch_and_side_effect_registry(self):
        settings = self.read("PanelView+Settings.swift")
        self.assertIn("settingsToggleRow(L(\"资讯（AIHOT 热点与日报）\"), isOn: $aihotNewsEnabled)", settings)
        self.assertIn("NewsStore.shared.stopAll()", settings, "关掉开关要取消进行中的请求")
        self.assertIn('.init(tool: "tokei-news"', settings, "资讯联网应登记在联网一览")
        registry = (ROOT / "docs" / "runtime-side-effects.md").read_text(encoding="utf-8")
        self.assertIn("aihot_news_cache.json", registry, "新的联网与落盘要登记")

    def test_news_page_never_polls_offscreen_or_when_hidden(self):
        page = self.read("NewsPageView.swift")
        self.assertIn(".task(id: panelVisible)", page)
        self.assertIn("guard panelVisible, !RenderMode.offscreen", page)

    def test_big_cards_open_from_anywhere(self):
        """2026-12-01 用户要求：大卡（热点第 1 名、日报头条）在卡片范围内随便点一下就展开。"""
        page = self.read("NewsPageView.swift")
        self.assertGreaterEqual(page.count(".newsTapCard(radius: 18)"), 2)


if __name__ == "__main__":
    unittest.main()
