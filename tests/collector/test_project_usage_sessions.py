"""会话文件型工具的 project_usage_days（每天按项目的用量）和 hours（每天每小时的 token）。

形状见 collector/commands/inputs.py：{日期: {项目路径: {tokens, cost, cost_cny, models, sessions}}}，
没有项目路径的用量记在 "" 下；每天的 hours 是 24 个整数。数值与旧脚本的扫描缓存对过（见
scripts/collector_compare_commands.py --diagnose-extras）。
"""

import os
import shutil

from collector.tools import cmdcode, codex, kimicode, musecode, pi, prime_agent
from rewrite_support import CODEX_FIXTURE, CollectorTestCase


def project(tokens, cost, models, sessions):
    return {"tokens": tokens, "cost": cost, "cost_cny": 0.0, "models": models, "sessions": sessions}


class ProjectUsageTests(CollectorTestCase):
    def scan(self, tool, module):
        self.install_home(tool)
        return module.scan(self.book, self.ranges, cache_dir=self.cache)

    def real(self, *parts):
        return os.path.realpath(self.path(*parts))

    def assertProject(self, result, day, path, tokens, cost, models, sessions):
        got = result["project_usage_days"][day][path]
        self.assertEqual(got["tokens"], tokens)
        self.assertAlmostEqual(got["cost"], cost, places=6)
        self.assertEqual(got["cost_cny"], 0.0)
        self.assertEqual(got["models"], models)
        self.assertEqual(got["sessions"], sessions)

    def test_pi(self):
        result = self.scan("pi", pi)
        usage = result["project_usage_days"]
        self.assertEqual(sorted(usage), ["2026-11-20", "2026-12-02", "2026-12-10", "2026-12-14", "2026-12-15"])
        omp = self.real(".omp", "agent", "sessions", "--work-other--", "2026-12-02_omp.jsonl")
        main = self.real(".pi", "agent", "sessions", "--work-demo--", "2026-12-15T02-00-00-000Z_0001.jsonl")
        self.assertProject(result, "2026-12-02", "/work/other", 26400, 0.05, {"google/gemini-3.5-flash": 26400}, [omp])
        self.assertProject(result, "2026-12-15", "/work/demo", 39340, 0.062,
                           {"anthropic/claude-haiku-5.5": 1100, "anthropic/claude-sonnet-5.5": 22960,
                            "local/mystery-coder-7b": 480, "openai/gpt-5.5": 14800}, [main])
        # 会话日志里没有 session 记录的文件，项目记在 "" 下
        nested = self.real(".pi", "agent", "sessions", "--work-demo--", "sub", "nested.jsonl")
        self.assertProject(result, "2026-12-10", "", 12200, 0.011, {"anthropic/claude-opus-5.5": 12200}, [nested])
        hours = result["days"]["2026-12-15"]["hours"]
        self.assertEqual((len(hours), hours[10], hours[11], hours[12], hours[13]), (24, 22960, 14800, 1100, 480))

    def test_prime_agent(self):
        result = self.scan("prime_agent", prime_agent)
        usage = result["project_usage_days"]
        self.assertEqual(sorted(usage), ["2026-11-20", "2026-12-02", "2026-12-10", "2026-12-14", "2026-12-15"])
        p1 = self.real(".prime", "agent", "sessions", "p1.jsonl")
        loose = self.real(".prime", "agent", "sessions", "loose.jsonl")
        artifact = self.real(".prime", "agent", "session-artifacts", "run-b", "p2.jsonl")
        # 同一个文件里重复写的记录（记录 ID 相同）只算一次：项目用量、小时分布和天表合计一致
        self.assertProject(result, "2026-12-15", "/work/demo", 11100, 0.0316,
                           {"anthropic/claude-sonnet-5.5": 260, "openai/gpt-5.5": 10500}, [p1])
        self.assertProject(result, "2026-12-14", "/work/demo", 790, 0.003, {"anthropic/claude-sonnet-5.5": 790}, [p1])
        self.assertProject(result, "2026-12-10", "/work/other", 6000, 0.03, {"anthropic/claude-opus-5.5": 6000},
                           [artifact])
        self.assertProject(result, "2026-11-20", "", 660, 0.002, {"google/gemini-3.5-flash": 660}, [loose])
        hours = result["days"]["2026-12-15"]["hours"]
        self.assertEqual((len(hours), hours[9], hours[10]), (24, 10840, 260))
        self.assertEqual(sum(hours), 11100)

    def test_kimicode(self):
        result = self.scan("kimicode", kimicode)
        usage = result["project_usage_days"]
        self.assertEqual(sorted(usage), ["2026-10-01", "2026-11-20", "2026-12-02", "2026-12-10", "2026-12-12",
                                         "2026-12-14", "2026-12-15"])
        # Kimi Code 日志不带成本，cost 记 0；协议 1.5 的会话有 state.json 里的工作目录，协议 1 的没有
        self.assertProject(result, "2026-12-14", "/Users/demo/proj", 25250, 0.0, {"kimi-k2.6": 25250}, ["sess-p15"])
        self.assertProject(result, "2026-12-15", "/Users/demo/proj", 90, 0.0, {}, ["sess-p15"])
        self.assertProject(result, "2026-12-15", "", 8860, 0.0, {}, ["sess-p1"])
        self.assertProject(result, "2026-12-10", "", 8000, 0.0, {"kimi-k2.6": 7890}, ["sess-mix"])
        hours = result["days"]["2026-12-15"]["hours"]
        self.assertEqual((len(hours), hours[0], hours[9]), (24, 90, 8860))

    def test_musecode(self):
        result = self.scan("musecode", musecode)
        usage = result["project_usage_days"]
        self.assertEqual(sorted(usage), ["2026-11-22", "2026-12-02", "2026-12-08", "2026-12-14", "2026-12-15"])
        # 推理已含在输出里，不再加进 token；成本按价格表估
        self.assertProject(result, "2026-12-15", "/work/demo-muse", 19460, 0.01005,
                           {"anthropic/claude-sonnet-5.5": 6100, "muse-spark": 13360}, ["muse-sess-a"])
        self.assertProject(result, "2026-12-14", "/work/demo-muse-b", 32100, 0.0, {"muse-spark": 32100},
                           ["muse-sess-b"])
        # 没有会话 ID 的文件，会话标识退回文件路径
        misplaced = self.path(".local", "share", "muse", "sessions", "2026", "12", "02", "muse-sess-c",
                              "session.jsonl")
        self.assertProject(result, "2026-12-02", "", 2800, 0.0, {"muse-spark": 2800}, [misplaced])
        hours = result["days"]["2026-12-15"]["hours"]
        self.assertEqual((len(hours), hours[9], hours[10]), (24, 19000, 460))

    def test_cmdcode(self):
        result = self.scan("cmdcode", cmdcode)
        usage = result["project_usage_days"]
        self.assertEqual(sorted(usage), ["2026-11-25", "2026-12-01", "2026-12-09", "2026-12-14", "2026-12-15"])
        self.assertProject(result, "2026-12-15", "/work/demo-cc", 34360, 0.0229,
                           {"anthropic/claude-sonnet-5.5": 22650, "openai/gpt-5.5": 11710}, ["cc-sess-1"])
        self.assertProject(result, "2026-12-14", "/work/demo-cc", 2460, 0.004, {"anthropic/claude-opus-5.5": 2460},
                           ["cc-sess-1"])
        self.assertProject(result, "2026-12-09", "", 36700, 0.042, {"anthropic/claude-sonnet-5.5": 36700},
                           ["cc-sess-2"])
        hours = result["days"]["2026-12-15"]["hours"]
        self.assertEqual((len(hours), hours[9]), (24, 34360))

    def test_codex(self):
        directory = os.path.join(self.codex_sessions(), "2026", "12", "10")
        os.makedirs(directory)
        shutil.copy(CODEX_FIXTURE, directory)
        result = codex.scan(self.book, self.ranges, cache_dir=self.cache)
        path = os.path.realpath(os.path.join(directory, os.path.basename(CODEX_FIXTURE)))
        # 输入已含缓存：72029 = 输入 + 输出 + 推理；模型行是 输入（不含缓存）+ 输出 + 缓存读 + 推理
        self.assertEqual(list(result["project_usage_days"]), ["2026-12-10"])
        self.assertProject(result, "2026-12-10", "/home/user/project", 72029, 0.026505,
                           {"openai/gpt-6.1-terra": 72029}, [path])
        hours = result["days"]["2026-12-10"]["hours"]
        self.assertEqual((len(hours), hours[10], sum(hours)), (24, 72029, 72029))

    def test_codex_project_is_cached_and_follows_resumed_files(self):
        directory = os.path.join(self.codex_sessions(), "2026", "12", "10")
        os.makedirs(directory)
        target = os.path.join(directory, os.path.basename(CODEX_FIXTURE))
        shutil.copy(CODEX_FIXTURE, target)
        cold = codex.scan(self.book, self.ranges, cache_dir=self.cache)
        warm = codex.scan(self.book, self.ranges, cache_dir=self.cache)
        self.assertEqual(warm["project_usage_days"], cold["project_usage_days"])
        # 续读（文件追加内容）后项目不丢
        with open(target, "ab") as handle:
            handle.write(b"\n")
        again = codex.scan(self.book, self.ranges, cache_dir=self.cache)
        self.assertEqual(list(again["project_usage_days"]["2026-12-10"]), ["/home/user/project"])
