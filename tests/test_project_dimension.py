"""项目维度：项目足迹和回顾页的每日项目名读同一份数据。"""

import unittest
from datetime import date
from unittest import mock

from codex_support import CodexTestCase, line, session_meta
from collector.commands import projects, wrapped
from collector.commands.inputs import Inputs
from collector.tools import codex

TODAY = date(2026, 9, 22)


def usage(tokens, cost, models, sessions):
    return {"tokens": tokens, "cost": cost, "models": models, "sessions": sessions}


def sample_inputs():
    """两种来源形状：日志文件型工具给 project_usage_days，单库多项目型工具把项目挂在天上。"""
    return Inputs({
        "claude": {"days": {"2026-09-20": {"in": 10, "out": 5}, "2026-09-21": {"in": 20}},
                   "project_usage_days": {
                       "2026-09-20": {"/work/alpha": usage(15, 1.0, {"opus": 15}, ["a"])},
                       "2026-09-21": {"/work/alpha": usage(20, 2.0, {}, ["b"])}}},
        "devin": {"days": {"2026-09-21": {"in": 100, "projects": {
            "/work/beta": usage(100, 0.5, {"swe-1": 100}, ["s1"])}}}},
    }, today=TODAY)


class ProjectSourceTests(unittest.TestCase):
    """项目足迹页与回顾页的每日项目必须来自同一个流——历史上两边各写各的，
    结果 pi 只出现在项目足迹、WorkBuddy 的回顾页项目名还是会话时间戳目录。"""

    def test_footprint_and_wrapped_share_one_project_stream(self):
        data = sample_inputs()
        footprint = {item["name"] for item in projects.build_projects(data, ports={})}
        names = {name for listed in wrapped.build_wrapped(data, "all")["day_projects"].values() for name in listed}
        self.assertEqual(footprint, names)
        self.assertEqual(footprint, {"alpha", "beta"})

    def test_every_input_shape_gives_the_same_contribution(self):
        """项目挂在天上、放在 project_usage_days、只有会话没有用量的天，三种形状读出来一样。"""
        entry = usage(40, 0.4, {"gpt-5.5": 40}, ["s"])
        shapes = {
            "挂在天上": {"days": {"2026-09-21": {"in": 40, "projects": {"/work/p": entry}}}},
            "逐项目表": {"days": {"2026-09-21": {"in": 40}}, "project_usage_days": {"2026-09-21": {"/work/p": entry}}},
            "只有会话": {"days": {}, "project_usage_days": {"2026-09-21": {"/work/p": entry}}},
        }
        seen = []
        for label, tool in shapes.items():
            with self.subTest(shape=label):
                hits = list(projects.contributions(Inputs({"hermes": tool}, today=TODAY)))
                self.assertEqual(len(hits), 1)
                seen.append({k: v for k, v in hits[0].items()})
        self.assertEqual(seen[0], seen[1])
        self.assertEqual(seen[0], seen[2])

    def test_project_capable_harnesses_are_registered(self):
        # 只登记日志里能取到工作目录的工具；gemini/qwencode/zcode 等不记 cwd，所以不在名单里。
        for tool in ("claude", "codex", "devin", "minimax", "hermes", "opencode", "kimicode", "pi", "prime_agent",
                     "workbuddy", "workbuddy_ai", "deepseek_harness", "mimocode", "musecode", "cmdcode", "copilot",
                     "codebuddy"):
            self.assertIn(tool, wrapped.PROJECT_TOOLS, f"{tool} 应参与项目维度")
            self.assertIn(tool, projects._LABELS, f"{tool} 的项目卡片要有工具名")


class ProjectContributionTests(unittest.TestCase):
    def test_entry_shape_counts_each_entry_as_a_session(self):
        hits = [h for h in projects.contributions(sample_inputs()) if h["path"] == "/work/alpha"]
        self.assertEqual(len({sid for h in hits for sid in h["sessions"]}), 2, "两个文件=两次会话")
        self.assertEqual(sum(h["tokens"] for h in hits), 35)
        self.assertEqual(sum(h["cost"] for h in hits), 3.0)

    def test_day_shape_keeps_project_level_usage(self):
        hits = [h for h in projects.contributions(sample_inputs()) if h["path"] == "/work/beta"]
        self.assertEqual([h["path"] for h in hits], ["/work/beta"])
        only = hits[0]
        self.assertEqual((only["tokens"], only["tool"]), (100, "devin"))
        self.assertIn("Swe 1 (Devin)", only["models"])

    def test_every_model_label_carries_its_tool_suffix(self):
        """项目卡片上的模型名都要带工具后缀；Claude 曾是唯一光秃秃的那个。"""
        for hit in projects.contributions(sample_inputs()):
            suffix = "(%s)" % projects._LABELS[hit["tool"]]
            self.assertTrue(all(n.endswith(suffix) for n in hit["models"]), hit["models"])

    def test_wrapped_day_names_match_footprint_projects(self):
        names = wrapped.project_day_names(sample_inputs(), wrapped.PROJECT_TOOLS)
        self.assertEqual({d: names.get(d) for d in ("2026-09-20", "2026-09-21")},
                         {"2026-09-20": {"alpha"}, "2026-09-21": {"alpha", "beta"}})

    def test_blank_or_placeholder_paths_are_skipped(self):
        data = Inputs({"claude": {"days": {"2026-09-21": {"in": 27}}, "project_usage_days": {
            "2026-09-21": {"": usage(9, 0, {}, ["x"]), "?": usage(9, 0, {}, ["y"])}}}}, today=TODAY)
        self.assertEqual(list(projects.contributions(data)), [])


class CodexProjectTests(CodexTestCase):
    """Codex 的 cwd 只补一次：为一个字段反复重解析几千个会话文件不可接受。"""

    def meta_file(self, name, cwd):
        return self.put(f"rollout-{name}.jsonl", session_meta(name, cwd=cwd))

    def test_cwd_is_read_once_and_remembered_in_the_cache(self):
        self.meta_file("a", "/work/alpha")
        self.scan()
        with mock.patch.object(codex, "session_cwd", side_effect=AssertionError("暖缓存不该再读文件头")):
            self.scan()

    def test_cwd_lookup_stops_after_the_file_head(self):
        # cwd 只从开头的 session_meta 里取，不往后翻大事件行
        filler = line({"type": "event_msg", "payload": {"type": "agent_message", "message": "x" * 100}})
        late = self.put("rollout-late.jsonl", *([filler] * 10), session_meta("late", cwd="/work/late"))
        early = self.meta_file("early", "/work/early")
        self.assertEqual(codex.session_cwd(early), "/work/early")
        self.assertEqual(codex.session_cwd(late), "", "超过前 8 行就不再往下找")
        relative = self.meta_file("rel", "work/relative")
        self.assertEqual(codex.session_cwd(relative), "", "只认绝对路径")


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
