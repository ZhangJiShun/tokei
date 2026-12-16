"""WorkBuddy、WorkBuddy 国际版、CodeBuddy 的用量：会话 JSONL 里每条带 usage 的记录是一次模型调用。

口径见 docs/collector-spec/workbuddy.md。三个工具同一种格式，各读各的目录、各算各的：
- workbuddy     ~/.workbuddy/projects/**/*.jsonl
- workbuddy_ai  ~/.workbuddy-ai/projects/**/*.jsonl
- codebuddy     $TOKEI_CODEBUDDY_DIR 或 ~/.codebuddy/projects/**/*.jsonl
日志不带美元成本，按价格表估；没有公开价的模型记 0。CodeBuddy 只认价格表里的精确型号。
同级 logs/ 下的运行日志有每个请求的首字和流式总耗时，有就用它算速度，没有退回会话记录推算的端到端耗时。
"""

import glob
import hashlib
import json
import math
import os
import re
from datetime import datetime

from ..core import ledger, memo, paths, perf
from ..core.cache import ToolCache
from ..core.models import display_name
from ..core.timeutil import RANGE_KEYS, parse_timestamp
from . import _shared

RULES_VERSION = 2   # 记录带小时、会话带项目名

# 记录里只有含这些字样的行才可能带用量（或工作目录）；其余行只看是不是“用户消息 / 工具结果”
_INTERESTING = ('"usage"', '"rawUsage"', '"cwd"')
_TRIGGER = re.compile(r'"type"\s*:\s*"function_call_result"|"role"\s*:\s*"user"')
_LINE_TIME = re.compile(r'"timestamp"\s*:\s*"?([0-9][0-9T:.+\-Z]*)"?')
# 运行日志：requestId 就是会话记录里的 providerData.messageId，两个时长都从发出请求算起
_LOG_FIRST = re.compile(r"First meaningful token received: [^\n]*?requestId=([0-9a-f]+), ttft=(\d+)ms")
_LOG_DONE = re.compile(r"Stream completed: [^\n]*?requestId=([0-9a-f]+),[^\n]*?elapsed=(\d+)ms")

_INPUT_KEYS = ("input_tokens", "inputTokens", "input", "prompt_tokens")
_OUTPUT_KEYS = ("output_tokens", "outputTokens", "output", "completion_tokens")
_CACHE_READ_KEYS = ("cache_read_input_tokens", "cacheReadInputTokens", "cache_read", "cacheRead",
                    "cached_tokens", "cachedTokens")
_CACHE_WRITE_KEYS = ("cache_creation_input_tokens", "cacheCreationInputTokens", "cache_write_input_tokens",
                     "cacheWriteInputTokens", "prompt_cache_write_tokens", "cache_write", "cacheWrite")
_DETAIL_KEYS = ("inputTokensDetails", "input_tokens_details", "prompt_tokens_details")
_TOTAL_KEYS = ("total_tokens", "totalTokens", "total")


# ---------------------------------------------------------------- 位置

def project_root(tool):
    home = paths.home()
    if tool == "workbuddy":
        return os.path.join(home, ".workbuddy", "projects")
    if tool == "workbuddy_ai":
        return os.path.join(home, ".workbuddy-ai", "projects")
    configured = os.environ.get("TOKEI_CODEBUDDY_DIR") or os.path.join(home, ".codebuddy", "projects")
    return os.path.abspath(os.path.expanduser(configured))


def _files(directory, pattern):
    if not os.path.isdir(directory):
        return []
    return sorted(glob.glob(os.path.join(directory, "**", pattern), recursive=True))


# ---------------------------------------------------------------- 数字与时间

def _first_count(source, keys):
    """按顺序找第一个能读成整数的键（小数截断，负数当 0）；都没有返回 None。"""
    if not isinstance(source, dict):
        return None
    for key in keys:
        if key not in source or isinstance(source[key], bool):
            continue
        try:
            return max(int(source[key]), 0)
        except (TypeError, ValueError, OverflowError):
            continue
    return None


