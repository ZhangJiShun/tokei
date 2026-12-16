"""查询命令（统计页、回顾页、项目足迹）：虚构样本上的输出必须和旧脚本当时的输出逐字段一致。

样本由 scripts/make_command_fixtures.py 生成（inputs.json 是新采集器形状的输入，expected.json 是旧脚本在同一份数据上的输出）。
"""

import json
import os
import unittest
from datetime import date

from collector.commands import daily, projects, wrapped
from collector.commands.inputs import Inputs

FIXTURES = os.path.join(os.path.dirname(__file__), "fixtures", "commands")
PERIODS = ("all", "1d", "7d", "30d", "365d")


def load(name):
    with open(os.path.join(FIXTURES, name), encoding="utf-8") as handle:
        return json.load(handle)


def differences(old, new, where="", out=None):
    out = [] if out is None else out
    if isinstance(old, dict) and isinstance(new, dict):
        for key in sorted(set(old) | set(new)):
            if key not in new:
                out.append(f"{where}.{key}: 新的缺这一项")
            elif key not in old:
                out.append(f"{where}.{key}: 新的多出这一项")
            else:
                differences(old[key], new[key], f"{where}.{key}", out)
    elif isinstance(old, list) and isinstance(new, list):
        if len(old) != len(new):
            out.append(f"{where}: 条数 旧 {len(old)} / 新 {len(new)}")
        for index, (a, b) in enumerate(zip(old, new)):
            differences(a, b, f"{where}[{index}]", out)
    elif isinstance(old, (int, float)) and isinstance(new, (int, float)) and not isinstance(old, bool):
        if abs(old - new) > 1e-9 * max(1.0, abs(old), abs(new)):
            out.append(f"{where}: 旧 {old} / 新 {new}")
    elif old != new:
        out.append(f"{where}: 旧 {old!r} / 新 {new!r}")
    return out


class CommandFixtureTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        data = load("inputs.json")
        cls.inputs = Inputs(data["tools"], data["ledger"], data["provider_days"], date.fromisoformat(data["today"]))
        cls.expected = load("expected.json")

    def check(self, old, new, where):
        problems = differences(old, json.loads(json.dumps(new)), where)
        self.assertEqual(problems, [], "\n".join(problems[:20]))

    def test_daily_costs(self):
        for period in PERIODS:
            with self.subTest(period=period):
                self.check(self.expected["daily"][period], daily.build_daily_costs(self.inputs, period), "daily")

    def test_wrapped(self):
        for period in PERIODS:
            with self.subTest(period=period):
                self.check(self.expected["wrapped"][period], wrapped.build_wrapped(self.inputs, period), "wrapped")

    def test_dashboard_is_daily_plus_wrapped(self):
        for period in PERIODS:
            with self.subTest(period=period):
                self.check(self.expected["dashboard"][period], wrapped.build_dashboard(self.inputs, period), "dashboard")

    def test_projects(self):
        old = sorted(self.expected["projects"], key=lambda item: (item["last_active"], item["path"]), reverse=True)
        self.check(old, projects.build_projects(self.inputs, ports={}), "projects")

    def test_sample_covers_the_tricky_paths(self):
        # 样本要真的走到这些分支，否则上面的一致没有意义
        daily_all = self.expected["daily"]["all"]
        self.assertTrue(any(row["cost_cny"] for row in daily_all["daily"]))
        self.assertTrue(daily_all["provider_models"])
        self.assertTrue(any(row["tool"] == "grok_bot" for row in daily_all["models"]))
        self.assertTrue(any(row["cb_credits"] for row in daily_all["daily"]))
        self.assertTrue(any(row["copilot"] for row in daily_all["daily"]))   # 只有账本里有
        wrapped_all = self.expected["wrapped"]["all"]
        self.assertIn("Old Project", sum(wrapped_all["day_projects"].values(), []))   # 账本里归档的项目名
        self.assertTrue(any(name == "?" for name in (p["name"] for p in wrapped_all["projects"])))
        self.assertTrue(self.expected["projects"])

    def test_bad_values_do_not_break_the_page(self):
        data = load("inputs.json")
        data["tools"]["gemini"]["days"]["2026-12-14"]["in"] = "坏数据"
        inputs = Inputs(data["tools"], data["ledger"], data["provider_days"], date.fromisoformat(data["today"]))
        result = daily.build_daily_costs(inputs)
        self.assertTrue(result["daily"])


if __name__ == "__main__":
    unittest.main()
