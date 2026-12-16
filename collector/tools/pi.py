"""Pi Coding Agent（及其分支 oh-my-pi）的用量：读会话 JSONL，按天、按模型汇总 token 和成本。

口径见 docs/collector-spec/pi.md。助手消息的 usage 带 token 和成本；没带成本的按价格表估。
这里的消息解析（模型名、成本、计时）也给 Prime Agent 和 OpenClaw 用——它们都是 pi-ai 系的消息格式。
"""

import glob
import json
import math
import os

from ..core import ledger, paths, perf
from ..core.cache import ToolCache
from ..core.timeutil import RANGE_KEYS, parse_timestamp
from . import _shared

TOOL = "pi"
RULES_VERSION = 3   # 逐日记录带小时分布、会话带工作目录
PARSER_VERSION = 7  # 账本来源快照的口径版本

# 厂商把真实作答的模型报成这些名字时，说不出是哪个模型
_PLACEHOLDER_MODELS = {"auto", "default", "unknown", "none"}


# ---------------------------------------------------------------- 位置

def _env_path(name, default):
    value = os.environ.get(name)
    return os.path.expanduser(value) if value else default


def session_dirs():
    """会话目录：自定义会话目录、代理目录下的 sessions、默认 ~/.pi、oh-my-pi 的 ~/.omp；按真实路径去重。"""
    home = paths.home()
    agent = _env_path("PI_CODING_AGENT_DIR", os.path.join(home, ".pi", "agent"))
    candidates = (_env_path("PI_CODING_AGENT_SESSION_DIR", os.path.join(agent, "sessions")),
                  os.path.join(agent, "sessions"),
                  os.path.join(home, ".pi", "agent", "sessions"),
                  _env_path("OMP_CODING_AGENT_SESSION_DIR", os.path.join(home, ".omp", "agent", "sessions")))
    result = []
    for candidate in candidates:
        real = os.path.realpath(os.path.abspath(os.path.expanduser(candidate)))
        if real not in result and os.path.isdir(real):
            result.append(real)
    return result


def jsonl_files(roots, resolve=False):
    """各根目录下（递归，不进 . 开头的目录）的 .jsonl；resolve 时换成真实路径。"""
    found = set()
    for root in roots:
        for path in glob.glob(os.path.join(root, "**", "*.jsonl"), recursive=True):
            found.add(os.path.realpath(path) if resolve else path)
    return sorted(found)


# ---------------------------------------------------------------- pi-ai 消息的公共解析

def usage_int(usage, *fields):
    """取第一个出现且不为 null 的字段，转整数；坏值算 0。"""
    for field in fields:
        if field in usage and usage[field] is not None:
            try:
                return int(usage[field] or 0)
            except (TypeError, ValueError, OverflowError):
                return 0
    return 0


def usage_tokens(usage):
    """(in, out, cr, cw, reason)。"""
    return (usage_int(usage, "input"), usage_int(usage, "output"),
            usage_int(usage, "cacheRead", "cache_read"), usage_int(usage, "cacheWrite", "cache_write"),
            usage_int(usage, "reasoning", "reason", "reasoningTokens"))


def _text(value):
    return value if isinstance(value, str) else ""


def requested_model(message):
    """请求时选的模型：裸名补上 provider 前缀；都没有就是 unknown。"""
    model, provider = _text(message.get("model")), _text(message.get("provider"))
    if provider and model and "/" not in model:
        return f"{provider}/{model}"
    return model or provider or "unknown"


def _names_a_model(name):
    """分组名（group/…）、占位名（auto 等）都不算点出了具体模型。"""
    name = name.strip()
    if not name or name.startswith("group/"):
        return False
    return name.rsplit("/", 1)[-1].lower() not in _PLACEHOLDER_MODELS