def _first_amount(source, keys):
    if not isinstance(source, dict):
        return None
    for key in keys:
        if key not in source or isinstance(source[key], bool):
            continue
        try:
            value = float(source[key])
        except (TypeError, ValueError):
            continue
        if math.isfinite(value):
            return max(value, 0.0)
    return None


def _cached_in_details(value):
    """inputTokensDetails 之类：一个对象或一组对象，里面的 cached_tokens 加起来。"""
    keys = ("cached_tokens", "cachedTokens")
    if isinstance(value, dict):
        return _first_count(value, keys) or 0
    if isinstance(value, list):
        return sum(_first_count(item, keys) or 0 for item in value if isinstance(item, dict))
    return 0


def _moment(value):
    """记录时刻：秒或毫秒数字，或 ISO 字符串 → 本地时间。"""
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        seconds = float(value) / 1000 if value > 10_000_000_000 else float(value)
        try:
            return datetime.fromtimestamp(seconds).astimezone()
        except (OSError, OverflowError, ValueError):
            return None
    if isinstance(value, str):
        parsed = parse_timestamp(value)
        return parsed.astimezone() if parsed else None
    return None


def _epoch(value):
    """“上一个用户消息 / 工具结果”的时刻（秒）：纯数字按秒或毫秒，否则按 ISO。"""
    text = str(value or "").strip()
    if text.isdigit():
        number = int(text)
        return number / 1000 if number > 10 ** 11 else float(number)
    parsed = parse_timestamp(text)
    return parsed.timestamp() if parsed else None


# ---------------------------------------------------------------- 一条记录

def usage_of(item, model_id_first=False):
    """一行记录 → 一次调用的用量（不含成本）；没有用量、点数或时间返回 None。

    用量可能出现在 message.usage、providerData.usage、providerData.rawUsage 三处，是同一次调用的不同写法：
    输入输出取第一处非零的，缓存读写、点数取三处里最大的；有 total 等于输入加输出时说明输入含缓存，扣掉。
    """
    message = item.get("message") or {}
    message = message if isinstance(message, dict) else {}
    provider = item.get("providerData") or message.get("providerData") or {}
    provider = provider if isinstance(provider, dict) else {}
    sources = [s for s in (message.get("usage") or {}, provider.get("usage") or {}, provider.get("rawUsage") or {})
               if isinstance(s, dict) and s]

    credits = max((_first_amount(s, ("credit", "credits")) or 0.0 for s in sources), default=0.0)
    input_total = output = None
    for source in sources:
        inp, out = _first_count(source, _INPUT_KEYS) or 0, _first_count(source, _OUTPUT_KEYS) or 0
        if inp + out > 0:
            input_total, output = inp, out
            break
    if input_total is None:
        if credits <= 0:
            return None
        input_total = output = 0

    cache_read = max((v for s in sources for v in (
        _first_count(s, _CACHE_READ_KEYS) or 0, _first_count(s, ("prompt_cache_hit_tokens",)) or 0,
        *(_cached_in_details(s.get(key)) for key in _DETAIL_KEYS))), default=0)
    cache_write = max((_first_count(s, _CACHE_WRITE_KEYS) or 0 for s in sources), default=0)
    totals = [t for t in (_first_count(s, _TOTAL_KEYS) for s in sources) if t is not None]
    if input_total + output in totals:
        cache_read = min(cache_read, input_total)
        cache_write = min(cache_write, max(input_total - cache_read, 0))
        fresh = max(input_total - cache_read - cache_write, 0)
    else:
        fresh = input_total

    stamp = item.get("timestamp") or message.get("timestamp")
    when = _moment(stamp)
    if when is None:
        return None
    first, second = ("requestModelId", "requestModelName") if model_id_first else ("requestModelName", "requestModelId")
    model = (provider.get(first) or provider.get(second) or provider.get("model") or message.get("model")
             or item.get("model") or "unknown")
    return {"ts": when.timestamp(), "date": when.date().isoformat(), "hour": when.hour, "stamp": str(stamp),
            "in": fresh, "out": output, "cr": cache_read, "cw": cache_write, "credits": credits,
            "model": str(model), "mid": str(provider.get("messageId") or ""),
            "item": str(item.get("id") or provider.get("messageId") or "")}


