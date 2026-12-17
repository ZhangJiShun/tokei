"""Claude Code 用量：读 ~/.claude/projects 下的会话日志，按天、按模型汇总 token 和成本。

口径见 docs/collector-spec/claude-code.md。处理分三步：
1. 逐文件解析（有缓存、能续读），文件内去重；
2. 全部文件合起来：cost-state 换算侧调用，再全局去重；
3. 按文件、按天汇总，再合成统计范围。
"""

import hashlib
import json
import math
import os
import re
from datetime import datetime, timezone

from ..core import ledger, memo, paths, perf
from ..core.cache import ToolCache
from ..core.models import display_name
from ..core.pricing import strip_context_suffix
from ..core.timeutil import RANGE_KEYS, local_day, parse_timestamp
from . import _shared

TOOL = "claude"
# 解析规则一改，缓存整份作废
RULES_VERSION = 3

# 顶层 uuid 后紧跟 timestamp（正文里的引号都转义过，只会命中顶层字段）
_LINE_TIME = re.compile(r'"uuid"\s*:\s*"([0-9a-f-]{36})"\s*,\s*"timestamp"\s*:\s*"([^"]+)"')
_ATTACHMENT = re.compile(r'"type"\s*:\s*"attachment"\s*,\s*"uuid"\s*:\s*"([0-9a-f-]{36})"')
_LINE_PARENT = re.compile(r'^\{"parentUuid"\s*:\s*"([0-9a-f-]{36})"')
# 主会话的用户行（提问或工具结果）：顶层键序固定，行首就能认出
_USER_LINE = re.compile(
    r'^\{"parentUuid":(?:"[0-9a-f-]{36}"|null),"isSidechain":false,'
    r'(?:"\w+":(?:"[^"\\]*"|true|false|null|-?\d+),)*?"type":"user"')
_COST_FIELDS = (("in", "inputTokens"), ("out", "outputTokens"), ("cr", "cacheReadInputTokens"),
                ("cw", "cacheCreationInputTokens"), ("cw5", "cacheCreationEphemeral5mInputTokens"),
                ("cw1", "cacheCreationEphemeral1hInputTokens"), ("ws", "webSearchRequests"))
SIDE_FIELDS = tuple(key for key, _ in _COST_FIELDS)
TOKEN_KEYS = ("in", "out", "cr", "cw")
_PARENT_HOPS = 64
# 结构层面的工具结果标记；正文里的同样文字引号会被转义，不会误中
_TOOL_RESULT_MARKS = ('"toolUseResult"', '"type":"tool_result"')
_ID_KEYS = ("mid", "rid", "eid")


def log_root():
    return os.path.join(paths.home(), ".claude", "projects")


def session_of(path):
    """子代理日志 <项目>/<会话>/subagents/agent-*.jsonl 属于 <项目>/<会话>.jsonl。"""
    folder = os.path.dirname(path)
    if os.path.basename(folder) == "subagents":
        return os.path.dirname(folder) + ".jsonl"
    return path


def _subagent_parent(path):
    parent = session_of(path)
    return parent if parent != path else None


# ---------------------------------------------------------------- 逐行解析