def answering_model(message):
    """真正作答的模型：回包里的 responseModel 能点出具体模型就用它（裸名补 provider），否则用请求名。

    经网关按路由组请求时，message.model 是 group/<id> 这种分组名，不是模型。"""
    served = _text(message.get("responseModel")).strip()
    provider = _text(message.get("provider")).strip()
    if served and provider and "/" not in served and not served.startswith("group/"):
        served = f"{provider}/{served}"
    if _names_a_model(served):
        return served
    return requested_model(message).strip() or "unknown"


def _float(value):
    try:
        return float(value or 0)
    except (TypeError, ValueError, OverflowError):
        return 0.0


def usage_cost(usage, model, book):
    """美元成本：日志里有限非负的 total 为准（包括 0）；否则各分项之和；都没有按价格表估，没有价就记 0。"""
    logged = usage.get("cost") or {}
    logged = logged if isinstance(logged, dict) else {}
    if logged.get("total") is not None:
        total = _shared.number(logged["total"])
        if total is not None and total >= 0:
            return total
    parts = sum(_float(logged.get(key)) for key in ("input", "output", "cacheRead", "cacheWrite"))
    if parts > 0:
        return parts
    price_id = book.pricing_id(model)
    if not price_id:
        return 0.0
    price = book.price(price_id)
    inp, out, cr, cw, _reason = usage_tokens(usage)
    cost = (inp * price["in"] + out * price["out"] + cr * price["cache_read"]
            + cw * price["cache_write"]) / 1e6
    return cost * book.grok_long_prompt_factor(price_id, inp + cr + cw)


def stream_seconds(persisted, started):
    """外层记录写入时刻（ISO）减去 message.timestamp（开始请求的时刻，毫秒或 ISO）= 端到端秒数。"""
    end = parse_timestamp(persisted) if isinstance(persisted, str) else None
    if isinstance(started, (int, float)) and not isinstance(started, bool):
        start = started / 1000 if started > 1e11 else float(started)
    else:
        begun = parse_timestamp(started) if isinstance(started, str) else None
        start = begun.timestamp() if begun is not None else None
    if end is None or start is None:
        return None
    seconds = end.timestamp() - start
    return seconds if 0.2 < seconds <= perf.MAX_SECONDS else None


def _millis(value):
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    return value / 1000 if math.isfinite(value) and value >= 0 else None


def request_timing(record, message):
    """(秒数, 首字秒数, 是否含首字等待)。消息带 duration/ttft（毫秒）就用它，否则用时间戳差（含等待）。"""
    duration, first = _millis(message.get("duration")), _millis(message.get("ttft"))
    if duration is not None and 0.2 < duration <= perf.MAX_SECONDS:
        if first is not None and first < duration:
            return duration - first, first, False
        return duration, None, True
    seconds = stream_seconds(record.get("timestamp"), message.get("timestamp"))
    return (seconds, None, True) if seconds else None


def assistant_usage(record):
    """记录 → (消息, usage, 本地时刻)；不是带 usage 的助手消息、或没有时间返回 None。"""
    if record.get("type") != "message":
        return None
    message = record.get("message") or {}
    if not isinstance(message, dict) or message.get("role") != "assistant":
        return None
    usage = message.get("usage") or {}
    if not isinstance(usage, dict) or not usage:
        return None
    when = parse_timestamp(record.get("timestamp") or message.get("timestamp") or "")
    if when is None:
        return None
    return message, usage, when.astimezone()


def json_lines(path, markers):
    """逐行解析 JSON 对象（行号从 1 起）；只解析含任一标记的行，坏行跳过。"""
    with open(path, "r", encoding="utf-8", errors="ignore") as handle:
        for number, line in enumerate(handle, 1):
            if not any(marker in line for marker in markers):
                continue
            try:
                record = json.loads(line)
            except Exception:
                continue
            if isinstance(record, dict):
                yield number, record


# ---------------------------------------------------------------- 一个会话文件

_MARKERS = ('"usage"', '"type":"session"', '"type": "session"')