def read_session(path, tool):
    """一个会话文件 → 调用记录列表（含去重键、会话 ID、可推算时的端到端耗时）。"""
    records = []
    project = None
    session = os.path.splitext(os.path.basename(path))[0]
    trigger = None   # 最近一个用户消息 / 工具结果的时刻：下一次生成从这里开始
    with open(path, "r", encoding="utf-8", errors="ignore") as handle:
        for line_no, line in enumerate(handle, 1):
            if not any(key in line for key in _INTERESTING):
                head = line[:600]
                if _TRIGGER.search(head):
                    stamp = _LINE_TIME.search(head)
                    if stamp:
                        trigger = _epoch(stamp.group(1))
                continue
            try:
                item = json.loads(line)
            except (ValueError, RecursionError):   # 嵌套极深的行只跳过这一行
                continue
            if not isinstance(item, dict):
                continue
            project = item.get("cwd") or project
            session = item.get("sessionId") or session
            if item.get("type") == "function_call_result" or (
                    item.get("type") == "message" and item.get("role") == "user"):
                trigger = _epoch(item.get("timestamp")) or trigger
            record = usage_of(item, model_id_first=tool == "codebuddy")
            if record is None:
                continue
            if trigger is not None and record["ts"] > trigger:
                record["e2e"] = round(record["ts"] - trigger, 3)
                trigger = None
            record["session"] = str(item.get("sessionId") or session)
            record["dedup"] = dedup_key(record, tool, path, line_no)
            records.append(record)
    return {"records": records, "proj": project, "sid": str(session)}


def dedup_key(record, tool, path, line_no):
    """同一次调用可能被写进多个文件（会话分叉、重放）。CodeBuddy 按请求 ID；
    其余按（会话, 请求或记录 ID, 原始时间）；什么 ID 都没有才按文件和行号。"""
    if tool == "codebuddy" and record["mid"]:
        return "codebuddy:" + hashlib.sha256(record["mid"].encode("utf-8")).hexdigest()
    ident = record["mid"] or record["item"]
    if ident:
        return json.dumps([record["session"], ident, record["stamp"]], separators=(",", ":"))
    return f"{path}:{line_no}:{record['stamp']}"


def unique_records(by_file):
    """跨文件去重：同一个键留 token（其次点数）最多的那条；按时间顺序返回 (文件, 记录)。"""
    found = sorted(((record["ts"], path, record) for path in sorted(by_file) for record in by_file[path]),
                   key=lambda item: (item[0], item[1]))
    chosen = {}
    for _, path, record in found:
        current = chosen.get(record["dedup"])
        if current is None or _score(record) > _score(current[1]):
            chosen[record["dedup"]] = (path, record)
    return sorted(chosen.values(), key=lambda item: (item[1]["ts"], item[0]))


def _score(record):
    return _shared.token_total(record), float(record.get("credits", 0) or 0)


# ---------------------------------------------------------------- 运行日志里的耗时

def read_log(path):
    """一份运行日志 → {请求 ID: [首字 ms, 流式总耗时 ms]}（两样都有的请求）。"""
    first, done = {}, {}
    with open(path, "r", encoding="utf-8", errors="ignore") as handle:
        for line in handle:
            if "requestId=" not in line:
                continue
            match = _LOG_FIRST.search(line)
            if match:
                first[match.group(1)] = int(match.group(2))
                continue
            match = _LOG_DONE.search(line)
            if match:
                done[match.group(1)] = int(match.group(2))
    return {rid: [first[rid], done[rid]] for rid in first if rid in done}


