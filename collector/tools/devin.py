"""Devin CLI 的用量：读 CLI 自己的会话库 sessions.db，按天、按模型汇总 token 并按价格表估成本。

口径见 docs/collector-spec/devin.md。只管 token；账号额度（桌面端的套餐缓存）在 collector/quotas/devin.py。
Devin 的模型名可能带推理档位后缀（claude-opus-5-5-high）：按基础模型计价，模型行显示「基础模型 · 档位」。
"""

import json
import os
import re
from datetime import datetime

from ..core import ledger, paths, perf
from ..core.cache import ToolCache
from ..core.models import display_name, token_model_rows
from ..core.timeutil import RANGE_KEYS, parse_timestamp
from . import _shared
from .opencode import project_usage_of

TOOL = "devin"
RULES_VERSION = 2   # 逐日带小时、项目、成本口径版本
COST_VERSION = 7    # 账本里成本口径的版本
NO_MODEL = "devin"          # 消息和会话都没写模型时记在这一行
_EFFORT = re.compile(r"-(?:minimal|low|medium|high|xhigh|max)$", re.IGNORECASE)


# ---------------------------------------------------------------- 位置

def database():
    home = paths.home()
    appdata = os.environ.get("APPDATA") or os.path.join(home, "AppData", "Roaming")
    local_appdata = os.environ.get("LOCALAPPDATA") or os.path.join(home, "AppData", "Local")
    for path in paths.candidates("TOKEI_DEVIN_CLI_DB",
                                 os.path.join(home, ".local", "share", "devin", "cli", "sessions.db"),
                                 os.path.join(home, "Library", "Application Support", "devin", "cli", "sessions.db"),
                                 os.path.join(appdata, "devin", "cli", "sessions.db"),
                                 os.path.join(local_appdata, "devin", "cli", "sessions.db")):
        if os.path.isfile(path):
            return os.path.realpath(path)
    return None


# ---------------------------------------------------------------- 模型与价格

def resolve_model(model, book):
    """日志里的模型名 → (记账用的模型名, 计价用的价格表 ID 或 None)。

    价格表里认得的直接用；认不得但去掉档位后缀后认得的，记成「基础模型-档位」、按基础模型计价；
    都认不得的保留原名、不计价。没有模型名的记成 devin。
    """
    if not model:
        return NO_MODEL, None
    identity = book.identity(model)
    if book.in_catalog(identity):
        return identity, identity
    effort = _EFFORT.search(model)
    if effort:
        base = book.identity(model[:effort.start()])
        if book.in_catalog(base):
            return base + effort.group().lower(), base
    return model, None


def price_id_of(model, book):
    return resolve_model(model, book)[1]


def model_rows(models, book):
    """模型行：按 Devin 的规则查价；名字写成「基础模型 · 档位」，单价都是自己的（不注明参照）。"""
    rows = token_model_rows(models, book, price_model=lambda m: price_id_of(m, book))
    for row in rows:
        model = row["model_id"]
        base = price_id_of(model, book)
        if base:
            effort = model[len(base) + 1:] if model.startswith(base + "-") else ""
            row["name"] = f"{display_name(base)} · {effort}" if effort else display_name(base)
        else:
            row["name"] = model
        row["pref"] = None
    return rows


def reprice(result, book):
    """按本次价格表重算模型行成本（含推理 token 按输出价、缓存写按写入价）；认不得价格的保留原成本。"""
    total = 0.0
    for row in result["models"]:
        price_id = price_id_of(row.get("model_id") or row.get("name"), book)
        row["pref"] = None
        if not price_id:
            total += float(row.get("cost", 0) or 0)
            row["pin"] = row["pout"] = row["pcr"] = 0
            continue
        price = book.price(price_id)
        cost = (row["in"] / 1e6 * price["in"] + (row["out"] + row["reason"]) / 1e6 * price["out"]
                + row["cr"] / 1e6 * price["cache_read"] + row["cw"] / 1e6 * price["cache_write"])
        row["cost"] = round(cost, 6)
        row["pin"], row["pout"], row["pcr"] = price["in"], price["out"], price.get("cache_read", 0)
        total += cost
    result["cost"] = round(total, 6)
    return result


# ---------------------------------------------------------------- 一条消息

def _tokens(value):
    try:
        return max(int(value or 0), 0)
    except (TypeError, ValueError, OverflowError):
        return 0