def _assistant_usage(line):
    """助手回复行 → 事件字典（含临时的 parent/think 字段）；不是就返回 None。"""
    try:
        record = json.loads(line)
    except Exception:
        return None
    if not isinstance(record, dict) or record.get("type") != "assistant":
        return None
    moment = parse_timestamp(record.get("timestamp", ""))
    if moment is None:
        return None
    message = record.get("message")
    usage = message.get("usage") if isinstance(message, dict) else None
    if not usage or not isinstance(usage, dict):
        return None
    tiers = usage.get("cache_creation") or {}
    tools = usage.get("server_tool_use")
    tools = tools if isinstance(tools, dict) else {}
    searches, fetches = tools.get("web_search_requests"), tools.get("web_fetch_requests")
    event = {
        "in": usage.get("input_tokens", 0) or 0,
        "out": usage.get("output_tokens", 0) or 0,
        "cr": usage.get("cache_read_input_tokens", 0) or 0,
        "cw": usage.get("cache_creation_input_tokens", 0) or 0,
        "cw5": tiers.get("ephemeral_5m_input_tokens"),
        "cw1": tiers.get("ephemeral_1h_input_tokens"),
        "ws": searches if type(searches) is int and searches > 0 else 0,
        "model": message.get("model"),
        "mid": message.get("id"),
        "rid": record.get("requestId") or record.get("request_id"),
        "eid": record.get("uuid"),
        "sidechain": record.get("isSidechain") is True,
        "ts": moment.astimezone().isoformat(),
        "_at": moment.timestamp(),
        "_parent": record.get("parentUuid"),
        "_think": record.get("thinkingDurationMs"),
        "_cwd": record.get("cwd"),
    }
    if type(fetches) is int and fetches > 0:
        event["wf"] = fetches
    if usage.get("speed") == "fast":
        event["fast"] = True
    return event


def _cost_state(line, line_number, at):
    """cost-state 行 → {line, at, usage: {模型: 累计}, start_time?}；不是返回 None。"""
    try:
        record = json.loads(line)
    except Exception:
        return None
    usage = record.get("modelUsage") if isinstance(record, dict) and record.get("type") == "cost-state" else None
    if not isinstance(usage, dict):
        return None
    models = {}
    for raw_model, values in usage.items():
        if not isinstance(values, dict):
            continue
        try:
            counts = {key: int(values.get(field) or 0) for key, field in _COST_FIELDS}
        except (TypeError, ValueError, OverflowError):
            return None
        cost = values.get("costUSD")
        if (not record.get("hasUnknownModelCost") and isinstance(cost, (int, float))
                and not isinstance(cost, bool) and 0 <= cost < math.inf):
            counts["cost_usd"] = cost
        model = strip_context_suffix(raw_model) or raw_model
        _merge_cumulative(models, model, counts)
    state = {"line": line_number, "at": at, "usage": models}
    start = record.get("startTime")
    if (isinstance(start, (int, float)) and not isinstance(start, bool)
            and math.isfinite(start) and start > 0):
        state["start_time"] = int(start)
    return state


def _merge_cumulative(models, model, counts):
    """同一基础模型的两份累计相加；成本只有两边都有时才加，否则作废。"""
    current = models.get(model)
    if current is None:
        models[model] = dict(counts)
        return
    for key in SIDE_FIELDS:
        current[key] = int(current.get(key, 0) or 0) + int(counts.get(key, 0) or 0)
    if "cost_usd" in current and "cost_usd" in counts:
        current["cost_usd"] = current["cost_usd"] + counts["cost_usd"]
    else:
        current.pop("cost_usd", None)


def _note_time(line, when, via):
    """记下其他行的写入时刻；附件行改记“附件 → 上一行”。返回记下的时刻。"""
    match = _LINE_TIME.search(line)
    if not match:
        return None
    attachment = _ATTACHMENT.search(line)
    if attachment and attachment.group(1) == match.group(1):
        parent = _LINE_PARENT.match(line)
        via[match.group(1)] = parent.group(1) if parent else None
        return None
    moment = parse_timestamp(match.group(2))
    if moment is None:
        return None
    when[match.group(1)] = moment.timestamp()
    return when[match.group(1)]


def _request_start(parent, when, via):
    for _ in range(_PARENT_HOPS):
        if parent in when:
            return when[parent]
        if parent not in via:
            return None
        parent = via[parent]
    return None