# ---------------------------------------------------------------- 成本

def price_id_for(book, model, exact):
    """exact（CodeBuddy）：只认身份本身就在价格表里的型号，不借家族或上一版本的价。"""
    if exact:
        identity = book.identity(model)
        return identity if book.in_catalog(identity) else None
    return book.pricing_id(model)


def _cost(row, price):
    return (row["in"] / 1e6 * price["in"] + row["out"] / 1e6 * price["out"]
            + row["cr"] / 1e6 * price["cache_read"] + row["cw"] / 1e6 * price["cache_write"])


def reprice_exact(result, book):
    """CodeBuddy 的范围：只按精确型号的价重算，查不到的成本记 0（它自带点数计量，美元只是估算）。"""
    total = 0.0
    for row in result["models"]:
        model_id = row.get("model_id")
        identity = model_id if isinstance(model_id, str) else book.identity(row.get("name", ""))
        price_id = identity if book.in_catalog(identity) else None
        row["pref"] = display_name(price_id) if price_id and book.identity(price_id) != identity else None
        if not price_id:
            row["cost"] = 0.0
            row["pin"] = row["pout"] = row["pcr"] = 0
            continue
        price = book.price(price_id)
        cost = _cost(row, price)
        row["cost"] = round(cost, 6)
        row["pin"], row["pout"], row["pcr"] = price["in"], price["out"], price.get("cache_read", 0)
        total += cost
    result["cost"] = round(total, 6)
    return result


# ---------------------------------------------------------------- 扫描

def _signature(path):
    try:
        st = os.stat(path)
    except OSError:
        return None
    return f"{st.st_mtime_ns}:{st.st_size}"


_RECORD_TEXT = ("date", "stamp", "model", "mid", "item", "dedup")
_RECORD_NUMBERS = ("ts", "in", "out", "cr", "cw", "credits")


def _valid_record(record):
    return isinstance(record, dict) and all(isinstance(record.get(key), str) for key in _RECORD_TEXT) \
        and all(isinstance(record.get(key), (int, float)) and not isinstance(record.get(key), bool)
                for key in _RECORD_NUMBERS)


def valid_entry(entry):
    """形状不对的缓存条目丢掉重新解析（汇总时会直接取这些字段）。"""
    if not isinstance(entry.get("sig"), str):
        return False
    if entry.get("kind") == "log":
        timing = entry.get("timing")
        return isinstance(timing, dict) and all(
            isinstance(value, list) and len(value) == 2 and all(isinstance(v, int) for v in value)
            for value in timing.values())
    return entry.get("kind") == "session" and isinstance(entry.get("records"), list) \
        and isinstance(entry.get("sid"), str) and isinstance(entry.get("proj"), (str, type(None))) \
        and all(_valid_record(r) for r in entry["records"])


def _load(cache, paths_, kind, reader):
    """按文件签名增量读；返回 {路径: 缓存条目}。"""
    entries = {}
    for path in paths_:
        signature = _signature(path)
        if signature is None:
            continue
        entry = cache.files.get(path)
        if not entry or entry.get("sig") != signature or entry.get("kind") != kind:
            try:
                value = reader(path)
            except OSError:   # 这次读不了（正在写、权限）：沿用上次读好的结果，下次再试，本轮结果不留作复用
                memo.mark_incomplete()
                if entry and entry.get("kind") == kind:
                    entries[path] = entry
                continue
            entry = {"sig": signature, "kind": kind}
            entry.update(value if kind == "session" else {"timing": value})
            cache.put(path, entry)
        entries[path] = entry
    return entries


def _scan(tool, book, ranges, cache_dir):
    root = project_root(tool)
    session_paths = _files(root, "*.jsonl")
    log_paths = _files(os.path.join(os.path.dirname(root), "logs"), "*.log")
    parts = {"root": root, "files": memo.files_digest(session_paths + log_paths), "rules": RULES_VERSION}
    return memo.run(tool, parts, lambda: _scan_files(tool, book, ranges, cache_dir, root, session_paths, log_paths),
                    book, ranges, cache_dir)