def read_session(path, book):
    """会话文件 → (会话 ID, 逐日用量, 工作目录)。每条带用量的助手消息都算（同一文件内不去重）。"""
    sid, days, project = os.path.basename(path), {}, None
    for _number, record in json_lines(path, _MARKERS):
        if record.get("type") == "session":
            sid = str(record.get("id") or sid)   # 对象、列表当 ID 时也能放进会话集合
            project = record.get("cwd") or project
            continue
        found = assistant_usage(record)
        if found is None:
            continue
        message, usage, when = found
        tokens = usage_tokens(usage)
        model = answering_model(message)
        cost = usage_cost(usage, model, book)
        if not sum(tokens) and cost <= 0:
            continue
        day = days.setdefault(when.date().isoformat(), _shared.new_day())
        _shared.add_usage(day, *tokens, cost=cost, model=model)
        day["hours"][when.astimezone().hour] += sum(tokens)
        timing = request_timing(record, message)
        if timing:
            seconds, first, includes_wait = timing
            perf.add_sample(day.setdefault("perf", {}), model, tokens[1], seconds, first,
                            includes_wait=includes_wait)
    return sid, days, project


# ---------------------------------------------------------------- 汇总

def project_usage(entries, session, total=_shared.token_total, cost=True):
    """{日期: {项目路径: 用量}}（形状见 commands/inputs.py）：一个缓存条目一个项目；session(路径, 条目) 给出会话标识，
    total 是这个工具的 token 口径，cost=False 的工具成本记 0。Pi 系和 Kimi、Muse、Command Code 共用。"""
    usage = {}
    for path, entry in entries.items():
        project = entry.get("proj") if isinstance(entry.get("proj"), str) else ""
        for day_key, day in entry["days"].items():
            _shared.add_project_usage(
                usage, day_key, project, total(day), day.get("cost", 0) if cost else 0.0,
                {model: total(row) for model, row in (day.get("models") or {}).items()}, [session(path, entry)])
    return usage


def valid_entry(entry):
    return isinstance(entry.get("sig"), str) and _shared.valid_token_days(entry.get("days")) \
        and isinstance(entry.get("sid"), str)


def scan(book, ranges, cache_dir=None):
    files = jsonl_files(session_dirs())
    cache = ToolCache(TOOL, RULES_VERSION, cache_dir, valid_entry=valid_entry).load()
    fingerprint = _shared.price_fingerprint(book)
    entries = {}
    for path in files:
        try:
            st = os.stat(path)
        except OSError:
            continue
        signature = f"{st.st_mtime_ns}:{st.st_size}:{fingerprint}"
        entry = cache.files.get(path)
        if not entry or entry["sig"] != signature:
            try:
                sid, days, project = read_session(path, book)
            except OSError:
                continue
            entry = {"sig": signature, "sid": sid, "days": days, "proj": project}
            cache.put(path, entry)
        entries[path] = entry
    cache.keep_only(entries)
    cache.save()

    if ledger.active():
        ledger.active().prepare_unpriced(TOOL, book)
    days = {}
    buckets = {key: _shared.new_bucket() for key in RANGE_KEYS}
    for path, entry in entries.items():
        session = entry["sid"] or path
        for day_key, day in entry["days"].items():
            keys = ranges.keys_for(day_key)
            if not keys:
                continue
            _shared.merge_day(days.setdefault(day_key, _shared.new_day()), day)
            for key in keys:
                buckets[key]["sessions"].add(session)
    sources = _shared.file_sources(entries, "sid", accounting_version=PARSER_VERSION)
    for day_key, day in ledger.reconcile(TOOL, days, sources).items():
        for key in ranges.keys_for(day_key):
            _shared.merge_day(buckets[key], day)
    return {"ranges": {key: _shared.token_range(bucket, book) for key, bucket in buckets.items()}, "days": days,
            "project_usage_days": project_usage(entries, lambda path, entry: path)}