def _attach_timing(events, when, via):
    """同一请求的记录一起算 [生成秒数, 首字延迟]，挂到每条记录上。"""
    groups = {}
    for event in events:
        key = event.get("rid") or event.get("mid")
        if key:
            groups.setdefault(key, []).append(event)
    for group in groups.values():
        end = max(event["_at"] for event in group)
        first = None
        for event in group:
            if event.get("_think"):
                first = event["_at"] - float(event["_think"]) / 1000
                break
        start = _request_start(group[0].get("_parent"), when, via)
        seconds = first_token = None
        if first is not None and end > first:
            seconds = end - first
            if start is not None and first >= start:
                first_token = first - start
        elif start is not None and end > start:
            seconds = end - start
        if seconds:
            timing = [round(seconds, 3), round(first_token, 3) if first_token is not None else None]
            for event in group:
                event["perf"] = timing
    for event in events:
        for temp in ("_at", "_parent", "_think"):
            event.pop(temp, None)


def _parse(handle, offset, line_number, carried_latest):
    """从句柄当前位置往下解析。carried_latest 是续读时切点之前读到的最晚时刻。

    返回 (事件, cost-state, 切点, 读到的偏移)。切点是最后一条完整的用户提问行 [偏移, 行号, 指纹, 此前最晚时刻]。
    """
    events, costs, when, via = [], [], {}, {}
    last_at, running, cut = None, carried_latest, None
    for raw in handle:
        line_number += 1
        line = raw.decode("utf-8", "ignore")
        complete = raw.endswith(b"\n")
        if complete and _USER_LINE.match(line) and not any(m in line for m in _TOOL_RESULT_MARKS):
            # 只在用户提问处切：工具结果可能夹在同一请求的几行中间，从那里续读会把一次请求的计时拆成两半
            cut = [offset, line_number, hashlib.sha1(raw).hexdigest()[:16], running]
        offset += len(raw)
        if complete and '"cost-state"' in line:
            seen = [t for t in (last_at, max(when.values()) if when else None, carried_latest)
                    if t is not None]
            state = _cost_state(line, line_number, max(seen) if seen else None)
            if state:
                costs.append(state)
                continue
        event = _assistant_usage(line) if '"usage"' in line else None
        if event is None:
            noted = _note_time(line, when, via)
            if noted is not None:
                running = noted if running is None else max(running, noted)
            continue
        at = event["_at"]
        if event["eid"]:
            when[event["eid"]] = at
        last_at = at if last_at is None else max(last_at, at)
        running = at if running is None else max(running, at)
        event["line"] = line_number
        events.append(event)
    _attach_timing(events, when, via)
    for event in events:
        _fingerprint_ids(event)
    return events, costs, cut, offset


def _fingerprint_ids(event):
    """消息、请求、行 ID 只用来判断“是不是同一条”，缓存里存指纹不存原文。"""
    for key in _ID_KEYS:
        value = event.get(key)
        if value:
            event[key] = hashlib.sha256(str(value).encode("utf-8")).hexdigest()[:24]


def parse_file(path, size, previous, book):
    """解析一个会话文件，能从上次的切点续读就续读。返回缓存条目（不含签名）。"""
    with open(path, "rb") as handle:
        cut = previous.get("cut") if isinstance(previous, dict) else None
        if cut and isinstance(previous.get("end"), int) and size >= previous["end"]:
            handle.seek(cut[0])
            if hashlib.sha1(handle.readline()).hexdigest()[:16] == cut[2]:
                handle.seek(cut[0])
                events, costs, new_cut, end = _parse(handle, cut[0], cut[1] - 1, cut[3])
                kept = [e for e in previous.get("events", []) if e.get("line", 0) < cut[1]]
                kept_costs = [s for s in previous.get("costs", []) if s.get("line", 0) < cut[1]]
                entry = _entry(kept + events, kept_costs + costs, new_cut or cut, end, book)
                entry["proj"] = previous.get("proj") or entry["proj"]
                return entry
            handle.seek(0)
        events, costs, cut, end = _parse(handle, 0, 0, None)
        return _entry(events, costs, cut, end, book)


