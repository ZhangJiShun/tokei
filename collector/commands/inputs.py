"""命令的输入：各工具的逐日表、账本、账号额度逐日表。

逐日表就是采集器 `--with-days` 的输出（每个工具一份 `days`，Codex 另有 `reserve_days`），
天表里可以带两个附加字段（由账本与逐日明细那一块提供，缺了就当没有）：
  hours     24 个整数，当天每个小时的 token 数（回顾页的作息图）；
  projects  {项目路径: {tokens, cost, cost_cny, models: {模型原名: token 数}, sessions: [会话标识]}}，
            没有项目的用量放在空字符串键下。
某天只有会话、没有 token（所以逐日表里没有这一天）时，项目放在工具输出的 project_days
（{日期: {"projects": {…}}}）里，项目足迹和回顾页的每日项目名也会读它。
"""

import json
import os
from datetime import date

from ..core import paths

TOKEN_FIELDS = ("in", "out", "cr", "cw", "reason")
# 账本里的 token 字段（含 Gemini 的 cached / thoughts）
LEDGER_TOKEN_FIELDS = ("in", "out", "cr", "cw", "reason", "thoughts")
# 采集器工具名 → 账本里用的名字（只有 Qoder IDE 叫法不同）
LEDGER_NAMES = {"qoder": "qoder_ide"}


class Inputs:
    """tools：{工具名: 该工具的扫描结果（带 days）}；ledger：旧账本形状 {"tools": {名字: {日期: 当天}}}；
    provider_days：{"cursor"|"zai"|"grok_bot": {日期: {tokens, cost, models…}}}。"""

    def __init__(self, tools, ledger=None, provider_days=None, today=None):
        self.tools = tools if isinstance(tools, dict) else {}
        ledger = ledger if isinstance(ledger, dict) else {}
        ledger_tools = ledger.get("tools")
        self.ledger_tools = ledger_tools if isinstance(ledger_tools, dict) else {}
        self.provider_days = provider_days if isinstance(provider_days, dict) else {}
        self.today = today or date.today()

    def days(self, tool, key="days"):
        data = self.tools.get(tool)
        days = data.get(key) if isinstance(data, dict) else None
        return days if isinstance(days, dict) else {}

    def project_days(self, tool):
        """带项目的天：逐日表里的天，加上只有会话没有用量的天。"""
        for day_key, day in self.days(tool).items():
            yield day_key, day
        for day_key, day in self.days(tool, "project_days").items():
            yield day_key, day

    def ledger(self, name):
        days = self.ledger_tools.get(name)
        return days if isinstance(days, dict) else {}


def token_total(day):
    return sum(day.get(key, 0) for key in TOKEN_FIELDS)


def read_json(path, default):
    try:
        with open(path, "r", encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, ValueError):
        return default


def ledger_path():
    return os.path.join(paths.user_dir(), "ledger.json")


def provider_days_path():
    return os.path.join(paths.user_dir(), "provider-days.json")


def gather(scanners, tool_names, cache_dir=None, today=None):
    """跑一遍采集器（带逐日表），连同账本、账号额度逐日表一起装成 Inputs。账本只读。"""
    from ..core.output import collect

    result = collect(scanners, tool_names, cache_dir=cache_dir, with_days=True)
    ledger = read_json(ledger_path(), {})
    provider = read_json(provider_days_path(), {})
    return Inputs({name: result.get(name) for name in tool_names}, ledger, provider, today)
