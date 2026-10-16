import importlib.util
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "Tokei" / "Sources" / "Tokei"


def collector():
    spec = importlib.util.spec_from_file_location("usage_collector", ROOT / "usage.30s.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class QuotaTrendToolsTests(unittest.TestCase):
    def test_swift_registry_and_collector_agree_on_the_trend_tools(self):
        """额度页「用量趋势」出现哪些工具、什么顺序：界面登记表和采集器必须一致，否则列和数据对不上。"""
        swift = (SRC / "ToolActivity.swift").read_text()
        ids = []
        for match in re.finditer(r'static let \w+ = ActivityTool\(\s*id: "(\w+)".*?quotaPage: \.(\w+)', swift, re.S):
            if match.group(2) != "none":
                ids.append(match.group(1))
        self.assertEqual(ids, [tool for tool, _sources in collector()._QUOTA_TREND_TOOLS])

    def test_daily_points_carry_per_tool_tokens_and_credits(self):
        u = collector()
        tools = {
            "claude": {"2026-10-16": {"in": 10, "out": 5, "cr": 100, "cw": 1}},
            "codex": {"2026-10-16": {"in": 7, "out": 3}},
            "workbuddy": {"2026-10-16": {"in": 4, "out": 2, "cr": 20, "reason": 1, "credits": 12.5}},
            "workbuddy_ai": {"2026-10-16": {"in": 1, "out": 1, "cr": 8, "credits": 0.25}},
        }
        row = u._quota_daily_from_tools(tools)["2026-10-16"]
        # 老字段照旧（周期卡按它们算窗口 token）
        self.assertEqual((row["c"], row["x"], row["g"]), (116, 10, 0))
        # 新字段按工具 id；国际版并进 WorkBuddy
        self.assertEqual(row["t"]["claude"], 116)
        self.assertEqual(row["t"]["workbuddy"], 4 + 2 + 20 + 1 + 1 + 1 + 8)
        self.assertEqual(row["cr"], {"workbuddy": 12.75})
        self.assertNotIn("grok", row["t"], "没有用量的工具不凭空出现")

    def test_workbuddy_never_creates_quota_cycle_cards_or_missing_hints(self):
        u = collector()
        self.assertNotIn("workbuddy", [tool for tool, _key in u._QUOTA_TOOLS])

    def test_the_quota_page_reads_the_registry_not_per_tool_branches(self):
        view = (SRC / "QuotaHistoryView.swift").read_text()
        self.assertIn("ActivityTool.cycleTools", view)
        self.assertIn("ActivityTool.trendTools", view)
        self.assertNotIn('Bar(day: day, tool: "Claude Code"', view)
        self.assertNotIn("dailyStat(\"Claude Code\"", view)
        detail = (SRC / "QuotaDetail.swift").read_text()
        self.assertIn("func tokens(for tool: String)", detail)


if __name__ == "__main__":
    unittest.main()