def _entry(events, costs, cut, end, book):
    """proj：这个文件里最先出现的工作目录（项目名从它来）。"""
    proj = next((event["_cwd"] for event in events if event.get("_cwd")), None)
    for event in events:
        event.pop("_cwd", None)
        price_event(event, book)
    deduped = [event for _, event in dedupe((None, event) for event in events)]
    return {"events": deduped, "costs": costs, "cut": cut, "end": end, "proj": proj}


# ---------------------------------------------------------------- 成本与去重

def price_event(event, book):
    event["cost"] = book.claude_cost(
        event.get("model"), event["in"], event["out"], event["cr"], event["cw"],
        event.get("cw5"), event.get("cw1"), event.get("ws") or 0,
        fast=event.get("fast") is True, side_call=bool(event.get("side_call")))
    return event


def _token_total(event):
    return sum(int(event.get(key, 0) or 0) for key in TOKEN_KEYS)


def _better(candidate, kept):
    """同一次调用的两份记录里，candidate 是否比 kept 更该保留。"""
    if bool(candidate.get("sidechain")) != bool(kept.get("sidechain")):
        return bool(kept.get("sidechain"))
    for measure in (_token_total, lambda e: float(e.get("cost", 0) or 0)):
        a, b = measure(candidate), measure(kept)
        if a != b:
            return a > b
    return candidate.get("wf", 0) > kept.get("wf", 0)


def dedupe_key(event):
    if event.get("mid"):
        return ("message", event["mid"], event.get("rid"))
    if event.get("eid"):
        return ("event", event["eid"])
    return None


def dedupe(items):
    """[(来源, 事件)] → 去重后的 [(来源, 事件)]，顺序按首次出现。"""
    kept, by_key, by_message = [], {}, {}
    for source, event in items:
        key = dedupe_key(event)
        slot = by_key.get(key) if key is not None else None
        mid = event.get("mid")
        if slot is None and mid:
            for index in by_message.get(mid, ()):
                if event.get("sidechain") or kept[index][1].get("sidechain"):
                    slot = index
                    break
        if slot is not None:
            if _better(event, kept[slot][1]):
                kept[slot] = (source, event)
                if key is not None:
                    by_key[key] = slot
            continue
        by_key_slot = len(kept)
        kept.append((source, event))
        if key is not None:
            by_key[key] = by_key_slot
        if mid:
            by_message.setdefault(mid, []).append(by_key_slot)
    return kept


# ---------------------------------------------------------------- cost-state → 侧调用

def _cumulative_total(usage):
    return sum(int((u or {}).get(key, 0) or 0) for u in usage.values() for key in TOKEN_KEYS)


def _not_more(before, after):
    return all(int((after.get(model) or {}).get(key, 0) or 0) >= int(u.get(key, 0) or 0)
               for model, u in before.items() for key in SIDE_FIELDS)


def _normalized(usage):
    merged = {}
    for raw_model, counts in (usage or {}).items():
        if isinstance(counts, dict):
            _merge_cumulative(merged, strip_context_suffix(raw_model) or raw_model, counts)
    return merged


def _event_epoch(event):
    moment = parse_timestamp(event.get("ts", ""))
    return moment.timestamp() if moment is not None else None


def _sorted_states(entry):
    return sorted((s for s in entry.get("costs") or [] if isinstance(s, dict)),
                  key=lambda s: s.get("line", 0))