def _epoch_seconds(value):
    """秒或毫秒（数字或数字字符串）、或 ISO 时间 → 整秒；认不出或不是正数返回 None。"""
    number = _shared.number(value)
    if number is not None:
        if number > 100_000_000_000:
            number /= 1000.0
        return int(number) if number > 0 else None
    parsed = parse_timestamp(value) if isinstance(value, str) else None
    return int(parsed.timestamp()) if parsed else None


def _message(raw):
    if isinstance(raw, (bytes, bytearray)):
        try:
            raw = bytes(raw).decode("utf-8")
        except UnicodeDecodeError:
            return None
    try:
        message = json.loads(raw)
    except (TypeError, ValueError):
        return None
    return message if isinstance(message, dict) else None


def read_days(rows, session_models, session_projects, book):
    """消息行（会话, 节点, 消息 JSON, 行时间）→ 逐日用量。

    同一次回复会写进两个兄弟节点（时刻和用量完全一样）：同一会话里「消息自带的时刻 + 模型 + 四个数」
    相同的只算一次；消息没带时刻（用了行时间）的按节点区分，宁可不合并也不丢。
    """
    days, sessions, seen, resolved = {}, {}, set(), {}
    for session_id, node_id, raw, row_created in rows:
        message = _message(raw)
        metadata = message.get("metadata") if message else None
        metrics = metadata.get("metrics") if isinstance(metadata, dict) else None
        if not isinstance(metrics, dict):
            continue
        values = (_tokens(metrics.get("input_tokens")), _tokens(metrics.get("output_tokens")),
                  _tokens(metrics.get("cache_read_tokens")), _tokens(metrics.get("cache_creation_tokens")))
        if sum(values) <= 0:
            continue
        moment_key = metadata.get("created_at")
        stamp = _epoch_seconds(moment_key)
        if stamp is None:
            moment_key = node_id
            stamp = _epoch_seconds(row_created)
        if stamp is None or stamp <= 0:
            continue
        try:
            when = datetime.fromtimestamp(stamp).astimezone()
        except (OSError, OverflowError, ValueError):
            continue
        model = metadata.get("generation_model")
        model = model.strip() if isinstance(model, str) and model.strip() else None
        model = model or session_models.get(session_id)
        key = (session_id, moment_key, model) + values
        if key in seen:
            continue
        seen.add(key)
        if model not in resolved:
            resolved[model] = resolve_model(model, book)
        shown, price_id = resolved[model]
        inp, out, cr, cw = values
        cost = 0.0
        if price_id:
            price = book.price(price_id)
            cost = (inp / 1e6 * price["in"] + out / 1e6 * price["out"]
                    + cr / 1e6 * price["cache_read"] + cw / 1e6 * price["cache_write"])
        day_key = when.date().isoformat()
        day = days.setdefault(day_key, _shared.new_day())
        day["_cost_version"] = COST_VERSION
        _shared.add_usage(day, inp, out, cr, cw, 0, cost, shown)
        day["hours"][when.hour] += inp + out + cr + cw
        directory = session_projects.get(session_id)
        if directory:
            bucket = day.setdefault("projects", {}).setdefault(
                directory, {"tokens": 0, "cost": 0.0, "models": {}, "sessions": []})
            bucket["tokens"] += inp + out + cr + cw
            bucket["cost"] += cost
            bucket["models"][shown] = bucket["models"].get(shown, 0) + inp + out + cr + cw
            if session_id not in bucket["sessions"]:
                bucket["sessions"].append(str(session_id))
        # Devin 自己记了首字延迟和总耗时
        ttft_ms, total_ms = metrics.get("ttft_ms"), metrics.get("total_time_ms")
        if isinstance(ttft_ms, (int, float)) and isinstance(total_ms, (int, float)):
            perf.add_sample(day.setdefault("perf", {}), shown, out, (total_ms - ttft_ms) / 1000, ttft_ms / 1000)
        sessions.setdefault(day_key, set()).add(str(session_id or "unknown"))
    for day_key, ids in sessions.items():
        days[day_key]["sessions"] = sorted(ids)
    return days


