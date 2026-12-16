"""OpenCode 的用量：读本地数据库 opencode.db（以及老版本的 storage/message/*.json），按天、按模型汇总。

口径见 docs/collector-spec/opencode.md。助手消息自带 token 和成本；成本为 0 的按价格表估，
走 DeepSeek 官方直连的消息按官方人民币价算（美元记 0）。
"""

import glob
import json
import os
import sqlite3
from datetime import datetime

from ..core import deepseek_price, ledger, paths, perf
from ..core.cache import ToolCache
from ..core.timeutil import RANGE_KEYS
from . import _shared

TOOL = "opencode"
RULES_VERSION = 3   # 3：逐日记录带按项目的足迹（project_usage_days 用）；2：带小时分布
COST_VERSION = 6    # 账本按它判断新记录能否替换旧记录


# ---------------------------------------------------------------- 位置

def data_dirs():
    xdg = os.environ.get("XDG_DATA_HOME", "")
    if not os.path.isabs(xdg):
        xdg = os.path.join(paths.home(), ".local", "share")
    default = os.path.expanduser(os.environ.get("OPENCODE_DATA_DIR", os.path.join(xdg, "opencode")))
    return default, paths.candidates("TOKEI_OPENCODE_DATA_DIR", default)


def database():
    """数据库：先找 opencode.db；没有就找按渠道命名的 opencode-<渠道>.db（取第一个）。"""
    default, roots = data_dirs()
    for path in [os.path.join(default, "opencode.db")] + [os.path.join(r, "opencode.db") for r in roots]:
        if os.path.isfile(path):
            return os.path.realpath(path)
    for parent in [default] + roots:
        for path in sorted(glob.glob(os.path.join(parent, "opencode-*.db"))):
            channel = os.path.basename(path)[len("opencode-"):-len(".db")]
            if channel and all(ch.isalnum() or ch in "._-" for ch in channel):
                return os.path.realpath(path)
    return None


def json_dirs():
    default, roots = data_dirs()
    return paths.existing_dirs(paths.candidates(
        "TOKEI_OPENCODE_DIR", os.path.join(default, "storage", "message"),
        *(os.path.join(r, "storage", "message") for r in roots)))


# ---------------------------------------------------------------- 一条消息

def _int(value):
    try:
        return int(value or 0)
    except (TypeError, ValueError, OverflowError):
        return 0


def message_usage(message, book, session_id="", created_ms=0):
    """助手消息 → 一条用量（含日期、会话、模型行）；不是助手消息或没有时间返回 None。"""
    if message.get("role") != "assistant":
        return None
    clock = message.get("time")
    stamp = (clock.get("created") if isinstance(clock, dict) else None) or created_ms
    if not stamp:
        return None
    try:
        created = datetime.fromtimestamp(int(stamp) / 1000).astimezone()
    except (TypeError, ValueError, OverflowError, OSError):
        return None
    tokens = message.get("tokens")
    tokens = tokens if isinstance(tokens, dict) else {}
    cache = tokens.get("cache")
    cache = cache if isinstance(cache, dict) else {}
    usage = {"in": _int(tokens.get("input")), "out": _int(tokens.get("output")),
             "reason": _int(tokens.get("reasoning")), "cr": _int(cache.get("read")), "cw": _int(cache.get("write"))}
    model = message.get("modelID", "")
    try:
        cost = float(message.get("cost", 0) or 0)
    except (TypeError, ValueError):
        cost = 0.0
    if not cost:
        price_id = book.pricing_id(model)
        if price_id:
            price = book.price(price_id)
            cost = (usage["in"] / 1e6 * price["in"] + (usage["out"] + usage["reason"]) / 1e6 * price["out"]
                    + usage["cr"] / 1e6 * price["cache_read"] + usage["cw"] / 1e6 * price["cache_write"])
            cost *= book.grok_long_prompt_factor(price_id, usage["in"] + usage["cr"] + usage["cw"])
    cost_cny = 0.0
    official = (deepseek_price.official_price(model, created, book)
                if message.get("providerID") in ("deepseek", "deepseek-official") else None)
    if official:
        cost_cny = (usage["in"] * official["in"] + (usage["out"] + usage["reason"]) * official["out"]
                    + usage["cr"] * official["cache_read"] + usage["cw"] * official["cache_write"]) / 1e6
        cost = 0.0
    record = dict(_shared.new_day(), date=created.strftime("%Y-%m-%d"),
                  session=message.get("sessionID") or session_id)
    _shared.add_usage(record, usage["in"], usage["out"], usage["cr"], usage["cw"], usage["reason"], cost,
                      model, cost_cny=cost_cny)
    record["hours"][created.hour] = _shared.token_total(record)
    return record


def _v2_message(message, session_id):
    """新版消息表（session_message）的助手消息转成老格式。"""
    converted = dict(message, role="assistant", sessionID=message.get("sessionID") or session_id)
    model = message.get("model")
    if isinstance(model, dict):
        converted["modelID"] = message.get("modelID") or model.get("id") or ""
        converted["providerID"] = message.get("providerID") or model.get("providerID")
    return converted


