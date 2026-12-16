"""Qoder 系列的用量：QoderWork 桌面版、Qoder IDE、Qoder CLI（国际版 / 国内版）。

口径见 docs/collector-spec/qoder.md。
- QoderWork：agents.db，助手消息的 metadata 带 token、耗时、轮数，子会话带上下文占用；
- Qoder IDE：local.db 的 chat_message 带 token_info（默认不读，要在 ~/.tokei/config.json 打开 qoder_ide_enabled）；
- Qoder CLI：~/.qoder/projects（国内版 ~/.qoder-cn/projects）下的会话记录，格式与 Claude Code 相近，
  用量按点数（credits）计，不估美元。
"""

import glob
import json
import os
from datetime import date

from ..core import ledger, paths, perf
from ..core.cache import ToolCache
from ..core.timeutil import RANGE_KEYS, parse_timestamp
from . import _shared

RULES_VERSION = 2   # 逐日带小时分布


def _first_file(candidates):
    return next((path for path in candidates if os.path.isfile(path)), None)


def _app_support(*parts):
    return os.path.join(paths.home(), "Library", "Application Support", *parts)


def _valid_day(day_key):
    try:
        date.fromisoformat(day_key)
        return True
    except (TypeError, ValueError):
        return False


# ================================================================ QoderWork

def work_db():
    return _first_file(paths.candidates("TOKEI_QODER_DB", _app_support("QoderWork", "data", "agents.db")))


_WORK_DAYS = """
    SELECT date(created_at,'unixepoch','localtime') AS day, COUNT(*), COUNT(DISTINCT chat_id),
           COALESCE(SUM(json_extract(metadata,'$.inputTokens')),0),
           COALESCE(SUM(json_extract(metadata,'$.outputTokens')),0),
           COALESCE(SUM(json_extract(metadata,'$.durationMs')),0),
           COALESCE(SUM(json_extract(metadata,'$.numTurns')),0)
    FROM messages WHERE metadata!='{}' AND role='assistant' GROUP BY day"""
_WORK_HOURS = """
    SELECT date(created_at,'unixepoch','localtime') AS day,
           CAST(strftime('%H',created_at,'unixepoch','localtime') AS INTEGER),
           COALESCE(SUM(json_extract(metadata,'$.inputTokens')),0) +
           COALESCE(SUM(json_extract(metadata,'$.outputTokens')),0)
    FROM messages WHERE metadata!='{}' AND role='assistant'
    GROUP BY day, strftime('%H',created_at,'unixepoch','localtime')"""
_WORK_CONTEXT = """
    SELECT date(created_at,'unixepoch','localtime') AS day,
           AVG(CASE WHEN json_extract(ext,'$.contextUsageSnapshot.percentage')>0
                    THEN json_extract(ext,'$.contextUsageSnapshot.percentage') END)
    FROM sub_chats WHERE ext IS NOT NULL AND ext != '{}' GROUP BY day"""
_WORK_SUB_CHATS = """
    SELECT date(created_at,'unixepoch','localtime') AS day, COUNT(*)
    FROM sub_chats WHERE created_at IS NOT NULL GROUP BY day"""


def read_work_db(path):
    """{days, model}。某一步查询失败（老版本缺表）就停在那里，前面查到的照用。"""
    days, sub_chats, model = {}, {}, None
    connection = None
    try:
        connection = _shared.open_sqlite(path)
        connection.execute("PRAGMA query_only=ON")
        # 只算助手消息：用户消息也可能带 metadata，会把任务数算多
        for day, calls, sessions, inp, out, duration, turns in connection.execute(_WORK_DAYS):
            if day:
                days[day] = {"calls": calls, "sessions": sessions, "in": int(inp or 0), "out": int(out or 0),
                             "duration": int(duration or 0), "turns": int(turns or 0), "ctx_ratio": 0.0,
                             "hours": [0] * 24}
        for day, hour, tokens in connection.execute(_WORK_HOURS):
            if day in days and hour is not None:
                days[day]["hours"][int(hour)] += int(tokens or 0)
        for day, ratio in connection.execute(_WORK_CONTEXT):
            if day and ratio and day in days:
                days[day]["ctx_ratio"] = float(ratio)
        for day, count in connection.execute(_WORK_SUB_CHATS):
            if day:
                sub_chats[day] = int(count)
        row = connection.execute("SELECT value FROM app_settings WHERE key='modelLevel'").fetchone()
        if row:
            model = row[0].strip('"')
    except Exception:
        pass
    finally:
        if connection is not None:
            connection.close()
    for day_key, day in days.items():
        day["sub_agents"] = int(sub_chats.get(day_key, 0) or 0)
    return {"days": days, "model": model}


