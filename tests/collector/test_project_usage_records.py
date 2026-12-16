"""记录型、数据库型工具的 project_usage_days（每天按项目的用量）和 hours（每天每小时的 token）。

形状见 collector/commands/inputs.py：{日期: {项目路径: {tokens, cost, cost_cny, models, sessions}}}，
没有项目路径的用量（只有记录型工具会有）记在 "" 下；每天的 hours 是 24 个整数。
数值与旧脚本的扫描缓存对过（scripts/collector_compare_commands.py --diagnose-extras）。
"""

from collector.tools import (copilot, deepseek_harness, devin, grok, hermes, mimocode, minimax, opencode,
                             workbuddy, zcode)
from rewrite_support import CollectorTestCase


class RecordUsageTests(CollectorTestCase):
    def scan(self, fixture, module, name="scan"):
        self.install_home(fixture)
        return getattr(module, name)(self.book, self.ranges, cache_dir=self.cache)

    def assertProject(self, result, day, path, tokens, cost, models, sessions, cost_cny=0.0):
        got = result["project_usage_days"][day][path]
        self.assertEqual(got["tokens"], tokens)
        self.assertAlmostEqual(got["cost"], cost, places=6)
        self.assertAlmostEqual(got["cost_cny"], cost_cny, places=6)
        self.assertEqual(got["models"], models)
        self.assertEqual(got["sessions"], sessions)

    def assertHours(self, result, day, expected):
        hours = result["days"][day]["hours"]
        self.assertEqual(len(hours), 24)
        self.assertEqual({hour: amount for hour, amount in enumerate(hours) if amount}, expected)

    # ---------------------------------------------------------------- 记录型

    def test_workbuddy(self):
        result = self.scan("workbuddy", workbuddy)
        usage = result["project_usage_days"]
        self.assertEqual(sorted(usage), ["2026-11-20", "2026-12-01", "2026-12-10", "2026-12-14", "2026-12-15"])
        self.assertProject(result, "2026-12-15", "/Users/demo/alpha", 51980, 0.016125,
                           {"GLM-5.3-Flash": 40600, "Claude Sonnet 4.6": 11380}, ["sess-wb-a1"])
        # 没有工作目录的记录记在 "" 下
        self.assertProject(result, "2026-12-10", "", 8900, 0.003234, {"DeepSeek V4 Pro": 8900}, ["sess-wb-a2"])
        self.assertHours(result, "2026-12-15", {9: 51980})
        self.assertHours(result, "2026-11-20", {16: 2100})

    def test_workbuddy_ai(self):
        result = self.scan("workbuddy", workbuddy, "scan_ai")
        self.assertProject(result, "2026-12-15", "", 3250, 0.00245, {"Claude Haiku 4.5": 3250}, ["sess-ai-1"])
        self.assertProject(result, "2026-12-12", "", 1580, 0.0, {"Kimi K2.5": 1580}, ["sess-ai-1"])
        self.assertHours(result, "2026-12-15", {10: 3250})

    def test_codebuddy(self):
        result = self.scan("workbuddy", workbuddy, "scan_codebuddy")
        self.assertProject(result, "2026-12-15", "", 14740, 0.0195, {"claude-sonnet-4.6": 14740},
                           ["sess-cb-1", "sess-cb-2"])
        self.assertHours(result, "2026-12-15", {11: 14600, 12: 140})

    def test_deepseek_harness(self):
        result = self.scan("deepseek_harness", deepseek_harness)
        # 官方直连的调用计人民币，美元记 0
        self.assertProject(result, "2026-09-10", "/Users/demo/sample-project", 36000, 0.0,
                           {"deepseek-v4-flash": 24000, "deepseek-v4-pro": 12000}, ["sess-d"], cost_cny=0.0377)
        self.assertProject(result, "2026-12-15", "/Users/demo/sample-project", 29120, 0.001344,
                           {"deepseek-v4-flash": 19220, "deepseek-v4-pro": 8520, "deepseek-flash": 1290,
                            "mystery-model-x": 90}, ["sess-a"], cost_cny=0.01644)
        self.assertProject(result, "2026-12-14", "", 8160, 0.0, {"deepseek-v4-pro": 8160}, ["session"],
                           cost_cny=0.02298)
        self.assertHours(result, "2026-12-15", {10: 9020, 20: 16480, 21: 3620})

    # ---------------------------------------------------------------- 数据库型

    def test_copilot(self):
        result = self.scan("copilot", copilot)
        usage = result["project_usage_days"]
        self.assertEqual(sorted(usage), ["2026-12-13", "2026-12-14", "2026-12-15"])
        # 只有输出和推理计 token；日志里的项目和数据库会话表里的目录都认
        self.assertProject(result, "2026-12-13", "/work/demo", 2400, 0.0, {"claude-sonnet-5.5": 2400}, ["cp-s1"])
        self.assertProject(result, "2026-12-14", "/work/db", 1000, 0.0, {"claude-opus-5.5": 1000}, ["cp-s5"])
        self.assertProject(result, "2026-12-15", "/work/other", 970, 0.0, {"gpt-5.5": 970}, ["cp-s2"])

    def test_devin(self):
        result = self.scan("devin", devin)
        self.assertProject(result, "2026-12-14", "/work/demo-b", 208000, 0.333,
                           {"openai/gpt-5.5-high": 200100, "swe-1.6": 7900}, ["dv-sess-0002"])
        self.assertProject(result, "2026-12-15", "/work/demo-a", 42310, 0.075214,
                           {"anthropic/claude-opus-5.5": 22210, "anthropic/claude-sonnet-5.5": 20100},
                           ["dv-sess-0001"])
        self.assertHours(result, "2026-12-15", {9: 18190, 10: 20100, 11: 4020})
        # 没有工作目录的会话（11-20）不进项目表
        self.assertNotIn("2026-11-20", result["project_usage_days"])
        self.assertHours(result, "2026-11-20", {16: 7900})

    def test_minimax(self):
        result = self.scan("minimax", minimax)
        self.assertProject(result, "2026-12-15", "/work/demo-mm", 65210, 0.0,
                           {"MiniMax-M3": 43760, "MiniMax-M2.5": 21450}, ["mm-s1"])
        self.assertProject(result, "2026-12-14", "/work/demo-mm2", 19820, 0.0, {"minimax": 19820}, ["mm-s2"])
        self.assertHours(result, "2026-12-15", {10: 65210})
        self.assertHours(result, "2026-12-03", {9: 39490})

    def test_hermes(self):
        result = self.scan("hermes", hermes)
        self.assertProject(result, "2026-12-15", "/work/demo-w", 120000, 0.12,
                           {"anthropic/claude-sonnet-5.5": 115800, "openai/gpt-5.5": 4200}, ["w-1"])
        self.assertProject(result, "2026-12-15", "/work/demo", 42800, 0.0, {"x-ai/grok-4.5": 42800}, ["s-old-1"])
        # 同一天同一项目的两个会话：会话、模型分行都合在一起
        self.assertProject(result, "2026-12-09", "/work/demo", 8600, 0.0021,
                           {"x-ai/grok-4.5": 7500, "unknown": 1100}, ["s-old-2", "s-old-3"])
        self.assertHours(result, "2026-12-15", {8: 42800, 9: 120000})
        self.assertHours(result, "2026-12-09", {14: 7500, 15: 1100})
        # 项目足迹不进逐日表（账本里 projects 是项目名列表）
        self.assertNotIn("projects", result["days"]["2026-12-15"])

    def test_opencode(self):
        result = self.scan("opencode", opencode)
        usage = result["project_usage_days"]
        self.assertEqual(list(usage), ["2026-12-14"])
        self.assertProject(result, "2026-12-14", "/work/demo", 98900, 0.0218,
                           {"MiniMax-M3": 25500, "claude-sonnet-5.5": 23900, "deepseek-v4-pro": 49500}, ["ses_a"])
        self.assertHours(result, "2026-12-14", {10: 98900})
        self.assertHours(result, "2026-12-15", {11: 18750})
        self.assertNotIn("projects", result["days"]["2026-12-14"])
        # 再扫一遍（缓存命中）结果不变
        self.assertEqual(opencode.scan(self.book, self.ranges, cache_dir=self.cache)["project_usage_days"], usage)

    def test_grok(self):
        result = self.scan("grok", grok)
        self.assertProject(result, "2026-12-13", "/work/demo", 521800, 1.2706, {"grok-4.6": 521800}, ["grok-sess-b"])
        self.assertProject(result, "2026-12-14", "/work/demo", 46058, 0.038724,
                           {"grok-4.6": 44628, "grok-code-fast-1": 550, "unknown": 880}, ["grok-sess-a"])
        self.assertProject(result, "2026-12-15", "/work/other", 2100, 0.00385, {"grok-code-fast-1": 2100},
                           ["grok-sess-d"])
        self.assertHours(result, "2026-12-13", {18: 512100, 19: 9700})
        # 会话标识是列表、不是集合，输出能直接序列化
        self.assertIsInstance(result["project_usage_days"]["2026-12-13"]["/work/demo"]["sessions"], list)

    def test_mimocode(self):
        result = self.scan("mimocode", mimocode)
        # MiMoCode 的项目足迹放在逐日表里（字典形状，命令输入层认）
        projects = result["days"]["2026-12-15"]["projects"]
        self.assertEqual(projects["/work/demo-a"]["tokens"], 47600)
        self.assertEqual(projects["/work/demo-a"]["models"], {"mimo-v2.5-pro": 34800, "gpt-5.5": 12800})
        self.assertEqual(projects["/work/demo-a"]["sessions"], ["ses_m1"])
        self.assertHours(result, "2026-12-15", {9: 47600, 11: 15500})
        self.assertHours(result, "2026-11-30", {16: 13400})

    def test_zcode(self):
        result = self.scan("zcode", zcode)
        self.assertHours(result, "2026-12-15", {10: 84700})
        self.assertHours(result, "2026-12-14", {21: 8400, 22: 9500})
        self.assertHours(result, "2026-11-28", {15: 16200})
