"""Codex 用量：读 ~/.codex 下的会话日志（含 .zst 归档），按天、按模型汇总 token 和成本。

口径见 docs/collector-spec/codex.md。处理分两步：
1. 逐文件跑解析状态机，得到这个文件的用量事件（有缓存，.jsonl 能接着上次的位置读）；
2. 全部文件合起来：同会话补 ID、选正本、剔除复制的开头、同会话按 ID 去重，再汇总。
第 2 步每轮都从第 1 步的结果重新算，所以有没有缓存结果都一样。
"""

import hashlib
import json
import os
import re
from datetime import datetime

from ..core import ledger, memo, paths, perf
from ..core.cache import ToolCache
from ..core.compressed import open_log
from ..core.models import representatives, display_name, token_model_rows
from ..core.pricing import RESERVE_MODEL, is_reserve_model
from ..core.timeutil import RANGE_KEYS, parse_timestamp
from . import _shared

TOOL = "codex"
RULES_VERSION = 2   # 2：解析状态里多记额度读数（limits）

FOUR = ("input_tokens", "cached_input_tokens", "output_tokens", "reasoning_output_tokens")
_MARKERS = (b'"token_count"', b'"token_usage_record"', b'"task_started"', b'"turn_context"',
            b'"session_meta"')
_HEAD_BYTES = 1024
# 计时用的记录只认行首：{"timestamp":"…"(,"ordinal":N),"type":"…","payload":{"type":"…"
_FAST_HEAD = re.compile(
    rb'^\{"timestamp":"([^"]+)"(?:,"ordinal":\d+)?,"type":"(\w+)","payload":\{"type":"(\w+)"')
_TRIGGERS = {(b"response_item", b"function_call_output"),
             (b"response_item", b"custom_tool_call_output"), (b"event_msg", b"user_message")}
# 模型开始输出思考或回复；工具执行的起止不算
_OUTPUT_ITEM = re.compile(rb'"item":\{"type":"(Reasoning|AgentMessage)"')
_ITEM_STARTED = re.compile(rb'"started_at_ms":(\d+)')
_META_LINES = 20
_META_LINE_BYTES = 2 * 1024 * 1024
_GUARD_BYTES = 4096
_BURST = 5   # 文件开头同一秒内这么多条无 ID 的事件，是回放转储

# 事件是一个列表：时间, 本地日期, 累计四数(可为空), 本次四数, 模型原名, 响应 ID 指纹, 生成秒数,
# 首字延迟, 是否按额度判定为 Reserve
TS, DAY, TOTALS, USAGE, MODEL, RID, GEN, TTFT, RESERVED = 0, 1, slice(2, 6), slice(6, 10), 10, 11, 12, 13, 14


def event_model(event, book):
    """事件记到哪个模型：额度是 Reserve 的记 gpt-reserve，否则是会话模型的价格表身份。"""
    if event[RESERVED]:
        return RESERVE_MODEL
    return book.identity(event[MODEL]) or "unknown"


def roots():
    home = paths.home()
    return paths.existing_dirs(
        paths.candidates("TOKEI_CODEX_DIR", os.path.join(home, ".codex", "sessions"))
        + paths.candidates("TOKEI_CODEX_ARCHIVED_DIR", os.path.join(home, ".codex", "archived_sessions")))


def _is_rollout(name):
    return name.startswith("rollout-") and (name.endswith(".jsonl") or name.endswith(".jsonl.zst"))


def manifest(dirs=None):
    """[(真实路径, stat)]，同一个文件经软链接出现多次只算一次。"""
    result, seen = [], set()
    for path, st in paths.walk_files(roots() if dirs is None else dirs, _is_rollout):
        if os.path.islink(path):
            real = os.path.realpath(path)
        else:
            folder, name = os.path.split(path)
            real = os.path.join(os.path.realpath(folder), name)
        key = os.path.normcase(real)
        if key not in seen:
            seen.add(key)
            result.append((real, st))
    return result