def scan_work(book, ranges, cache_dir=None):
    path = work_db()
    cache = ToolCache("qoderwork", RULES_VERSION, cache_dir).load()
    data = {"days": {}, "model": None}
    if path:
        signature = _shared.sqlite_signature(path)
        key = os.path.realpath(path)
        entry = cache.files.get(key)
        if signature and entry and entry.get("sig") == signature:
            data = entry
        elif signature:
            data = dict(read_work_db(path), sig=signature)
            cache.put(key, data)
        cache.keep_only({key} if signature else set())
    else:
        cache.keep_only(set())
    cache.save()

    fields = ("in", "out", "sessions", "calls", "sub_agents", "duration", "turns")
    buckets = {key: dict(dict.fromkeys(fields, 0), ctx_sum=0.0, ctx_count=0) for key in RANGE_KEYS}
    days = data.get("days") or {}
    for day_key, day in ledger.reconcile("qoderwork", days).items():
        for key in ranges.keys_for(day_key):
            bucket = buckets[key]
            for field in fields:
                bucket[field] += day.get(field, 0)
            if day.get("ctx_ratio", 0) > 0:   # 上下文占用按调用次数加权平均
                bucket["ctx_sum"] += day["ctx_ratio"] * day["calls"]
                bucket["ctx_count"] += day["calls"]
    result = {}
    for key, bucket in buckets.items():
        row = {field: bucket[field] for field in fields}
        row["ctx"] = (bucket["ctx_sum"] / bucket["ctx_count"] * 100) if bucket["ctx_count"] else 0.0
        result[key] = row
    return {"ranges": result, "model": data.get("model"), "days": days}


# ================================================================ Qoder IDE

def ide_enabled():
    config = _shared.read_json(os.path.join(paths.user_dir(), "config.json"), {})
    return isinstance(config, dict) and bool(config.get("qoder_ide_enabled"))


def ide_db():
    return _first_file(paths.candidates(
        "TOKEI_QODER_IDE_DB", _app_support("Qoder", "SharedClientCache", "cache", "db", "local.db")))


_IDE_WHERE = "token_info IS NOT NULL AND token_info != ''"
_IDE_DAYS = f"""
    SELECT date(gmt_create/1000, 'unixepoch', 'localtime') AS day,
           COALESCE(SUM(json_extract(token_info, '$.prompt_tokens')), 0),
           COALESCE(SUM(json_extract(token_info, '$.completion_tokens')), 0),
           COALESCE(SUM(json_extract(token_info, '$.cached_tokens')), 0),
           COUNT(DISTINCT request_id), COUNT(*)
    FROM chat_message WHERE {_IDE_WHERE} GROUP BY day"""
_IDE_HOURS = f"""
    SELECT date(gmt_create/1000, 'unixepoch', 'localtime') AS day,
           CAST(strftime('%H', gmt_create/1000, 'unixepoch', 'localtime') AS INTEGER),
           COALESCE(SUM(json_extract(token_info, '$.prompt_tokens')), 0) +
           COALESCE(SUM(json_extract(token_info, '$.completion_tokens')), 0)
    FROM chat_message WHERE {_IDE_WHERE}
    GROUP BY day, strftime('%H', gmt_create/1000, 'unixepoch', 'localtime')"""
_IDE_SESSIONS = f"""
    SELECT date(gmt_create/1000, 'unixepoch', 'localtime') AS day, session_id
    FROM chat_message WHERE {_IDE_WHERE} GROUP BY day, session_id"""
# 每个请求从第一条到最后一条消息的时长，按天相加（秒，整除）
_IDE_DURATION = """
    SELECT date(min_ts/1000, 'unixepoch', 'localtime') AS day, SUM(max_ts - min_ts) / 1000
    FROM (SELECT request_id, MIN(gmt_create) AS min_ts, MAX(gmt_create) AS max_ts
          FROM chat_message GROUP BY request_id HAVING COUNT(*) > 1) GROUP BY day"""