def continuations(files, subagent_events):
    """跨文件续接：{新文件: (续接前快照, 快照时刻, 已被原会话覆盖的去重键)}。"""
    info, by_start = {}, {}
    for path, entry in files.items():
        states = _sorted_states(entry)
        if not states:
            continue
        own = entry["events"]
        times = [t for t in (_event_epoch(e) for e in own) if t is not None]
        normalized = []
        for state in states:
            start = state.get("start_time")
            normalized.append((state, _normalized(state.get("usage")), start))
            if isinstance(start, int) and not isinstance(start, bool) and start > 0:
                by_start.setdefault(start, set()).add(path)
        info[path] = {"states": normalized, "own": own, "dir": os.path.dirname(path),
                      "keys": {k for k in map(dedupe_key, own) if k is not None},
                      "earliest": min(times) if times else None}

    def order(earliest, path):
        return (earliest if earliest is not None else math.inf, path)

    result = {}
    for path, me in info.items():
        first = next(((s, u, st) for s, u, st in me["states"] if u), None)
        if first is None:
            continue
        first_state, first_usage, start = first
        if not (isinstance(start, int) and not isinstance(start, bool) and start > 0):
            continue
        siblings = by_start.get(start) or ()
        if len(siblings) < 2:
            continue
        first_at, first_total = first_state.get("at"), _cumulative_total(first_usage)
        best, predecessors = None, []
        for other_path in siblings:
            if other_path == path:
                continue
            other = info[other_path]
            if other["dir"] != me["dir"] and not (me["keys"] & other["keys"]):
                continue
            for state, usage, other_start in other["states"]:
                if other_start != start:
                    continue
                if not any(int(u.get(k, 0) or 0) > 0 for u in usage.values() for k in SIDE_FIELDS):
                    continue
                if not _not_more(usage, first_usage):
                    continue
                at = state.get("at")
                if at is not None and first_at is not None and at > first_at:
                    continue
                total = _cumulative_total(usage)
                earlier = (total < first_total
                           or (at is not None and first_at is not None and at < first_at)
                           or (total == first_total and order(other["earliest"], other_path)
                               < order(me["earliest"], path)))
                if not earlier:
                    continue
                predecessors.append((other_path, state, total))
                rank = (total, at if at is not None else -math.inf,
                        -(other["earliest"] or 0.0), other_path)
                if best is None or rank > best[0]:
                    best = (rank, state, usage)
        if best is None:
            continue
        best_total = best[0][0]
        covered = set()
        for other_path, state, total in predecessors:
            if total > best_total:
                continue
            line, at = state.get("line", 0), state.get("at")
            covered.update(k for k in (dedupe_key(e) for e in info[other_path]["own"]
                                       if e.get("line", 0) < line) if k is not None)
            if at is not None:
                for event in subagent_events.get(other_path, ()):
                    moment = _event_epoch(event)
                    if moment is not None and moment <= at:
                        key = dedupe_key(event)
                        if key is not None:
                            covered.add(key)
        result[path] = (best[2], best[1].get("at"), covered)
    return result