def event_key(event):
    """累计四数 + 本次四数；累计不完整时没有键。"""
    totals = event[TOTALS]
    if any(value is None for value in totals):
        return None
    return tuple(event[2:10])


def same_event(a, b):
    if a[RID] and b[RID]:
        return a[RID] == b[RID]
    key = event_key(a)
    return key is not None and key == event_key(b)


# ---------------------------------------------------------------- 单个文件

def session_meta(path):
    """(会话 ID, 父会话 ID, 分页标记)，只看文件开头几行的 session_meta。"""
    try:
        with open_log(path) as handle:
            for _ in range(_META_LINES):
                line = handle.readline(_META_LINE_BYTES)
                if not line:
                    break
                if b'"session_meta"' not in line:
                    continue
                try:
                    record = json.loads(line.decode("utf-8", errors="ignore"))
                except Exception:
                    continue
                if not isinstance(record, dict) or record.get("type") != "session_meta":
                    continue
                meta = record.get("payload") or {}
                parent = meta.get("forked_from_id") or meta.get("parent_thread_id")
                if not parent:
                    source = meta.get("source") or {}
                    subagent = source.get("subagent") if isinstance(source, dict) else None
                    spawn = subagent.get("thread_spawn") if isinstance(subagent, dict) else None
                    if isinstance(spawn, dict):
                        parent = spawn.get("parent_thread_id")
                page = meta.get("history_base")
                return (meta.get("id") or meta.get("session_id"), parent,
                        page if isinstance(page, dict) and page else None)
    except OSError:
        pass
    return None, None, None


_WINDOWS_ABS_PATH = re.compile(r"^(?:[A-Za-z]:[\\/]|\\\\)")


def session_cwd(path, max_lines=8, max_line_bytes=128 * 1024):
    """会话的工作目录：文件开头 session_meta 记录里的 cwd（只认绝对路径）；读不到是空串。"""
    try:
        with open_log(path) as handle:
            for _ in range(max_lines):
                line = handle.readline(max_line_bytes)
                if not line:
                    break
                if b'"session_meta"' not in line:
                    continue
                try:
                    record = json.loads(line.decode("utf-8", errors="ignore"))
                except Exception:
                    continue
                if not isinstance(record, dict):
                    continue
                payload = record.get("payload")
                cwd = payload.get("cwd") if isinstance(payload, dict) else record.get("cwd")
                if isinstance(cwd, str) and (cwd.startswith("/") or _WINDOWS_ABS_PATH.match(cwd)):
                    return cwd
    except OSError:
        pass
    return ""


def _is_reserve_limits(limits):
    if not isinstance(limits, dict):
        return False
    name = limits.get("limit_name")
    if isinstance(name, str) and name.strip().lower() == RESERVE_MODEL:
        return True
    limit_id = limits.get("limit_id")
    return isinstance(limit_id, str) and limit_id.strip() == "base_model_inference"


def _four(usage):
    return [usage.get(key, 0) or 0 for key in FOUR]


def _ms(moment):
    return int(moment.timestamp() * 1000)