_IDE_MODEL = """
    SELECT json_extract(model_info, '$.model_key') FROM chat_message
    WHERE model_info IS NOT NULL AND model_info != '' ORDER BY gmt_create DESC LIMIT 1"""


def read_ide_db(path):
    """{days, model}。某一步查询失败就停在那里，前面查到的照用。"""
    days, model = {}, None
    connection = None
    try:
        connection = _shared.open_sqlite(path)
        connection.execute("PRAGMA query_only=ON")
        for day, inp, out, cached, calls, messages in connection.execute(_IDE_DAYS):
            if day:
                days[day] = {"in": int(inp), "out": int(out), "cached": int(cached), "session_ids": [],
                             "sub_agent_ids": [], "calls": int(calls), "messages": int(messages), "duration": 0,
                             "hours": [0] * 24}
        for day, hour, tokens in connection.execute(_IDE_HOURS):
            if day in days and hour is not None:
                days[day]["hours"][int(hour)] += int(tokens or 0)
        sub_agents = set()
        try:
            for (sid,) in connection.execute(
                    "SELECT session_id FROM chat_session WHERE session_type LIKE 'agent_sub_%'"):
                sub_agents.add(sid)
        except Exception:
            pass
        for day, sid in connection.execute(_IDE_SESSIONS):
            if day and day in days and sid:
                days[day]["sub_agent_ids" if sid in sub_agents else "session_ids"].append(sid)
        for day, seconds in connection.execute(_IDE_DURATION):
            if day and day in days:
                days[day]["duration"] = int(seconds)
        row = connection.execute(_IDE_MODEL).fetchone()
        if row and row[0]:
            model = row[0]
    except Exception:
        pass
    finally:
        if connection is not None:
            connection.close()
    return {"days": days, "model": model}


def scan_ide(book, ranges, cache_dir=None):
    fields = ("in", "out", "cached", "calls", "messages", "duration")
    data = {"days": {}, "model": None}
    cache = ToolCache("qoder", RULES_VERSION, cache_dir).load()
    enabled = ide_enabled()
    path = ide_db() if enabled else None
    signature = _shared.sqlite_signature(path) if path else None
    if signature:
        key = os.path.realpath(path)
        entry = cache.files.get(key)
        if entry and entry.get("sig") == signature:
            data = entry
        else:
            data = dict(read_ide_db(path), sig=signature)
            cache.put(key, data)
        cache.keep_only({key})
    else:
        cache.keep_only(set())
    cache.save()

    buckets = {key: dict(dict.fromkeys(fields, 0), sessions=set(), sub_agents=set()) for key in RANGE_KEYS}
    days = data.get("days") or {}
    merged = ledger.reconcile("qoder_ide", days) if enabled else days   # 没开启时绝不碰账本
    for day_key, day in merged.items():
        for key in ranges.keys_for(day_key):
            bucket = buckets[key]
            for field in fields:
                bucket[field] += day.get(field, 0)
            bucket["sessions"].update(day.get("session_ids") or [])
            bucket["sub_agents"].update(day.get("sub_agent_ids") or [])
    result = {}
    for key, b in buckets.items():
        # prompt_tokens 含缓存；输入按非缓存部分展示（与 Codex、Gemini 一致）
        result[key] = {"in": max(b["in"] - b["cached"], 0), "out": b["out"], "cached": b["cached"],
                       "sessions": len(b["sessions"]), "sub_agents": len(b["sub_agents"]),
                       "calls": b["calls"], "messages": b["messages"],
                       "ctx": (b["cached"] / b["in"] * 100) if b["in"] else 0.0, "duration": b["duration"]}
    output = {"ranges": result, "model": data.get("model")}
    if path:
        output["days"] = days
    return output


# ================================================================ Qoder CLI

CLI_DIRS = {"qodercli": (".qoder", "TOKEI_QODERCLI_DIR"), "qodercli_cn": (".qoder-cn", "TOKEI_QODERCLI_CN_DIR")}
_TOKENS = ("in", "out", "cr", "cw")
CLI_LEDGER_VERSION = 1   # 账本里 Qoder CLI 口径的版本
_IDLE_GAP = 300    # 相邻两条消息间隔超过 5 分钟不算活跃时长


def cli_dir(tool):
    folder, env_name = CLI_DIRS[tool]
    return os.path.abspath(os.path.expanduser(
        os.environ.get(env_name, os.path.join(paths.home(), folder, "projects"))))


