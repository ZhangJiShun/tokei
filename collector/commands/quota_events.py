"""额度周期要用的带时间戳的事件：Claude 与 Codex 的逐次请求、Antigravity 的会话库记录。

只读各工具模块自己的增量缓存（先跑过 `scan` 缓存才是新的），不重新解析日志。口径与各工具的逐日汇总一致：
Claude 先把 cost-state 换算成侧调用再全局去重，Codex 只认正本文件并跳过复制来的开头。"""

import math

from ..core.cache import ToolCache
from ..core.timeutil import local_day, parse_timestamp
from ..tools import claude, codex, gemini


def _epoch(text):
    moment = parse_timestamp(text) if isinstance(text, str) else None
    return int(moment.timestamp()) if moment is not None else None


def _cost(value):
    if isinstance(value, bool):
        return None
    try:
        amount = float(value)
    except (TypeError, ValueError, OverflowError):
        return None
    return amount if math.isfinite(amount) and amount >= 0 else None


class EventSource:
    def __init__(self, book, cache_dir=None):
        self.book = book
        self.cache_dir = cache_dir
        self._claude = None

    def _claude_files(self):
        if self._claude is None:
            cache = ToolCache(claude.TOOL, claude.RULES_VERSION, self.cache_dir, valid_entry=claude.valid_entry).load()
            files = cache.files
            for entry in files.values():
                for event in entry["events"]:
                    claude.price_event(event, self.book)
            self._claude = files
        return self._claude

    def claude_paths(self):
        return list(self._claude_files())

    def claude(self, with_path=False):
        """去重后的 Claude 事件 → [(时刻, 本地日, token, 成本[, 日志路径])]。"""
        files = self._claude_files()
        subagent_events = {}
        for path, entry in files.items():
            parent = claude._subagent_parent(path)
            if parent:
                subagent_events.setdefault(parent, []).extend(entry["events"])
        continued = claude.continuations(files, subagent_events)
        items = []
        for path, entry in files.items():
            items.extend((path, event) for event in entry["events"])
            base, base_at, covered = continued.get(path, (None, None, None))
            items.extend((path, event) for event in claude.side_calls(
                path, entry, subagent_events.get(path, ()), self.book, base, base_at, covered))
        rows = []
        for path, event in claude.dedupe(items):
            moment = parse_timestamp(event.get("ts", ""))
            if moment is None:
                continue
            moment = moment.astimezone()
            row = (int(moment.timestamp()), moment.date().isoformat(), claude._token_total(event),
                   _cost(event.get("cost")))
            rows.append(row + (path,) if with_path else row)
        return rows

    def codex(self, spans):
        """只读与 spans 有交集的文件里的主账事件（Reserve 另算）。tokens = 本次输入（含缓存）+ 输出。"""
        if not spans:
            return []
        lo_min = min(lo for lo, _ in spans)
        hi_max = max(hi for _, hi in spans)
        cache = ToolCache(codex.TOOL, codex.RULES_VERSION, self.cache_dir, valid_entry=codex.valid_entry).load()
        entries = {path: dict(entry, events=[list(e) for e in entry["events"]]) for path, entry in cache.files.items()}
        codex.link_resumed_segments(entries, self.book)
        kept = codex.canonical_copies(entries)
        rows = []
        for path in sorted(kept):
            events = kept[path]["events"]
            if not events:
                continue
            first, last = _epoch(str(events[0][codex.TS])), _epoch(str(events[-1][codex.TS]))
            if (first is not None and first > hi_max) or (last is not None and last < lo_min):
                continue
            for event in events[codex.copied_prefix(path, kept):]:
                moment = _epoch(event[codex.TS])
                if moment is None:
                    continue
                li, lc, lo, _lr = event[codex.USAGE]
                model = codex.event_model(event, self.book)
                if codex.is_reserve_model(model):
                    continue
                rows.append((moment, str(event[codex.DAY]), li + lo, _cost(self.book.codex_cost(model, li, lc, lo))))
        return rows

    def gemini_entries(self):
        cache = ToolCache(gemini.TOOL, gemini.RULES_VERSION, self.cache_dir, valid_entry=gemini.valid_entry).load()
        return cache.files

    @staticmethod
    def gemini_cost(book, model, inp, out, cached, thoughts):
        return gemini.event_cost(book, model, inp, out, cached, thoughts)