class FileParser:
    """一个会话文件的解析状态机；状态可以存进缓存，下次接着喂新行。"""

    def __init__(self, session_id, state=None, events=None):
        state = state or {}
        self.session_id = session_id
        self.events = events if events is not None else []
        self.model = state.get("model")
        self.response_ids = set(state.get("rids") or [])
        self.pending = list(state.get("pending") or [])
        self.legacy = state.get("legacy")
        previous = state.get("prev_total")
        self.prev_total = tuple(previous) if previous is not None else None
        self.trigger = state.get("trigger")
        self.first = state.get("first")
        # 额度读数：{"codex" | "any" | "reserve": [时间, rate_limits]}，各留时间最新的一条
        self.limits = dict(state.get("limits") or {})

    def state(self):
        return {"model": self.model, "rids": sorted(self.response_ids), "pending": self.pending,
                "legacy": self.legacy,
                "prev_total": list(self.prev_total) if self.prev_total is not None else None,
                "trigger": self.trigger, "first": self.first, "limits": self.limits}

    def feed(self, raw):
        """处理一行（bytes，可带结尾换行）。"""
        head = raw[:_HEAD_BYTES]
        fast = _FAST_HEAD.match(head)
        if fast:
            if (fast.group(2), fast.group(3)) in _TRIGGERS:
                moment = parse_timestamp(fast.group(1).decode("ascii", "ignore"))
                if moment is not None:
                    self.trigger, self.first = _ms(moment), None
                return
            if fast.group(3) == b"item_completed" and _OUTPUT_ITEM.search(head):
                started = _ITEM_STARTED.search(raw.rstrip(b"\n")[-200:])
                if started:
                    self._item(int(started.group(1)))
                return
        if not any(marker in head for marker in _MARKERS):
            return
        try:
            record = json.loads(raw.decode("utf-8", errors="ignore"))
        except Exception:
            return
        if not isinstance(record, dict) or not record.get("timestamp"):
            return
        kind = record.get("type")
        payload = record.get("payload")
        payload = payload if isinstance(payload, dict) else {}
        if kind == "token_usage_record" or (
                kind == "event_msg" and payload.get("type") in ("token_count", "task_started")):
            self._usage(record, kind, payload)
        elif kind in ("turn_context", "session_meta"):
            model = payload.get("model")
            if isinstance(model, str) and model:
                self.model = model

    def _note_limits(self, stamp, limits):
        """记下这条读数：任意一条（any）、主额度（limit_id == codex）、Reserve 各留最新的。

        时间按 ISO 字符串比较（与旧脚本相同）。"""
        slots = ["any"]
        if limits.get("limit_id") == "codex":
            slots.append("codex")
        if _is_reserve_limits(limits):
            slots.append("reserve")
        for slot in slots:
            kept = self.limits.get(slot)
            if not kept or stamp > kept[0]:
                self.limits[slot] = [stamp, limits]

    def _item(self, started_ms):
        if (self.trigger is None or started_ms >= self.trigger) and (
                self.first is None or started_ms < self.first):
            self.first = started_ms

    def _usage(self, record, kind, payload):
        moment = parse_timestamp(record.get("timestamp", ""))
        if moment is None:
            return
        if payload.get("type") == "task_started":
            self.pending, self.legacy = [], None
            self.trigger, self.first = _ms(moment), None
            return
        is_record = kind == "token_usage_record"
        response_id = None
        if is_record:
            usage = payload.get("usage") or {}
            if not isinstance(usage, dict):
                return
            this = _four(usage)
            raw_id = payload.get("response_id")
            response_id = hashlib.sha256(str(raw_id).encode()).hexdigest() if raw_id else None
            if response_id:
                if response_id in self.response_ids:
                    return
                self.response_ids.add(response_id)
            thread_total = payload.get("thread_token_usage") or {}
            if thread_total and _four(thread_total) + this == self.legacy:
                # 旧式通知先写、新式记录后写的双写：已经记过，只把 ID 补给那条事件
                if response_id and self.events and list(self.events[-1][2:10]) == self.legacy:
                    self.events[-1][RID] = response_id
                self.legacy = None
                return
            self.pending.append(this)
            owner = payload.get("thread_id")
            if owner and self.session_id and owner != self.session_id:
                return   # 分叉文件复制过来的父会话记录
            last, total = usage, thread_total
        else:
            info = payload.get("info") or {}
            last = info.get("last_token_usage") or {}
            total = info.get("total_token_usage") or {}
        total_key, repeated = None, False
        if total:
            total_key = tuple(_four(total))
            repeated = not is_record and total_key == self.prev_total
            self.prev_total = total_key
        limits = payload.get("rate_limits")
        if not is_record and last:
            mirror = _four(last)
            self.legacy = list(total_key or (None,) * 4) + mirror
            if mirror in self.pending:
                # 新式记录的镜像通知，已经记过
                repeated = True
                self.pending.remove(mirror)
                if _is_reserve_limits(limits):
                    for event in reversed(self.events):
                        if event[USAGE] == mirror:
                            event[RESERVED] = True
                            break
        if isinstance(limits, dict) and limits:
            self._note_limits(moment.isoformat(), limits)
        if not last or repeated:
            return
        li, lc, lo, lr = _four(last)
        if not (li or lc or lo or lr):
            return
        end = moment.timestamp() * 1000
        seconds = first_token = None
        if self.first is not None and end > self.first:
            seconds = round((end - self.first) / 1000, 3)
            if self.trigger is not None and self.first >= self.trigger:
                first_token = round((self.first - self.trigger) / 1000, 3)
        elif self.trigger is not None and end > self.trigger:
            seconds = round((end - self.trigger) / 1000, 3)
        totals = list(total_key) if total_key is not None else [None] * 4
        self.events.append([moment.isoformat(), moment.astimezone().date().isoformat(), *totals,
                            li, lc, lo, lr, self.model, response_id, seconds, first_token,
                            _is_reserve_limits(limits)])
        self.trigger = self.first = None


