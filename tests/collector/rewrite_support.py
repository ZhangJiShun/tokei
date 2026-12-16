"""新采集器测试的公共部分：脱敏样本、固定价格表、固定时区和日期、临时 HOME。

样本来自本机真实日志，内容、路径、各种 ID 已换成占位，只保留结构、键序和数字：
- fixtures/claude/session-a.jsonl 与 session-a/subagents/agent-a.jsonl：一次带子代理的 Claude Code 会话，
  主会话 Sonnet 5.5 三次回复（流式写了多遍），子代理 Haiku 5.5 三次回复，会话结束写了 cost-state；
- fixtures/codex/rollout-…-fixture.jsonl：一次 Codex 会话，两次回复，新式记录和旧式通知双写。

第 2 批（fixtures/<工具>/home，整份当 HOME 用）按各工具真实日志的结构构造，内容、路径、ID 是虚构的；
每份覆盖哪些情况写在 docs/collector-spec/<工具>.md 的“对比结果”里。
"""

import os
import shutil
import tempfile
import time
import unittest
from datetime import datetime

from collector.core.pricing import PriceBook
from collector.core.timeutil import Ranges

FIXTURES = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fixtures")
CLAUDE_FIXTURE = os.path.join(FIXTURES, "claude")
CODEX_FIXTURE = os.path.join(FIXTURES, "codex", "rollout-2026-12-10T10-23-03-fixture.jsonl")
TIMEZONE = "Asia/Shanghai"
# 各工具“换目录”的环境变量：测试里一律清掉，只看临时 HOME
TOOL_DIR_ENV = ("TOKEI_GEMINI_DIR", "TOKEI_ANTIGRAVITY_DIR", "GROK_HOME", "TOKEI_QODER_DB", "TOKEI_QODER_IDE_DB",
                "TOKEI_QODERCLI_DIR", "TOKEI_QODERCLI_CN_DIR", "OPENCODE_DATA_DIR", "XDG_DATA_HOME",
                "TOKEI_OPENCODE_DATA_DIR", "TOKEI_OPENCODE_DIR", "TOKEI_COPILOT_DIR", "TOKEI_COPILOT_CLI_DIR",
                "COPILOT_HOME", "GITHUB_COPILOT_HOME", "TOKEI_COPILOT_HOME", "TOKEI_KIMI_DIR", "KIMI_CODE_HOME",
                "KIMI_SHARE_DIR", "QWEN_HOME", "QWEN_RUNTIME_DIR",
                # 第 4 批
                "TOKEI_CODEBUDDY_DIR", "TOKEI_GROK_BOT_DIR", "TOKEI_DOUBAOWORK_DIR", "TOKEI_DSH_DECOMPRESSED_DIR",
                "TOKEI_DSH_DIR", "TOKEI_ZCODE_DB", "TOKEI_MIMOCODE_DB", "MIMOCODE_HOME", "OPENCLAW_STATE_DIR",
                "TOKEI_OPENCLAW_DB", "TOKEI_DEVIN_SUPPORT", "TOKEI_DEVIN_CLI_DB", "TOKEI_MINIMAX_DB",
                "PI_CODING_AGENT_DIR", "PI_CODING_AGENT_SESSION_DIR", "OMP_CODING_AGENT_SESSION_DIR",
                "PRIME_AGENT_CODING_AGENT_DIR", "PRIME_AGENT_SESSION_DIR", "PRIME_AGENT_CODING_AGENT_SESSION_DIR",
                "TOKEI_PRIME_AGENT_SESSION_DIR", "TOKEI_MUSE_DIR", "TOKEI_CMDCODE_DIR", "XDG_STATE_HOME")


def fixed_book():
    """只用内置价格，不受本机 pricing.json 影响。"""
    return PriceBook(catalog={}, overrides={}, official={})


def fixed_ranges():
    return Ranges(datetime(2026, 12, 15, 12, 0).astimezone())


def read_lines(path):
    with open(path, "rb") as handle:
        return handle.readlines()


def write_lines(path, lines):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as handle:
        handle.writelines(lines)


class CollectorTestCase(unittest.TestCase):
    """固定时区（日期归属依赖本地时区）、临时 HOME 和缓存目录。"""

    def setUp(self):
        self._tz = os.environ.get("TZ")
        os.environ["TZ"] = TIMEZONE
        time.tzset()
        self.addCleanup(self._restore_tz)
        self.work = tempfile.mkdtemp(prefix="tokei-collector-test-")
        self.addCleanup(shutil.rmtree, self.work, True)
        self.home = os.path.join(self.work, "home")
        self.cache = os.path.join(self.work, "cache")
        os.makedirs(self.home)
        patched = {"HOME": self.home, "TOKEI_CODEX_DIR": None, "TOKEI_CODEX_ARCHIVED_DIR": None,
                   "TOKEI_HOME": None, "TOKEI_COLLECTOR_CACHE_DIR": None, **dict.fromkeys(TOOL_DIR_ENV),
                   # 工具测试检验真实扫描和增量缓存；整工具结果复用单独测（test_memo.py）
                   "TOKEI_NO_SCAN_MEMO": "1"}
        for key, value in patched.items():
            previous = os.environ.get(key)
            self.addCleanup(self._restore_env, key, previous)
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value
        self.book = fixed_book()
        self.ranges = fixed_ranges()

    def _restore_tz(self):
        if self._tz is None:
            os.environ.pop("TZ", None)
        else:
            os.environ["TZ"] = self._tz
        time.tzset()

    @staticmethod
    def _restore_env(key, value):
        if value is None:
            os.environ.pop(key, None)
        else:
            os.environ[key] = value

    def claude_root(self):
        return os.path.join(self.home, ".claude", "projects")

    def codex_sessions(self):
        return os.path.join(self.home, ".codex", "sessions")

    def install_home(self, tool):
        """把 fixtures/<工具>/home 整份铺进临时 HOME。"""
        shutil.copytree(os.path.join(FIXTURES, tool, "home"), self.home, dirs_exist_ok=True)

    def path(self, *parts):
        return os.path.join(self.home, *parts)

    def install_claude_fixture(self, project="proj-a"):
        target = os.path.join(self.claude_root(), project)
        shutil.copytree(CLAUDE_FIXTURE, target)
        return target
