"""第 4 批各工具的缓存条目校验：缓存文件能解析、但条目里层的形状不对（手改过、写坏、结构变了忘了升版本）时，
那一条要丢掉重新解析，结果与冷启动相同；不能让工具每轮都在汇总时报错。"""

import json
import os

from collector.tools import (cmdcode, deepseek_harness, devin, grok_bot, hermes, mimocode, minimax, musecode,
                             openclaw, pi, prime_agent, workbuddy, zcode)
from rewrite_support import CollectorTestCase

# 工具名 → (样本目录, 扫描函数)
TOOLS = {
    "workbuddy": ("workbuddy", workbuddy.scan),
    "codebuddy": ("workbuddy", workbuddy.scan_codebuddy),
    "deepseek_harness": ("deepseek_harness", deepseek_harness.scan),
    "grok_bot": ("grok_bot", grok_bot.scan),
    "zcode": ("zcode", zcode.scan),
    "mimocode": ("mimocode", mimocode.scan),
    "hermes": ("hermes", hermes.scan),
    "openclaw": ("openclaw", openclaw.scan),
    "pi": ("pi", pi.scan),
    "prime_agent": ("prime_agent", prime_agent.scan),
    "devin": ("devin", devin.scan),
    "minimax": ("minimax", minimax.scan),
    "musecode": ("musecode", musecode.scan),
    "cmdcode": ("cmdcode", cmdcode.scan),
}
KEEP = {"sig", "kind", "mtime", "sid", "through"}   # 条目的外层身份字段，留着才能通过外层检查


def spoil(value):
    """把里层的每一项换成形状不对的值（列表里的记录换成空对象、字典里的值换成字符串）。"""
    if isinstance(value, list):
        return [{} for _ in value] or value
    if isinstance(value, dict):
        return {key: (spoil(inner) if isinstance(inner, (list, dict)) else "bad") for key, inner in value.items()}
    return value


class CacheShapeTests(CollectorTestCase):
    def check(self, tool):
        fixture, scan = TOOLS[tool]
        self.install_home(fixture)
        cold = scan(self.book, self.ranges, cache_dir=self.cache)
        path = os.path.join(self.cache, f"{tool}.json")
        with open(path, "r", encoding="utf-8") as handle:
            payload = json.load(handle)
        spoiled = 0
        for entry in payload["files"].values():
            for key, value in list(entry.items()):
                if key not in KEEP and isinstance(value, (list, dict)) and value:
                    entry[key] = spoil(value)
                    spoiled += 1
        self.assertGreater(spoiled, 0, "样本没有可破坏的缓存条目")
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(payload, handle)
        self.assertEqual(scan(self.book, self.ranges, cache_dir=self.cache), cold)



for _tool in TOOLS:
    setattr(CacheShapeTests, f"test_spoiled_{_tool}_entries_are_reparsed",
            lambda self, tool=_tool: self.check(tool))