def _complete_offset(handle, size):
    """最后一个完整行（以换行结尾）之后的字节偏移。"""
    position = size
    while position > 0:
        start = max(0, position - 65536)
        handle.seek(start)
        data = handle.read(position - start)
        newline = data.rfind(b"\n")
        if newline >= 0:
            return start + newline + 1
        position = start
    return 0


def _guard(handle, offset):
    if offset <= 0:
        return ""
    start = max(0, offset - _GUARD_BYTES)
    handle.seek(start)
    return hashlib.sha256(handle.read(offset - start)).hexdigest()


def parse_file(path, st, previous):
    """解析一个会话文件，.jsonl 能续读就续读。返回缓存条目。"""
    if path.endswith(".zst"):
        sid, parent, page = session_meta(path)
        parser = FileParser(sid)
        with open_log(path) as handle:
            for raw in handle:
                parser.feed(raw)
        return {"sid": sid, "parent": parent, "page": page, "size": 0,
                "events": parser.events, "state": parser.state()}
    identity = f"{st.st_dev}:{st.st_ino}"
    with open(path, "rb") as handle:
        end = _complete_offset(handle, st.st_size)
        resume = None
        if (isinstance(previous, dict) and previous.get("file") == identity
                and isinstance(previous.get("size"), int) and previous["size"] < end   # 只有文件变长才续读：同样长度被改写（文件头改了）要整份重读
                and previous.get("guard") == _guard(handle, previous["size"])):
            resume = previous
        if resume is not None:
            sid, parent, page = resume["sid"], resume["parent"], resume["page"]
            parser = FileParser(sid, resume["state"], resume["events"])
            offset = resume["size"]
        else:
            sid, parent, page = session_meta(path)
            parser = FileParser(sid)
            offset = 0
        handle.seek(offset)
        while offset < end:
            raw = handle.readline()
            if not raw:
                break
            offset += len(raw)
            parser.feed(raw)
        return {"sid": sid, "parent": parent, "page": page, "size": end, "file": identity,
                "guard": _guard(handle, end), "events": parser.events, "state": parser.state()}


# ---------------------------------------------------------------- 跨文件去重

def link_resumed_segments(entries, book):
    """同一会话的多个文件里，没有响应 ID 的事件若与某个有 ID 的事件完全相同，补上那个 ID。"""
    groups = {}
    for path, entry in entries.items():
        groups.setdefault(entry["sid"] or path, []).append(path)
    for members in groups.values():
        if len(members) < 2:
            continue
        identified = {}
        for path in members:
            for event in entries[path]["events"]:
                key = event_key(event)
                if key is not None and event[RID]:
                    identified.setdefault(key, event)
        for path in members:
            for event in entries[path]["events"]:
                key = event_key(event)
                match = identified.get(key) if key is not None else None
                if event[RID] or match is None:
                    continue
                event[RID] = match[RID]
                if is_reserve_model(event_model(event, book)) or is_reserve_model(event_model(match, book)):
                    event[RESERVED] = match[RESERVED] = True