def side_calls(path, entry, subagent_events, book, base=None, base_at=None, covered=None):
    """会话 cost-state 里没写成消息的用量（小模型搜索、压缩上下文等），换算成侧调用记录。"""
    states = _sorted_states(entry)
    if not states:
        return []
    own = entry["events"]
    timed_subagents = [(t, e) for t, e in ((_event_epoch(e), e) for e in subagent_events)
                       if t is not None]
    name = os.path.basename(path)
    result = []
    prev = _normalized(base) if base else {}
    prev_line, prev_at = 0, base_at
    skip = set(covered) if covered else set()
    for state in states:
        line, at = state.get("line", 0), state.get("at")
        usage = _normalized(state.get("usage"))
        if not usage and prev_line == 0 and prev:
            continue
        restart = any(int((usage.get(model) or {}).get(key, 0)) < int(before.get(key, 0))
                      for model, before in prev.items() for key in SIDE_FIELDS)
        start_from = {} if restart else prev

        def counted(event):
            return restart or dedupe_key(event) not in skip

        segment = [e for e in own if prev_line < e.get("line", 0) < line and counted(e)]
        if at is not None:
            segment += [e for t, e in timed_subagents
                        if (prev_at is None or t > prev_at) and t <= at and counted(e)]
        logged = {}
        for _, event in dedupe((path, e) for e in segment):
            model = strip_context_suffix(event.get("model") or "unknown") or "unknown"
            sums = logged.setdefault(model, dict.fromkeys(SIDE_FIELDS, 0))
            for key in SIDE_FIELDS:
                sums[key] += int(event.get(key) or 0)
            sums["cost"] = sums.get("cost", 0.0) + event["cost"]
        for model, now in usage.items():
            before = start_from.get(model) or {}
            spent = {key: int(now.get(key, 0)) - int(before.get(key, 0)) for key in SIDE_FIELDS}
            done = logged.get(model) or {}
            rest = {key: max(0, spent[key] - int(done.get(key, 0))) for key in ("in", "out", "cr", "cw", "ws")}
            if at is None or not any(rest.values()):
                continue
            event = {key: rest[key] for key in TOKEN_KEYS}
            # 先扣掉消息里已知的缓存写档位；剩余缺档位的整笔按 5 分钟档计价
            w5 = max(0, spent["cw5"] - done.get("cw5", 0))
            w1 = max(0, spent["cw1"] - done.get("cw1", 0))
            if w5 + w1 > 0 and event["cw"]:
                event["cw1"] = round(event["cw"] * w1 / (w5 + w1)) if w5 + w1 > event["cw"] else w1
                event["cw5"] = event["cw"] - event["cw1"]
            else:
                event["cw5"] = event["cw1"] = None
            event.update({"model": model, "ws": rest["ws"], "mid": None, "rid": None,
                          "eid": f"cost-state:{name}:{line}:{model}", "sidechain": False,
                          "side_call": True, "line": line,
                          "ts": datetime.fromtimestamp(at, timezone.utc).isoformat()})
            price_event(event, book)
            # 长提示分档按单次请求判断，汇总里看不出来：用 CLI 自报的成本差补足
            if book.has_long_prompt_tier(model):
                latest, earlier = now.get("cost_usd"), (before.get("cost_usd") if before else 0.0)
                if latest is not None and earlier is not None:
                    remaining = latest - earlier - done.get("cost", 0.0)
                    if remaining >= event["cost"] - 1e-9:
                        event["cost"] = max(event["cost"], remaining)
            result.append(event)
        prev, prev_line, prev_at = usage, line, at
        skip = set()
    return result


# ---------------------------------------------------------------- 汇总

def _new_day():
    return {"in": 0, "out": 0, "cr": 0, "cw": 0, "cost": 0.0, "models": {}}


def _add_model(models, name, usage):
    row = models.setdefault(name, {"in": 0, "out": 0, "cr": 0, "cw": 0, "cost": 0.0})
    for key in ("in", "out", "cr", "cw", "cost", "ws", "wf"):
        value = usage.get(key, 0)
        if value:
            row[key] = row.get(key, 0) + value


def _add_day(target, day):
    for key in ("in", "out", "cr", "cw", "cost"):
        target[key] += day.get(key, 0)   # 账本里的天允许缺字段（校验不要求），缺了按 0
    for name, usage in (day.get("models") or {}).items():
        _add_model(target["models"], name, usage)
    if day.get("perf"):
        perf.merge(target.setdefault("perf", {}), day["perf"])


def _number(value):
    return type(value) in (int, float)


def valid_entry(entry):
    """缓存条目的形状是否能直接用（否则丢掉重新解析）。"""
    events, costs, cut = entry.get("events"), entry.get("costs"), entry.get("cut")
    return (isinstance(entry.get("sig"), str) and isinstance(entry.get("end"), int)
            and isinstance(events, list) and isinstance(costs, list)
            and all(isinstance(e, dict) and all(_number(e.get(k)) for k in TOKEN_KEYS)
                    and isinstance(e.get("ts"), str) for e in events)
            and all(isinstance(c, dict) for c in costs)
            and (cut is None or (isinstance(cut, list) and len(cut) == 4
                                 and isinstance(cut[0], int) and isinstance(cut[1], int))))