def cli_files(root):
    if not os.path.isdir(root):
        return []
    found = glob.glob(os.path.join(root, "*", "*.jsonl"))
    found += glob.glob(os.path.join(root, "*", "*", "subagents", "*.jsonl"))
    return sorted(set(found))


def estimate_tokens(text):
    """没有用量记录时按字数估：汉字和全角字符约 1 token，其余约 4 个字符 1 token。"""
    if not isinstance(text, str) or not text:
        return 0.0
    wide = sum(1 for ch in text if "　" <= ch <= "鿿" or "＀" <= ch <= "￯")
    return wide + (len(text) - wide) / 4


def _int(value):
    try:
        return max(int(value or 0), 0)
    except (TypeError, ValueError, OverflowError):
        return 0


def message_usage(message):
    """消息的 usage → 新输入、输出、缓存读写、点数（input_tokens 含缓存读写）。"""
    usage = message.get("usage")
    usage = usage if isinstance(usage, dict) else {}
    raw_in = _int(usage.get("input_tokens"))
    cr = _int(usage.get("cache_read_input_tokens"))
    if "cache_creation_input_tokens" in usage:
        cw = _int(usage.get("cache_creation_input_tokens"))
    else:
        creation = usage.get("cache_creation")
        creation = creation if isinstance(creation, dict) else {}
        cw = sum(_int(creation.get(k)) for k in ("ephemeral_5m_input_tokens", "ephemeral_1h_input_tokens"))
    out = _int(usage.get("output_tokens"))
    credits = usage.get("credits")
    if credits is None:
        credits = usage.get("original_credits")
    try:
        credits = max(float(credits or 0), 0.0)
    except (TypeError, ValueError):
        credits = 0.0
    request = usage.get("request_id")
    return {"in": max(raw_in - cr - cw, 0), "out": out, "cr": cr, "cw": cw, "credits": credits,
            "usage_available": raw_in + out + cr + cw > 0, "request_id": str(request) if request else None}


def merge_response(existing, candidate):
    """同一次回复的几行（流式分段、重写）合成一条：token 取多的那行，点数和估算取大，工具取并集。"""
    if existing is None:
        return dict(candidate)
    tokens = lambda event: sum(event.get(k, 0) for k in _TOKENS)
    bigger = tokens(candidate) > tokens(existing)
    merged = dict(candidate if bigger else existing)
    other = existing if bigger else candidate
    merged["credits"] = max(float(existing.get("credits", 0) or 0), float(candidate.get("credits", 0) or 0))
    merged["tools"] = sorted(set(existing.get("tools") or []) | set(candidate.get("tools") or []))
    merged["est"] = max(float(existing.get("est", 0) or 0), float(candidate.get("est", 0) or 0))
    merged["usage_available"] = bool(existing.get("usage_available") or candidate.get("usage_available"))
    if not merged.get("model"):
        merged["model"] = other.get("model")
    # 开始取最早的触发时刻，结束取最后一行
    starts = [v for v in (existing.get("start"), candidate.get("start")) if v]
    ends = [v for v in (existing.get("end"), candidate.get("end")) if v]
    if starts:
        merged["start"] = min(starts)
    if ends:
        merged["end"] = max(ends)
    return merged


def _assistant_estimate(content, response_id):
    estimate, tools = 0.0, set()
    if not isinstance(content, list):
        return estimate, tools
    for index, block in enumerate(content):
        if not isinstance(block, dict):
            continue
        kind = block.get("type")
        if kind == "tool_use":
            tools.add(str(block.get("id") or f"{response_id}:{index}"))
            try:
                estimate += estimate_tokens(json.dumps(block.get("input") or {}, ensure_ascii=False))
            except (TypeError, ValueError):
                pass
        elif kind == "text":
            estimate += estimate_tokens(block.get("text"))
        elif kind == "thinking":
            estimate += estimate_tokens(block.get("thinking"))
    return estimate, tools