def canonical_copies(entries):
    """同一会话的多份文件里留正本：有响应 ID 的按 ID 覆盖，没有 ID 的每页留最完整的一份。"""
    groups = {}
    for path, entry in entries.items():
        key = ("session", str(entry["sid"])) if entry["sid"] else ("rollout", os.path.basename(path))
        groups.setdefault(key, []).append(path)

    def completeness(path):
        events = entries[path]["events"]
        return (len(events), str(events[-1][TS]) if events else "", int(entries[path]["size"] or 0))

    kept = {}
    for members in groups.values():
        covered, pages = set(), set()
        paged = sum(1 for p in members if not entries[p]["state"].get("rids")) > 1
        for path in sorted(members, key=completeness, reverse=True):
            ids = set(entries[path]["state"].get("rids") or ())
            if ids:
                if ids <= covered:
                    continue
                covered.update(ids)
            else:
                page = entries[path]["page"] if paged else None
                page = json.dumps(page, sort_keys=True) if isinstance(page, dict) else None
                if page in pages:
                    continue
                pages.add(page)
            kept[path] = entries[path]
    return kept


def _common_prefix(child, parent):
    count = 0
    for a, b in zip(child, parent):
        if not same_event(a, b):
            break
        count += 1
    return count


def _first_two_keys(events):
    keys = []
    for event in events:
        key = event_key(event)
        if key is not None:
            keys.append(key)
            if len(keys) == 2:
                return tuple(keys)
    return None


def copied_prefix(path, entries):
    """这个文件开头有多少条事件是从别的会话复制来的（分叉、回放），要丢掉。"""
    events = entries[path]["events"]
    by_session = {e["sid"]: p for p, e in entries.items() if e["sid"]}
    drop = 0
    parent = by_session.get(entries[path]["parent"])
    if parent and parent != path:
        drop = _common_prefix(events, entries[parent]["events"])
    prefix = _first_two_keys(events)
    if drop == 0 and prefix is not None and len(events) >= 2:
        first_ts = str(events[0][TS])
        best = 0
        for other, entry in entries.items():
            if other == path or not entry["events"] or _first_two_keys(entry["events"]) != prefix:
                continue
            other_first = str(entry["events"][0][TS])
            if not other_first or other_first >= first_ts:
                continue
            best = max(best, _common_prefix(events, entry["events"]))
        if best >= 2:
            drop = best
    burst, second = 0, None
    for event in events[drop:]:
        if event[RID]:
            break   # 有响应 ID 的是真实调用，同一秒也算
        if second is None:
            second = str(event[TS])[:19]
        elif str(event[TS])[:19] != second:
            break
        burst += 1
    if burst >= _BURST:
        drop += burst
    return min(drop, len(events))


# ---------------------------------------------------------------- 汇总

def _new_day():
    return {"in": 0, "cached": 0, "out": 0, "reason": 0, "cost": 0.0, "models": {}}


def _new_model():
    return {"in": 0, "out": 0, "cr": 0, "cw": 0, "reason": 0, "cost": 0.0, "credits": 0.0,
            "cost_cny": 0.0}


def _add_model(models, model, usage):
    row = models.setdefault(model, _new_model())
    for key in ("in", "out", "cr", "cw", "reason", "cost", "credits", "cost_cny"):
        row[key] += usage.get(key, 0)


