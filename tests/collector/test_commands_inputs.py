"""命令输入层：把工具单独输出的 project_usage_days 换进逐日表（commands/inputs.py 模块说明）。"""

import copy
import unittest
from datetime import date

from collector.commands import projects, wrapped
from collector.commands.inputs import Inputs

USAGE = {"tokens": 30, "cost": 0.3, "cost_cny": 0.0, "models": {"claude-opus-4-8": 30}, "sessions": ["s1"]}


def claude_tool():
    return {
        "days": {
            "2026-12-15": {"in": 10, "out": 20, "cr": 0, "cw": 0, "cost": 0.3,
                           "models": {"claude-opus-4-8": {"in": 10, "out": 20, "cost": 0.3}},
                           "projects": ["tokei"], "hours": [0] * 9 + [30] + [0] * 14},
            "2026-12-14": {"in": 5, "out": 0, "cr": 0, "cw": 0, "cost": 0.0, "models": {},
                           "projects": ["old-name-only"]},
        },
        "project_usage_days": {
            "2026-12-15": {"/Users/x/tokei": USAGE},
            "2026-12-13": {"/Users/x/side": dict(USAGE, tokens=0, cost=0.0, models={})},
        },
    }


class ProjectUsageInputTests(unittest.TestCase):
    def test_day_projects_come_from_project_usage_days(self):
        inputs = Inputs({"claude": claude_tool()}, today=date(2026, 12, 16))
        self.assertEqual(inputs.days("claude")["2026-12-15"]["projects"], {"/Users/x/tokei": USAGE})

    def test_ledger_style_name_lists_are_dropped(self):
        inputs = Inputs({"claude": claude_tool()}, today=date(2026, 12, 16))
        self.assertNotIn("projects", inputs.days("claude")["2026-12-14"])

    def test_session_only_days_go_to_project_days(self):
        inputs = Inputs({"claude": claude_tool()}, today=date(2026, 12, 16))
        self.assertEqual(list(inputs.days("claude", "project_days")), ["2026-12-13"])
        self.assertEqual(dict(inputs.project_days("claude"))["2026-12-13"]["projects"],
                         {"/Users/x/side": dict(USAGE, tokens=0, cost=0.0, models={})})

    def test_dict_shaped_day_projects_are_kept_without_project_usage_days(self):
        tool = {"days": {"2026-12-15": {"in": 1, "out": 0, "models": {}, "projects": {"/p": USAGE}}}}
        inputs = Inputs({"mimocode": tool}, today=date(2026, 12, 16))
        self.assertEqual(inputs.days("mimocode")["2026-12-15"]["projects"], {"/p": USAGE})

    def test_inputs_do_not_change_the_given_data(self):
        tool = claude_tool()
        before = copy.deepcopy(tool)
        Inputs({"claude": tool}, today=date(2026, 12, 16))
        self.assertEqual(tool, before)

    def test_commands_run_on_ledger_style_days_without_crashing(self):
        """新采集器的真实逐日表（Claude 天表里是项目名列表）直接喂给命令，不能崩。"""
        tool = claude_tool()
        del tool["project_usage_days"]
        inputs = Inputs({"claude": tool}, today=date(2026, 12, 16))
        result = wrapped.build_dashboard(inputs, "all")
        self.assertEqual(result["wrapped"]["projects"], [])
        self.assertEqual(projects.build_projects(inputs, ports={}), [])

    def test_project_ranking_uses_project_usage(self):
        inputs = Inputs({"claude": claude_tool()}, today=date(2026, 12, 16))
        ranking = wrapped.build_wrapped(inputs, "all")["projects"]
        self.assertEqual([(row["name"], row["tokens"]) for row in ranking], [("tokei", 30)])
        footprint = projects.build_projects(inputs, ports={})
        self.assertEqual({row["path"] for row in footprint}, {"/Users/x/side", "/Users/x/tokei"})


if __name__ == "__main__":
    unittest.main()
