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
        news_store = self.read("NewsStore.swift")
        aihot_client = self.read("AIHotClient.swift")
        self.assertIn("aihot_news_cache.json", news_store, "资讯缓存文件名契约应保持一致")
        self.assertIn("aihot.news", aihot_client, "AIHOT 客户端必须校验目标域名")

    def test_news_page_never_polls_offscreen_or_when_hidden(self):
        page = self.read("NewsPageView.swift")
        self.assertIn(".task(id: panelVisible)", page)
        self.assertIn("guard panelVisible, !RenderMode.offscreen", page)

    def test_big_cards_open_from_anywhere(self):
        """2026-12-01 用户要求：大卡（热点第 1 名、日报头条）在卡片范围内随便点一下就展开。"""
        page = self.read("NewsPageView.swift")
        self.assertGreaterEqual(page.count(".newsTapCard(radius: Theme.featureCardRadius)"), 2)

    def test_news_refinements_wiring(self):
        """细节优化守卫：切页/翻天回顶、顶部刷新联动资讯、快讯无摘要直达、正文不画粗体竖线双标题。"""
        panel = self.read("PanelView.swift")
        self.assertIn(".onChange(of: newsSection)", panel, "切热点/日报应回到顶部")
        self.assertIn(".onChange(of: newsScrollTopTick)", panel, "翻日报日期应回到顶部")
        self.assertIn("NewsStore.shared.refreshManual()", panel, "在资讯页点顶部刷新应检查资讯更新")

        page = self.read("NewsPageView.swift")
        self.assertIn("preferStory: true", page, "热点 AIHOT 链接优先跳事件汇总页")
        self.assertIn("!item.hasSummary, let url = item.directURL", page, "无摘要快讯直达原文不做假展开")
        self.assertIn("report.isSingleLeadOnly", page, "全天仅 1 条时只显示头条卡")
        self.assertNotIn("RoundedRectangle(cornerRadius: 1, style: .continuous)\n                    .fill(tint)", page,
                         "正文第一句不得回退成左侧竖线粗体副标题")


if __name__ == "__main__":
    unittest.main()