def _scan_files(tool, book, ranges, cache_dir, root, session_paths, log_paths):
    cache = ToolCache(tool, RULES_VERSION, cache_dir, valid_entry=valid_entry).load()
    sessions = _load(cache, session_paths, "session", lambda p: read_session(p, tool))
    logs = _load(cache, log_paths, "log", read_log)
    cache.keep_only(set(sessions) | set(logs))
    cache.save()

    timing = {}
    for path in sorted(logs):
        timing.update(logs[path]["timing"])
    exact = tool == "codebuddy"
    if ledger.active():
        ledger.active().prepare_unpriced(tool, book)
    days, day_sessions, snapshots, day_projects, project_usage, day_hours = {}, {}, {}, {}, {}, {}
    for path, record in unique_records({p: entry["records"] for p, entry in sessions.items()}):
        model = record["model"]
        price_id = price_id_for(book, model, exact)
        cost = _cost(record, book.price(price_id)) if price_id else 0.0
        day = days.setdefault(record["date"], _shared.new_day())
        _shared.add_usage(day, record["in"], record["out"], record["cr"], record["cw"], 0, cost, model,
                          credits=record.get("credits", 0))
        amount = _shared.token_total(record)
        day_hours.setdefault(record["date"], [0] * 24)[record["hour"]] += amount
        identity = record.get("session") or sessions[path].get("sid") or path
        _shared.add_record_source(snapshots, identity, record["date"],
                                  dict(record, cost=cost, model=model), record["hour"])
        # 运行日志里有精确的首字和总耗时就用它，日志被清掉了才退回会话记录推算的端到端耗时
        logged = timing.get(record["mid"])
        sample = ((logged[1] - logged[0]) / 1000, logged[0] / 1000) if logged \
            else ((record["e2e"], None) if record.get("e2e") else None)
        if sample:
            for target in (day, snapshots[str(identity)][record["date"]]):
                perf.add_sample(target.setdefault("perf", {}), model, record["out"], *sample)
        day_sessions.setdefault(record["date"], set()).add(record["session"] or "unknown")
        project = sessions[path].get("proj") or ""
        _shared.add_project_usage(project_usage, record["date"], project, amount, cost, {model: amount},
                                  [record["session"] or sessions[path].get("sid") or path])
        name = os.path.basename(project.rstrip("/"))
        if name:
            day_projects.setdefault(record["date"], set()).add(name)
    for day_key, names in day_projects.items():
        days[day_key]["projects"] = sorted(names)[:3]

    buckets = {key: _shared.new_bucket() for key in RANGE_KEYS}
    for day_key, day in days.items():
        for key in ranges.keys_for(day_key):
            buckets[key]["sessions"].update(day_sessions.get(day_key, ()))
    for day_key, day in ledger.reconcile(tool, days, snapshots).items():
        for key in ranges.keys_for(day_key):
            _shared.merge_day(buckets[key], day)
    result = {}
    for key, bucket in buckets.items():
        formatted = _shared.token_range(bucket, book)
        result[key] = reprice_exact(formatted, book) if exact else _shared.reprice_rows(formatted, book, _cost)
    # 小时分布只放进对外输出的副本：账本拿到的逐日记录保持原样（小时分布在各会话来源快照里）
    shown = {day_key: dict(day, hours=day_hours.get(day_key, day["hours"])) for day_key, day in days.items()}
    return {"ranges": result, "days": shown, "project_usage_days": project_usage}


def scan(book, ranges, cache_dir=None):
    return _scan("workbuddy", book, ranges, cache_dir)


def scan_ai(book, ranges, cache_dir=None):
    return _scan("workbuddy_ai", book, ranges, cache_dir)


def scan_codebuddy(book, ranges, cache_dir=None):
    return _scan("codebuddy", book, ranges, cache_dir)