def read_database(path, book):
    connection = _shared.open_sqlite(path)
    try:
        connection.execute("PRAGMA query_only=ON")
        connection.execute("BEGIN")   # 会话表和消息表读同一份快照
        columns = {row[1]: row for row in connection.execute("PRAGMA table_info(message_nodes)")}
        if not {"session_id", "chat_message", "created_at"} <= columns.keys():
            return {}
        session_columns = {row[1] for row in connection.execute("PRAGMA table_info(sessions)")}
        session_models, session_projects, sessions_read = {}, {}, False
        if "id" in session_columns:
            model = "model" if "model" in session_columns else "NULL"
            directory = "working_directory" if "working_directory" in session_columns else "NULL"
            try:
                for session_id, name, workdir in connection.execute(
                        f"SELECT id, {model}, {directory} FROM sessions"):
                    sessions_read = True
                    if isinstance(name, str) and name.strip():
                        session_models[session_id] = name.strip()
                    if _shared.is_absolute_project(workdir):
                        session_projects[session_id] = workdir
            except Exception:
                sessions_read = False
        node = "node_id" if "node_id" in columns else "rowid"
        query = (f"SELECT session_id, {node}, chat_message, created_at FROM message_nodes {{}} "
                 f"ORDER BY created_at ASC, {node} ASC")
        if not (sessions_read and "last_activity_at" in session_columns and _indexed_by_session(connection, columns)):
            return read_days(connection.execute(query.format("")), session_models, session_projects, book)
        # 新版库：逐会话算、按会话 ID 顺序并进逐日（同成本模型行的先后、成本相加顺序都以此为准）
        days = {}
        for (session_id,) in connection.execute("SELECT session_id FROM message_nodes GROUP BY session_id").fetchall():
            part = read_days(connection.execute(query.format("WHERE session_id = ?"), (session_id,)),
                             session_models, session_projects, book)
            for day_key, day in part.items():
                merged = days.setdefault(day_key, dict(_shared.new_day(), sessions=[]))
                _shared.merge_day(merged, day)
                merged["_cost_version"] = COST_VERSION
                merged["sessions"].extend(day["sessions"])
                for directory, data in day.get("projects", {}).items():
                    stats = merged.setdefault("projects", {}).setdefault(
                        directory, {"tokens": 0, "cost": 0.0, "models": {}, "sessions": []})
                    stats["tokens"] += data["tokens"]
                    stats["cost"] += data["cost"]
                    stats["sessions"].extend(data["sessions"])
                    for name, tokens in data["models"].items():
                        stats["models"][name] = stats["models"].get(name, 0) + tokens
        return days
    finally:
        connection.close()


def _indexed_by_session(connection, columns):
    """消息表有整数主键 row_id、session_id 非空且有以它打头的索引（新版 CLI 的库）。"""
    row_id = columns.get("row_id")
    if not (row_id and str(row_id[2]).upper() == "INTEGER" and row_id[5] == 1 and columns["session_id"][3]):
        return False
    return connection.execute(
        "SELECT 1 FROM pragma_index_list('message_nodes') AS idx JOIN pragma_index_info(idx.name) AS col "
        "WHERE idx.partial = 0 AND col.seqno = 0 AND col.name = 'session_id' LIMIT 1").fetchone() is not None


# ---------------------------------------------------------------- 扫描

def valid_entry(entry):
    return isinstance(entry.get("sig"), str) and _shared.valid_token_days(entry.get("days"))


def scan(book, ranges, cache_dir=None):
    cache = ToolCache(TOOL, RULES_VERSION, cache_dir, valid_entry=valid_entry).load()
    days, live = {}, {}
    path = database()
    if path:
        # 缓存里存的是按价格算好的成本，价格表一变就重读
        signature = f"{_shared.sqlite_signature(path)}|{_shared.price_fingerprint(book)}"
        entry = cache.files.get(path)
        if not entry or entry["sig"] != signature:
            entry = {"sig": signature, "days": read_database(path, book)}
            cache.put(path, entry)
        live[path] = entry
        days = entry["days"]
    cache.keep_only(live)
    cache.save()

    buckets = {key: _shared.new_bucket() for key in RANGE_KEYS}
    for day_key, day in ledger.reconcile(TOOL, days).items():
        for key in ranges.keys_for(day_key):
            _shared.merge_day(buckets[key], day)
            buckets[key]["sessions"].update(day.get("sessions", []))
    result = {}
    for key, bucket in buckets.items():
        result[key] = _shared.token_range(bucket, book)
        result[key]["models"] = model_rows(bucket["models"], book)
        reprice(result[key], book)
    return {"ranges": result, "days": days, "project_usage_days": project_usage_of(days)}