def scan(book, ranges, cache_dir=None, root=None):
    root = root or log_root()
    manifest = paths.walk_files([root], lambda name: name.endswith(".jsonl")) if os.path.isdir(root) else []
    parts = {"root": root, "files": memo.files_digest(manifest), "rules": RULES_VERSION}
    return memo.run(TOOL, parts, lambda: _scan(book, ranges, cache_dir, manifest), book, ranges, cache_dir)


def _scan(book, ranges, cache_dir, manifest):
    cache = ToolCache(TOOL, RULES_VERSION, cache_dir, valid_entry=valid_entry).load()
    files = {}
    for path, st in manifest:
        signature = f"{st.st_mtime_ns}:{st.st_size}"
        entry = cache.files.get(path)
        if entry and entry.get("sig") == signature:
            for event in entry["events"]:
                price_event(event, book)
        else:
            try:
                entry = parse_file(path, st.st_size, entry, book)
            except OSError:
                memo.mark_incomplete()   # 读不了的文件下一轮重读，本轮结果不留作复用
                continue
            entry["sig"] = signature
            cache.put(path, entry)
        files[path] = entry
    cache.keep_only(files)
    cache.save()
    return summarize(files, manifest, book, ranges)


def summarize(files, manifest, book, ranges):
    subagent_events = {}
    for path, entry in files.items():
        parent = _subagent_parent(path)
        if parent:
            subagent_events.setdefault(parent, []).extend(entry["events"])
    continued = continuations(files, subagent_events)
    items = []
    for path, entry in files.items():
        items.extend((path, event) for event in entry["events"])
        base, base_at, covered = continued.get(path, (None, None, None))
        items.extend((path, event) for event in side_calls(
            path, entry, subagent_events.get(path, ()), book, base, base_at, covered))

    per_file = {path: {} for path in files}
    per_file_hours = {path: {} for path in files}
    for path, event in dedupe(items):
        day_key = local_day(event.get("ts", ""))
        if day_key is None:
            continue
        day = per_file[path].setdefault(day_key, _new_day())
        model = event.get("model") or "unknown"
        for key in ("in", "out", "cr", "cw", "cost"):
            day[key] += event[key]
        _add_model(day["models"], model, event)
        timing = event.get("perf")
        if timing:
            perf.add_sample(day.setdefault("perf", {}), model, event["out"], timing[0],
                            timing[1] if len(timing) > 1 else None)
        hours = per_file_hours[path].setdefault(day_key, [0] * 24)
        hours[parse_timestamp(event["ts"]).astimezone().hour] += _token_total(event)

    live_days, projects = {}, {}
    sessions = {key: set() for key in RANGE_KEYS}
    for path, file_days in per_file.items():
        name = os.path.basename((files[path].get("proj") or "").rstrip("/"))
        for day_key, day in file_days.items():
            _add_day(live_days.setdefault(day_key, _new_day()), day)
            if name:
                projects.setdefault(day_key, set()).add(name)
            for key in ranges.keys_for(day_key):
                sessions[key].add(session_of(path))
    # 项目名随天入账本：日志被清理后回顾页仍能回答“那天在干什么”
    for day_key, names in projects.items():
        live_days[day_key]["projects"] = sorted(names)[:3]

    days = ledger.reconcile("claude", live_days, _ledger_sources(files, per_file, per_file_hours))
    buckets = {key: dict(_new_day(), sessions=sessions[key]) for key in RANGE_KEYS}
    for day_key, day in days.items():
        for key in ranges.keys_for(day_key):
            _add_day(buckets[key], day)

    current, newest = None, -1.0
    for path, st in manifest:
        if st.st_mtime > newest:
            current, newest = path, st.st_mtime
    session = session_of(current) if current else None
    session_total = 0
    if session:
        for path, file_days in per_file.items():
            if session_of(path) == session:
                session_total += sum(day[key] for day in file_days.values() for key in TOKEN_KEYS)

    public = _shared.public_days(days)
    for day_key, hours in _day_hours(per_file_hours).items():
        if day_key in public and not isinstance(public[day_key].get("hours"), list):
            public[day_key]["hours"] = hours
    return {
        "ranges": {key: format_range(bucket, book) for key, bucket in buckets.items()},
        "days": public,
        "project_usage_days": _project_usage(files, per_file),
        "session_name": os.path.basename(session)[:8] if session else "-",
        "session_total": session_total,
    }