def file_days(events, book, seen=None):
    days = {}
    for event in events:
        if seen is not None and event[RID]:
            if event[RID] in seen:
                continue
            seen.add(event[RID])
        li, lc, lo, lr = event[USAGE]
        model = event_model(event, book)
        cost = book.codex_cost(model, li, lc, lo)
        day = days.setdefault(event[DAY], _new_day())
        day["in"] += li
        day["cached"] += lc
        day["out"] += lo
        day["reason"] += lr
        day["cost"] += cost
        _add_model(day["models"], model, {"in": max(li - lc, 0), "out": lo, "cr": lc, "reason": lr,
                                          "cost": cost})
        if event[GEN]:
            perf.add_sample(day.setdefault("perf", {}), model, lo, event[GEN], event[TTFT])
        # 按本地小时分布的 in + out（含缓存），额度用它算“重置之后又用了多少”；主账和 Reserve 分开
        hours = day.setdefault("_hours", {False: [0] * 24, True: [0] * 24})
        try:
            hours[is_reserve_model(model)][datetime.fromisoformat(event[TS]).astimezone().hour] += li + lo
        except (TypeError, ValueError):
            pass
    return days


def _split(day):
    """一天拆成主账和 Reserve 两份。"""
    parts = {False: _new_day(), True: _new_day()}
    for model, stats in (day.get("perf") or {}).items():
        perf.merge(parts[is_reserve_model(model)].setdefault("perf", {}), {model: stats})
    for model, usage in day["models"].items():
        target = parts[is_reserve_model(model)]
        target["in"] += usage["in"] + usage["cr"]
        target["cached"] += usage["cr"]
        target["out"] += usage["out"]
        target["reason"] += usage["reason"]
        target["cost"] += usage["cost"]
        _add_model(target["models"], model, usage)
    return parts[False], parts[True]


def _has_usage(day):
    return bool(day["models"]) or any(day[key] for key in ("in", "cached", "out", "reason", "cost"))


def _add_day(target, day):
    for key in ("in", "cached", "out", "reason", "cost"):
        target[key] += day.get(key, 0)   # 账本里读回的天不一定带全部字段（零值会被省掉）
    for model, usage in (day.get("models") or {}).items():
        _add_model(target["models"], model, usage)
    if day.get("perf"):
        perf.merge(target.setdefault("perf", {}), day["perf"])


def valid_entry(entry):
    """缓存条目的形状是否能直接用（否则丢掉重新解析）。"""
    events = entry.get("events")
    return (isinstance(entry.get("sig"), str) and isinstance(entry.get("size"), int)
            and isinstance(entry.get("state"), dict) and isinstance(events, list)
            and all(isinstance(e, list) and len(e) == RESERVED + 1
                    and isinstance(e[TS], str) and isinstance(e[DAY], str)
                    and all(type(v) is int for v in e[USAGE]) for e in events))


def scan(book, ranges, cache_dir=None, dirs=None):
    files = manifest(dirs)
    parts = {"dirs": dirs, "files": memo.files_digest(files), "rules": RULES_VERSION}
    return memo.run(TOOL, parts, lambda: _scan(book, ranges, cache_dir, files), book, ranges, cache_dir,
                    ledger_tools=(TOOL, "codex_reserve"))


def _scan(book, ranges, cache_dir, files):
    cache = ToolCache(TOOL, RULES_VERSION, cache_dir, valid_entry=valid_entry).load()
    entries = {}
    for path, st in files:
        signature = f"{st.st_mtime_ns}:{st.st_size}"
        entry = cache.files.get(path)
        if not entry or entry.get("sig") != signature:
            try:
                entry = parse_file(path, st, entry)
            except OSError:
                memo.mark_incomplete()   # 读不了的文件下一轮重读，本轮结果不留作复用
                continue
            entry["sig"] = signature
            cache.put(path, entry)
        if not isinstance(entry.get("proj"), str):   # 工作目录不随日志变，补一次记进缓存
            entry["proj"] = session_cwd(path)
            cache.put(path, entry)
        entries[path] = entry
    cache.keep_only(entries)
    cache.save()
    return summarize(entries, book, ranges)