def parse_cli_file(path):
    """一个会话记录 → {days: {日: {turns, est, active}}, responses: [回复], model}。"""
    days, responses, by_message, model = {}, {}, {}, None
    previous = trigger = None   # trigger：最近一条用户消息或工具结果的时刻，下一次回复从这里算起
    with open(path, "r", encoding="utf-8", errors="replace") as handle:
        for line_number, line in enumerate(handle, 1):
            line = line.strip()
            if not line:
                continue
            try:
                row = json.loads(line)
            except ValueError:
                continue
            if not isinstance(row, dict):
                continue
            kind = row.get("type")
            if kind == "runtime-config":
                if row.get("model"):
                    model = row["model"]
                continue
            if kind not in ("user", "assistant"):
                continue
            stamp = parse_timestamp(row.get("timestamp")) if isinstance(row.get("timestamp"), str) else None
            if stamp is None:
                continue
            local = stamp.astimezone()
            day_key = local.date().isoformat()
            day = days.setdefault(day_key, {"turns": 0, "est": 0.0, "active": 0.0})
            moment = local.timestamp()
            if previous is not None and 0 < moment - previous <= _IDLE_GAP:
                day["active"] += moment - previous
            previous = moment
            message = row.get("message")
            message = message if isinstance(message, dict) else {}
            content = message.get("content")
            if kind == "assistant":
                usage = message_usage(message)
                message_id = message.get("id")
                prior = None
                if usage["request_id"]:
                    # 带请求 ID 的行以请求 ID 为准；同一消息之前按消息 ID 记的那条并过来
                    response_id = usage["request_id"]
                    if message_id:
                        key = str(message_id)
                        prior = None if key in by_message else responses.pop(key, None)
                        by_message[key] = response_id
                elif message_id and str(message_id) in by_message:
                    response_id = by_message[str(message_id)]
                else:
                    response_id = str(message_id or row.get("uuid") or row.get("id") or f"{path}:{line_number}")
                estimate, tools = _assistant_estimate(content, response_id)
                event_model = message.get("model") or model
                if event_model:
                    model = event_model
                event = {"id": str(response_id), "day": day_key, "hour": local.hour, "model": event_model,
                         "est": estimate, "tools": sorted(tools), "start": trigger, "end": moment, **usage}
                existing = responses.get(str(response_id))
                if prior is not None:
                    existing = merge_response(existing, prior)
                responses[str(response_id)] = merge_response(existing, event)
            else:
                trigger = moment
                if not row.get("isMeta") and not row.get("isSidechain"):
                    if isinstance(content, str):
                        texts = [content]
                    elif isinstance(content, list):
                        texts = [b.get("text") for b in content if isinstance(b, dict) and b.get("type") == "text"]
                    else:
                        texts = []
                    # < 开头的是命令输出、系统提示，不是用户自己打的
                    texts = [t for t in texts if isinstance(t, str) and t and not t.startswith("<")]
                    if texts:
                        day["turns"] += 1
                        day["est"] += sum(estimate_tokens(t) for t in texts)
    return {"days": days, "responses": list(responses.values()), "model": model}


def _new_cli_day():
    return {"in": 0, "out": 0, "cr": 0, "cw": 0, "credits": 0.0, "usage_calls": 0, "calls": 0, "tools": 0,
            "est": 0, "duration": 0, "models": {}, "hours": [0] * 24, "_cost_version": CLI_LEDGER_VERSION}


def cli_days(responses):
    days = {}
    for event in responses.values():
        day_key = event.get("day")
        if not _valid_day(day_key):
            continue
        day = days.setdefault(day_key, _new_cli_day())
        day["calls"] += 1
        day["tools"] += len(event.get("tools") or [])
        day["est"] += int(event.get("est", 0))
        day["credits"] += float(event.get("credits", 0.0) or 0.0)
        total = 0
        for field in _TOKENS:
            value = int(event.get(field, 0) or 0)
            day[field] += value
            total += value
        if event.get("usage_available") and total > 0:
            day["usage_calls"] += 1
        hour = event.get("hour")
        if isinstance(hour, int) and 0 <= hour < 24:
            day["hours"][hour] += total
        start, end = event.get("start"), event.get("end")
        if start and end and end > start:
            # 端到端：从触发它的消息算到最后一行
            perf.add_sample(day.setdefault("perf", {}), event.get("model"), int(event.get("out", 0) or 0),
                            end - start)
        name = event.get("model")
        if name and (total > 0 or event.get("credits", 0)):
            row = day["models"].setdefault(name, {"in": 0, "out": 0, "cr": 0, "cw": 0, "credits": 0.0})
            for field in _TOKENS:
                row[field] += int(event.get(field, 0) or 0)
            row["credits"] += float(event.get("credits", 0.0) or 0.0)
    return days