def _day_hours(per_file_hours):
    """{日期: 24 个整数}：各会话文件当天每小时的 token 相加。"""
    total = {}
    for file_hours in per_file_hours.values():
        for day_key, hours in file_hours.items():
            row = total.setdefault(day_key, [0] * 24)
            for hour, amount in enumerate(hours):
                row[hour] += amount
    return total


def _project_usage(files, per_file):
    """{日期: {项目路径: 用量}}（形状见 commands/inputs.py）：一个会话文件一个项目，会话标识是文件路径。"""
    usage = {}
    for path, file_days in per_file.items():
        project = files[path].get("proj") or ""
        for day_key, day in file_days.items():
            _shared.add_project_usage(usage, day_key, project, sum(day[key] for key in TOKEN_KEYS),
                                      day["cost"], {model: sum(row.get(key, 0) for key in TOKEN_KEYS)
                                                    for model, row in day["models"].items()}, [path])
    return usage


def _ledger_sources(files, per_file, per_file_hours):
    """账本的来源快照：每个会话文件（按文件名认）当天的贡献，带小时分布。
    还在盘上的会话如果某天不再产生事件（去重改归到别的文件），用同来源的空记录替换账本里的旧快照；
    已经被删掉的日志不动，它的历史留在账本里。"""
    sources = {}
    for path, file_days in per_file.items():
        for day_key, day in file_days.items():
            target = sources.setdefault(os.path.basename(path), {})
            merged = ledger.combine(target.get(day_key, {}), day)
            merged["hours"] = list(per_file_hours[path][day_key])
            merged["_accounting_version"] = ledger.CLAUDE_ACCOUNTING_VERSION
            target[day_key] = merged
    active = ledger.active()
    stored = active.stored_days("claude") if active else {}
    if stored:
        live_identities = {}
        for path in files:
            live_identities.setdefault(os.path.basename(path), set()).update(per_file[path])
        for identity, live_keys in live_identities.items():
            source = ledger.source_id(identity)
            for day_key, kept in stored.items():
                if day_key in live_keys or not isinstance(kept, dict):
                    continue
                previous = (kept.get("_sources") or {}).get(source)
                if isinstance(previous, dict) and ledger.token_sum(previous, "claude"):
                    sources.setdefault(identity, {})[day_key] = {
                        "_accounting_version": ledger.CLAUDE_ACCOUNTING_VERSION}
    return sources


def format_range(bucket, book):
    prompt = bucket["cr"] + bucket["cw"] + bucket["in"]
    rows = []
    for name, usage in sorted(bucket["models"].items(), key=lambda kv: -kv[1]["cost"]):
        price = book.price(name)
        row = {"name": display_name(name), "in": usage["in"], "out": usage["out"],
               "cr": usage["cr"], "cw": usage["cw"], "cost": usage["cost"],
               "pin": price["in"], "pout": price["out"], "pcr": price["cache_read"]}
        if usage.get("ws", 0) > 0:
            row["web_searches"] = usage["ws"]
        if usage.get("wf", 0) > 0:
            row["web_fetches"] = usage["wf"]
        rows.append(row)
    return {"hit": (bucket["cr"] / prompt * 100) if prompt else 0.0,
            "in": bucket["in"], "out": bucket["out"], "cr": bucket["cr"], "cw": bucket["cw"],
            "cost": bucket["cost"], "models": rows, "sessions": len(bucket["sessions"]),
            "perf": perf.summary(bucket.get("perf"), display_name)}