def summarize(entries, book, ranges):
    # 下面会改动事件（补 ID、改记 Reserve），这些只对本轮有效，不能写回缓存
    entries = {path: dict(entry, events=[list(e) for e in entry["events"]])
               for path, entry in entries.items()}
    link_resumed_segments(entries, book)
    kept = canonical_copies(entries)
    shared = {}
    groups = {}
    for path, entry in kept.items():
        groups.setdefault(entry["sid"] or path, []).append(path)
    for members in groups.values():
        if len(members) > 1:
            seen = set()
            for path in members:
                shared[path] = seen
    per_file = {}
    for path in sorted(kept):
        drop = copied_prefix(path, kept)
        per_file[path] = file_days(kept[path]["events"][drop:], book, shared.get(path))

    accounts = {False: ({}, {}), True: ({}, {})}   # Reserve? → (按天, 按天会话)
    hours = {False: {}, True: {}}
    sources = {False: {}, True: {}}   # Reserve? → {会话: {日期: 这个会话当天的贡献}}
    project_usage = {}
    for path, entry in kept.items():
        identity = str(entry["sid"] or path)
        for day_key, day in per_file[path].items():
            # 按项目用量：主账和 Reserve 合在一起，一个会话文件一个项目，会话标识是文件路径；
            # token 按旧口径（输入含缓存，所以不再加缓存读）加推理，模型行是 输入+输出+缓存读+缓存写+推理
            _shared.add_project_usage(
                project_usage, day_key, entry.get("proj"), day["in"] + day["out"] + day["reason"], day["cost"],
                {model: sum(row[key] for key in _shared.TOKEN_FIELDS) for model, row in day["models"].items()},
                [path])
            for reserve, part in zip((False, True), _split(day)):
                if not _has_usage(part):
                    continue
                bucket = hours[reserve].setdefault(day_key, [0] * 24)
                for hour, amount in enumerate(day["_hours"][reserve]):
                    bucket[hour] += amount
                snapshot = sources[reserve].setdefault(identity, {})
                snapshot[day_key] = _source_day(snapshot.get(day_key), part, day["_hours"][reserve])
                days, sessions = accounts[reserve]
                if day_key in days:
                    _add_day(days[day_key], part)
                else:
                    days[day_key] = part
                sessions.setdefault(day_key, set()).add(identity)
    for reserve in (False, True):
        for day_key, day in accounts[reserve][0].items():
            day["hours"] = hours[reserve][day_key]
            day["model_hours"] = {}

    _migrate_mixed_ledger(sources[False], sources[True])
    merged = {False: ledger.reconcile("codex", accounts[False][0], sources[False]),
              True: ledger.reconcile("codex_reserve", accounts[True][0], sources[True])}

    result = {}
    for reserve, name in ((False, "ranges"), (True, "reserve_ranges")):
        days, sessions = merged[reserve], accounts[reserve][1]
        buckets = {key: dict(_new_day(), sessions=set()) for key in RANGE_KEYS}
        for day_key, day in days.items():
            for key in ranges.keys_for(day_key):
                _add_day(buckets[key], day)
                buckets[key]["sessions"].update(sessions.get(day_key, ()))
        result[name] = {key: format_range(bucket, book) for key, bucket in buckets.items()}
        result["reserve_days" if reserve else "days"] = _shared.public_days(days)
    result["project_usage_days"] = project_usage
    result["_quota_inputs"] = quota_inputs(entries, merged)
    return result


def _source_day(previous, part, hours):
    """一个会话当天的贡献（带小时分布和口径版本），同一会话的多个文件合并成一份。"""
    day = ledger.combine(previous or {}, dict(part, hours=list(hours), model_hours={}))
    day["_accounting_version"] = ledger.CODEX_ACCOUNTING_VERSION
    day["_ledger_version"] = ledger.CODEX_ACCOUNTING_VERSION
    return day