def valid_cli_entry(entry):
    return (isinstance(entry.get("sig"), str) and isinstance(entry.get("mtime"), int)
            and isinstance(entry.get("days"), dict) and isinstance(entry.get("responses"), list)
            and all(isinstance(e, dict) and isinstance(e.get("id"), str) for e in entry["responses"]))


def scan_cli(book, ranges, cache_dir=None, tool="qodercli"):
    root = cli_dir(tool)
    if ledger.active():
        ledger.active().prepare_qodercli(tool)
    cache = ToolCache(tool, RULES_VERSION, cache_dir, valid_entry=valid_cli_entry).load()
    entries = {}
    for path in cli_files(root):
        try:
            st = os.stat(path)
        except OSError:
            continue
        signature = f"{st.st_size}|{st.st_mtime_ns}"
        entry = cache.files.get(path)
        if not entry or entry.get("sig") != signature:
            try:
                entry = dict(parse_cli_file(path), sig=signature, mtime=st.st_mtime_ns)
            except OSError:
                continue
            cache.put(path, entry)
        entries[path] = entry
    cache.keep_only(entries)
    cache.save()

    # 同一次回复可能写在几个文件里（主会话和子代理），按回复 ID 合并
    responses, model, newest = {}, None, -1
    for path, entry in entries.items():
        for event in entry["responses"]:
            responses[event["id"]] = merge_response(responses.get(event["id"]), event)
        if entry.get("model") and entry["mtime"] > newest:
            newest, model = entry["mtime"], entry["model"]
    days = cli_days(responses)

    sessions = {key: set() for key in RANGE_KEYS}
    sub_agents = {key: set() for key in RANGE_KEYS}
    turns = dict.fromkeys(RANGE_KEYS, 0)
    for path, entry in entries.items():
        is_sub = (os.sep + "subagents" + os.sep) in path
        for day_key, day in entry["days"].items():
            if not _valid_day(day_key):
                continue
            target = days.setdefault(day_key, _new_cli_day())
            target["est"] += int(day.get("est", 0))
            target["duration"] += int(day.get("active", 0.0) * 1000)
            for key in ranges.keys_for(day_key):
                if is_sub:
                    sub_agents[key].add(path)
                else:
                    sessions[key].add(path)
                    turns[key] += day.get("turns", 0)

    counters = ("in", "out", "cr", "cw", "calls", "tools", "usage_calls", "est", "duration")
    merged_days = ledger.reconcile(tool, days)
    result = {}
    for key in RANGE_KEYS:
        bucket = dict(dict.fromkeys(counters, 0), credits=0.0, models={})
        for day_key, day in merged_days.items():
            if key not in ranges.keys_for(day_key):
                continue
            for field in counters:
                bucket[field] += int(day.get(field, 0) or 0)
            bucket["credits"] += float(day.get("credits", 0.0) or 0.0)
            if day.get("perf"):
                perf.merge(bucket.setdefault("perf", {}), day["perf"])
            for name, usage in day["models"].items():
                row = bucket["models"].setdefault(name, {"in": 0, "out": 0, "cr": 0, "cw": 0, "credits": 0.0})
                for field in _TOKENS:
                    row[field] += int(usage.get(field, 0) or 0)
                row["credits"] += float(usage.get("credits", 0.0) or 0.0)
        prompt = bucket["in"] + bucket["cr"] + bucket["cw"]
        result[key] = {"in": bucket["in"], "out": bucket["out"], "sessions": len(sessions[key]),
                       "calls": bucket["calls"], "sub_agents": len(sub_agents[key]), "turns": turns[key],
                       "duration": bucket["duration"], "ctx": 0.0, "cr": bucket["cr"], "cw": bucket["cw"],
                       "credits": bucket["credits"], "usage_calls": bucket["usage_calls"],
                       "usage_available": bool(bucket["usage_calls"]),
                       "hit": (bucket["cr"] / prompt * 100) if prompt else 0.0,
                       "models": _shared.unpriced_model_rows(bucket["models"], book),
                       "tools": bucket["tools"], "est": int(bucket["est"]),
                       "perf": _shared.perf_summary(bucket.get("perf"), book)}
    return {"ranges": result, "model": model, "days": days}


def scan_cli_cn(book, ranges, cache_dir=None):
    return scan_cli(book, ranges, cache_dir, tool="qodercli_cn")