def stream_timing(message, generated):
    """新版消息自带的流式时刻（创建、首字、流完），不含工具执行。"""
    clock = message.get("time")
    if not isinstance(clock, dict) or message.get("error"):
        return None
    start, first, end = (clock.get(name) for name in ("created", "firstToken", "streamed"))
    if all(type(v) in (int, float) for v in (start, first, end)) and 0 < start <= first < end:
        return (end - first) / 1000, (first - start) / 1000, generated
    return None


# ---------------------------------------------------------------- 数据库

_STEP_PARTS = """
    SELECT message_id, time_created, json_extract(data, '$.type'), json_extract(data, '$.time.start'),
           json_extract(data, '$.tokens.output'), json_extract(data, '$.tokens.reasoning')
    FROM part WHERE json_extract(data, '$.type') IN ('step-start', 'step-finish', 'reasoning', 'text')
    ORDER BY message_id, time_created"""


def step_timing(connection, tables):
    """老版消息表的计时：part 表里每一步 step-start、reasoning/text（带开始时刻）、step-finish（带 token）。

    一步一个样本：生成 = 首段开始到这一步结束；首字 = 请求起点到首段开始。
    请求起点：第一步取消息创建时刻，之后取上一步结束（中间是工具执行）。
    """
    if "part" not in tables or "message" not in tables:
        return {}
    try:
        created = dict(connection.execute(
            "SELECT id, json_extract(data, '$.time.created') FROM message "
            "WHERE json_extract(data, '$.role') = 'assistant'"))
        rows = connection.execute(_STEP_PARTS).fetchall()
    except Exception:
        return {}
    timing = {}
    current = request_start = first = None
    for message_id, written, kind, started, output, reasoning in rows:
        if message_id != current:
            current, first = message_id, None
            request_start = created.get(message_id)
        if kind == "step-start":
            first = None
        elif kind in ("reasoning", "text"):
            if isinstance(started, (int, float)) and (first is None or started < first):
                first = started
        elif kind == "step-finish" and isinstance(written, (int, float)):
            generated = int(output or 0) + int(reasoning or 0)
            if first is not None and written > first:
                ttft = ((first - request_start) / 1000
                        if isinstance(request_start, (int, float)) and first >= request_start else None)
                timing.setdefault(message_id, []).append(((written - first) / 1000, ttft, generated))
            request_start, first = written, None
    return timing


def _db_messages(connection, tables):
    """先读新版表，再用老版表补新版没有的：新消息只写新版表，旧消息两边都有。"""
    if "session_message" in tables:
        for message_id, session_id, created_ms, raw in connection.execute(
                "SELECT id, session_id, time_created, data FROM session_message WHERE type = 'assistant'"):
            message = _loads(raw)
            if isinstance(message, dict):
                yield message_id, session_id, created_ms, _v2_message(message, session_id or "")
    if "message" in tables:
        for message_id, session_id, created_ms, raw in connection.execute(
                "SELECT id, session_id, time_created, data FROM message"):
            message = _loads(raw)
            if isinstance(message, dict):
                yield message_id, session_id, created_ms, message


def _loads(raw):
    try:
        return json.loads(raw)
    except (TypeError, ValueError):
        return None


def _session_directories(connection, tables):
    """会话自带的工作目录（绝对路径才算）：{会话 ID: 目录}，先出现的为准。"""
    found = {}
    for table in ("session", "session_v2"):
        if table not in tables:
            continue
        columns = {row[1] for row in connection.execute(f"PRAGMA table_info({table})")}
        if not {"id", "directory"} <= columns:
            continue
        try:
            for session_id, directory in connection.execute(f"SELECT id, directory FROM {table}"):
                if isinstance(directory, str) and _shared.is_absolute_project(directory):
                    found.setdefault(session_id, directory)
        except sqlite3.Error:
            pass
    return found


