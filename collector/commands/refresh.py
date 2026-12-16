"""主刷新（`--json`、`--write-sync`）之后顺手做的记录，详情页没打开时也要做：

- 额度周期读数和锚点：每次刷新都记，详情页关着时也能记住额度耗尽和回满；
- Antigravity 逐次用量：会话库里的生成记录单独留一份，日志被清理后额度详情还能算。

两件事的实现都在 `quota_detail`（额度详情也用），这里只是在主刷新里调用。规格见
docs/collector-spec/commands.md「主刷新之后的记录」。
"""

import time

from ..core.pricing import PriceBook
from . import quota_cycles as cycles_mod
from . import quota_detail
from .quota_cycles import QUOTA_TOOLS, AnchorLock, AnchorReadError
from .quota_events import EventSource


def record_quota_readings(payload, now=None):
    """把这次刷新读到的额度记成周期锚点；锚点文件读不出来就不动它。返回是否写了文件。"""
    now = int(time.time()) if now is None else int(now)
    payload = payload if isinstance(payload, dict) else {}
    with AnchorLock():
        try:
            anchors = cycles_mod.load_anchors()
        except AnchorReadError:
            return False
        dirty = False
        for tool, _key in QUOTA_TOOLS:
            reading = quota_detail.tool_reading(payload, tool)
            if reading:
                dirty |= cycles_mod.record_anchor(anchors, tool, reading[1], reading[0], now, window=reading[3])
        accounts = quota_detail.claude_accounts(payload) or quota_detail.claude_accounts_from_file()
        if accounts:
            dirty |= quota_detail.record_account_anchors(anchors, accounts, now)
        dirty |= quota_detail.record_antigravity_readings(anchors, payload, now)
        if dirty:
            cycles_mod.save_anchors(anchors)
        return dirty


def remember_antigravity_usage(cache_dir=None, now=None):
    now = int(time.time()) if now is None else int(now)
    entries = EventSource(PriceBook(), cache_dir).gemini_entries()
    return quota_detail.remember_antigravity_usage(entries, now)


def after_refresh(payload, cache_dir=None, now=None):
    """两件记录各自出错都不影响主刷新的输出。"""
    for step in (lambda: remember_antigravity_usage(cache_dir, now),
                 lambda: record_quota_readings(payload, now)):
        try:
            step()
        except Exception:
            pass
