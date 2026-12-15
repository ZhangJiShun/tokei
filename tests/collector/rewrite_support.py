"""新采集器测试的公共部分：脱敏样本、固定价格表、固定时区和日期、临时 HOME。

样本来自本机真实日志，内容、路径、各种 ID 已换成占位，只保留结构、键序和数字：
- fixtures/claude/session-a.jsonl 与 session-a/subagents/agent-a.jsonl：一次带子代理的 Claude Code 会话，
  主会话 Sonnet 5.5 三次回复（流式写了多遍），子代理 Haiku 5.5 三次回复，会话结束写了 cost-state；
- fixtures/codex/rollout-…-fixture.jsonl：一次 Codex 会话，两次回复，新式记录和旧式通知双写。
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
                   "TOKEI_HOME": None, "TOKEI_COLLECTOR_CACHE_DIR": None}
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

    def install_claude_fixture(self, project="proj-a"):
        target = os.path.join(self.claude_root(), project)
        shutil.copytree(CLAUDE_FIXTURE, target)
        return target