def read_database(path, book, with_projects=False):
    """→ (逐日用量, 消息 ID 列表)。with_projects：每天再按会话工作目录记项目足迹（MiMoCode 用）。"""
    days, ids, sessions = {}, set(), {}
    connection = _shared.open_sqlite(path)
    try:
        connection.execute("PRAGMA query_only=ON")
        tables = {row[0] for row in connection.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        directories = _session_directories(connection, tables) if with_projects else {}
        steps = step_timing(connection, tables)
        for message_id, session_id, created_ms, message in _db_messages(connection, tables):
            if message_id and str(message_id) in ids:
                continue
            record = message_usage(message, book, session_id or "", created_ms or 0)
            if not record:
                continue
            if message_id:
                ids.add(str(message_id))
            day_key = record.pop("date")
            day = days.setdefault(day_key, _shared.new_day())
            sample = stream_timing(message, record["out"] + record["reason"])
            for seconds, ttft, generated in ((sample,) if sample is not None else steps.get(message_id, ())):
                perf.add_sample(day.setdefault("perf", {}), message.get("modelID"), generated, seconds, ttft)
            _shared.merge_day(day, record)
            if record["session"]:
                sessions.setdefault(day_key, set()).add(record["session"])
            directory = directories.get(session_id)
            if directory:
                bucket = day.setdefault("projects", {}).setdefault(
                    directory, {"tokens": 0, "cost": 0.0, "models": {}, "sessions": []})
                bucket["tokens"] += _shared.token_total(record)
                bucket["cost"] += record["cost"]
                for model, usage in record["models"].items():
                    bucket["models"][model] = bucket["models"].get(model, 0) + _shared.token_total(usage)
                marker = record["session"] or session_id
                if marker and marker not in bucket["sessions"]:
                    bucket["sessions"].append(str(marker))
    finally:
        connection.close()
    for day_key, ids_of_day in sessions.items():
        days[day_key]["sessions"] = sorted(ids_of_day)
    return days, sorted(ids)


# ---------------------------------------------------------------- 扫描

def valid_entry(entry):
    if "ids" in entry:
        return isinstance(entry.get("sig"), str) and isinstance(entry.get("days"), dict) \
            and isinstance(entry["ids"], list)
    return isinstance(entry.get("sig"), str) and isinstance(entry.get("id"), str) \
        and (entry.get("record") is None or isinstance(entry["record"], dict))


def scan(book, ranges, cache_dir=None):
    cache = ToolCache(TOOL, RULES_VERSION, cache_dir, valid_entry=valid_entry).load()
    live, days, sessions, seen = {}, {}, {}, set()
    footprints = {}
    prices = _shared.price_fingerprint(book)   # 缓存里存的是估算后的成本

    path = database()
    if path:
        signature = f"{_shared.sqlite_signature(path)}|{prices}"
        entry = cache.files.get(path)
        if not entry or entry.get("sig") != signature or "ids" not in entry:
            try:
                db_days, ids = read_database(path, book, with_projects=True)
                entry = {"sig": signature, "days": db_days, "ids": ids}
                cache.put(path, entry)
            except Exception:
                entry = None
        if entry:
            live[path] = entry
            seen.update(entry["ids"])
            for day_key, day in entry["days"].items():
                if ranges.keys_for(day_key):
                    _shared.merge_day(days.setdefault(day_key, _shared.new_day()), day)
                    footprints[day_key] = day
                    sessions.setdefault(day_key, set()).update(day.get("sessions", []))

    # 老版本每条消息一个 JSON 文件；数据库里已有的消息不再算
    for folder in json_dirs():
        for session_dir in glob.glob(os.path.join(folder, "ses_*")):
            for file in glob.glob(os.path.join(session_dir, "msg_*.json")):
                file_id = os.path.splitext(os.path.basename(file))[0]
                if file_id in seen:
                    continue
                try:
                    st = os.stat(file)
                except OSError:
                    continue
                signature = f"{st.st_mtime}:{st.st_size}|{prices}"
                entry = cache.files.get(file)
                if not entry or entry.get("sig") != signature or "ids" in entry:
                    message = _shared.read_json(file)
                    if not isinstance(message, dict):
                        continue
                    record = message_usage(message, book)
                    entry = {"sig": signature, "id": str(message.get("id") or file_id), "record": record}
                    cache.put(file, entry)
                if entry["id"] in seen:
                    continue
                seen.add(entry["id"])
                live[file] = entry
                record = entry["record"]
                if not record or not ranges.keys_for(record["date"]):
                    continue
                _shared.merge_day(days.setdefault(record["date"], _shared.new_day()), record)
                if record.get("session") is not None:
                    sessions.setdefault(record["date"], set()).add(record["session"])
    cache.keep_only(live)
    cache.save()

    buckets = {key: _shared.new_bucket() for key in RANGE_KEYS}
    for day_key, day in days.items():
        day["sessions"] = sorted(sessions.get(day_key, set()))
        day["_cost_version"] = COST_VERSION
    for day_key, day in ledger.reconcile("opencode", days).items():
        for key in ranges.keys_for(day_key):
            _shared.merge_day(buckets[key], day)
            buckets[key]["sessions"].update(day.get("sessions", []))
    return {"ranges": {key: _shared.token_range(bucket, book) for key, bucket in buckets.items()}, "days": days,
            "project_usage_days": project_usage_of(footprints)}


def project_usage_of(days):
    """逐日表里带的按项目足迹（{项目路径: {tokens, cost, models, sessions}}）→ project_usage_days。
    只认有项目路径的；没挂项目的用量不在这里。"""
    usage = {}
    for day_key, day in days.items():
        for project, bucket in (day.get("projects") or {}).items():
            if project and isinstance(bucket, dict):
                _shared.add_project_usage(usage, day_key, project, bucket.get("tokens", 0), bucket.get("cost", 0),
                                          bucket.get("models"), bucket.get("sessions") or ())
    return usage