def _migrate_mixed_ledger(main_sources, reserve_sources):
    """旧账本里的 Codex 天把主账和 Reserve 混在一起记：按现在拆开后的来源快照重建这些天。
    某天现存日志里出现了 Reserve 用量，就把这天里这些来源的快照整体换成拆分后的版本；
    没有来源明细的老记录，余量留在 legacy（合计减去现存日志里能看到的）。"""
    active = ledger.active()
    if active is None:
        return
    stored = active.data.setdefault("tools", {}).setdefault("codex", {})
    by_day = {False: {}, True: {}}
    for reserve, sources in ((False, main_sources), (True, reserve_sources)):
        for identity, days in sources.items():
            for day_key, day in days.items():
                by_day[reserve].setdefault(day_key, {})[ledger.source_id(identity)] = day
    version = ledger.CODEX_ACCOUNTING_VERSION
    changed = False
    for day_key, reserve_current in by_day[True].items():
        kept = stored.get(day_key)
        if not isinstance(kept, dict):
            continue
        main_current = by_day[False].get(day_key, {})
        if "_sources" not in kept:
            actual = {}
            for source in [*main_current, *(s for s in reserve_current if s not in main_current)]:
                actual = ledger.combine(actual, main_current.get(source, {}))
                actual = ledger.combine(actual, reserve_current.get(source, {}))
            legacy = ledger.codex_legacy_day(ledger.combine(kept, actual, subtract=True))
            legacy["_accounting_version"] = version
            legacy["_ledger_version"] = version
            snapshots = {"legacy": legacy} if _has_usage_loose(legacy) else {}
        else:
            snapshots = dict(kept.get("_sources") or {})
        for source in reserve_current:
            # 现在的事件缓存是这个来源的准绳：同一口径版本也要换，这样补记的 Reserve 才会从主账里挪走
            replacement = main_current.get(source) or {"_accounting_version": version, "_ledger_version": version}
            if snapshots.get(source) != replacement:
                snapshots[source] = replacement
        total = {}
        for snapshot in snapshots.values():
            total = ledger.combine(total, snapshot)
        total["_sources"] = snapshots
        total["_ledger_version"] = version
        if kept != total:
            stored[day_key] = total
            changed = True
    if changed:
        active.mark_dirty()


def _has_usage_loose(day):
    """有没有用量。余量里只剩全零的模型行不算：留着会让主账里冒出一个 0 用量的 Reserve 模型。"""
    models = day.get("models") or {}
    if any(isinstance(row, dict) and any(isinstance(v, (int, float)) and v for v in row.values())
           for row in models.values()):
        return True
    return any(day.get(key, 0) for key in ("in", "cached", "out", "reason", "cost"))


def quota_inputs(entries, merged):
    """给额度查询（collector/quotas/codex.py）的中间数据，不进输出。

    limits：全部文件（含非正本）里时间最新的读数，"codex"（主额度）、"any"（任意一条）、"reserve"；
    days：主账 / Reserve 与账本合并后逐日的 in（含缓存）、out 和 24 小时分布（日志被清理的天靠账本）。
    """
    latest = {}
    for entry in entries.values():
        for slot, kept in (entry["state"].get("limits") or {}).items():
            if kept and (slot not in latest or kept[0] > latest[slot][0]):
                latest[slot] = kept
    days = {}
    for reserve, name in ((False, "main"), (True, "reserve")):
        days[name] = {day_key: {key: day[key] for key in ("in", "out", "hours") if key in day}
                      for day_key, day in merged[reserve].items() if isinstance(day, dict)}
    return {"limits": latest, "days": days}


def format_range(bucket, book):
    total_in = bucket["in"]
    reps = representatives(bucket.get("perf") or {})
    return {"hit": (bucket["cached"] / total_in * 100) if total_in else 0.0,
            "in": total_in - bucket["cached"], "cached": bucket["cached"], "out": bucket["out"],
            "reason": bucket["reason"], "cost": bucket["cost"], "sessions": len(bucket["sessions"]),
            "models": token_model_rows(bucket["models"], book, price_model=book.codex_price_model),
            "perf": perf.summary(bucket.get("perf"),
                                 lambda m: display_name(book.identity(reps.get(m, m)) or reps.get(m, m)))}
