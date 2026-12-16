"""Hermes Agent 的用量：读 ~/.hermes/state.db 和 ~/.hermes/profiles/*/state.db，按会话开始那天汇总；
速度样本另从 agent.log 的“API call”行取。

口径见 docs/collector-spec/hermes.md。用量以按模型的明细表为准，缺明细的会话用会话表的汇总补；
库里记了成本就用（实际成本优先于估算），范围里只有没成本的模型行才按价格表算。
"""

import os
import re
from datetime import datetime

from ..core import ledger, paths, perf
from ..core.cache import ToolCache
from ..core.models import display_name
from ..core.timeutil import RANGE_KEYS
from . import _shared

TOOL = "hermes"
RULES_VERSION = 3   # 逐日记录带小时分布、按项目的足迹

# 2026-06-04 18:03:59,497 INFO [...] API call #1: model=grok-4.3 provider=... in=17277 out=326 ... latency=5.9s
_API_CALL = re.compile(
    r"^(\d{4}-\d{2}-\d{2}) [\d:,]+ .*?API call #\d+: model=(\S+) .*?\bout=(\d+) .*?\blatency=([\d.]+)s")
_TOKENS = ("input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens", "reasoning_tokens")
_SESSION_FIELDS = (("started_at", "0"), ("model", "''"), ("cwd", "''"), ("input_tokens", "0"), ("output_tokens", "0"),
                   ("cache_read_tokens", "0"), ("cache_write_tokens", "0"), ("reasoning_tokens", "0"),
                   ("estimated_cost_usd", "0"), ("actual_cost_usd", "NULL"))
_USAGE_FIELDS = (("model", "''"), ("billing_provider", "''"), ("billing_base_url", "''"), ("billing_mode", "''"),
                 ("task", "''"), ("input_tokens", "0"), ("output_tokens", "0"), ("cache_read_tokens", "0"),
                 ("cache_write_tokens", "0"), ("reasoning_tokens", "0"), ("estimated_cost_usd", "0"),
                 ("actual_cost_usd", "NULL"), ("first_seen", "NULL"), ("last_seen", "NULL"))
# 同一条明细的主键；v22 迁移失败时新旧两张明细表并存，按它去重
_USAGE_KEY = ("session_id", "model", "billing_provider", "billing_base_url", "billing_mode", "task")


# ---------------------------------------------------------------- 位置

def _root():
    return os.path.join(paths.home(), ".hermes")


def _profiles():
    folder = os.path.join(_root(), "profiles")
    return [os.path.join(folder, name) for name in os.listdir(folder)] if os.path.isdir(folder) else []


def databases():
    found = [os.path.join(_root(), "state.db")] + [os.path.join(p, "state.db") for p in _profiles()]
    return [path for path in found if os.path.isfile(path)]


def logs():
    found = [os.path.join(_root(), "logs", "agent.log")] + [os.path.join(p, "logs", "agent.log") for p in _profiles()]
    return [path for path in found if os.path.isfile(path)]


# ---------------------------------------------------------------- 数据库

def _select(connection, table, alias, fields, first):
    """缺的列用默认值顶上（老版本的表少列）。"""
    present = {row[1] for row in connection.execute(f'PRAGMA table_info("{table}")')}
    columns = [first] + [f'{alias}."{name}" AS {name}' if name in present else f"{fallback} AS {name}"
                         for name, fallback in fields]
    return present, f'SELECT {", ".join(columns)} FROM "{table}" {alias}'


def _tokens(row):
    return sum(row.get(name, 0) for name in _TOKENS)


def _cost(row):
    """实际成本优先（哪怕是 0），没有才用估算。"""
    actual = row.get("actual_cost_usd")
    return float(actual if actual is not None else row.get("estimated_cost_usd", 0) or 0)


def _usage_rows(connection, tables):
    """明细表的行，按主键去重：先读迁移留下的 v21 表，再读新表；同键取 token 不少于已有的那条。"""
    rows = {}
    for table in ("session_model_usage_v21", "session_model_usage"):
        if table not in tables:
            continue
        present, query = _select(connection, table, "u", _USAGE_FIELDS, "u.session_id AS session_id")
        if "session_id" not in present:
            continue
        for row in connection.execute(query):
            item = dict(row)
            key = tuple(item.get(name) or "" for name in _USAGE_KEY)
            if key in rows and _tokens(rows[key]) > _tokens(item):
                continue
            rows[key] = item
    return list(rows.values())


def _attach_session_cost(records, sessions):
    """会话表记了成本、明细一条都没记的会话：成本挂到主循环里同模型（没有就第一条）的明细上。"""
    grouped = {}
    for row in records:
        grouped.setdefault(row.get("session_id"), []).append(row)
    for session_id, rows in grouped.items():
        session = sessions.get(session_id)
        if not session or any(_cost(row) for row in rows) or not _cost(session):
            continue
        main = [row for row in rows if not row.get("task")]
        if main:
            target = next((row for row in main if row.get("model") == session.get("model")), main[0])
            target["actual_cost_usd"] = session.get("actual_cost_usd")
            target["estimated_cost_usd"] = session.get("estimated_cost_usd")


def _session_starts(records, sessions):
    """会话 → 开始时刻（秒）：会话表的 started_at，没有就用明细最早的 first_seen / last_seen。"""
    starts = {}
    for row in records:
        session_id = row.get("session_id")
        if not session_id:
            continue
        stamp = (sessions.get(session_id) or {}).get("started_at") or row.get("first_seen") or row.get("last_seen")
        try:
            stamp = float(stamp)
        except (TypeError, ValueError):
            continue
        if stamp > 100_000_000_000:   # 毫秒
            stamp /= 1000.0
        if stamp > 0:
            starts[session_id] = min(stamp, starts.get(session_id, stamp))
    return starts


def _hermes_day():
    return {"in": 0, "out": 0, "cr": 0, "cw": 0, "reason": 0, "cost": 0.0, "sessions": 0, "models": {},
            "hours": [0] * 24}


def read_database(path, book):
    """→ {日期: 一天的用量}，sessions 是当天开始的会话数。库坏了、中途读错，就到出错为止。"""
    import sqlite3

    days, counted = {}, {}
    try:
        connection = _shared.open_sqlite(path, timeout=5.0)
        try:
            connection.row_factory = sqlite3.Row
            tables = {row[0] for row in connection.execute("SELECT name FROM sqlite_master WHERE type='table'")}
            if "sessions" not in tables:
                return days
            _present, query = _select(connection, "sessions", "s", _SESSION_FIELDS, "s.id AS session_id")
            sessions = {row["session_id"]: dict(row) for row in connection.execute(query)}
            records = _usage_rows(connection, tables)
            # 主循环没有明细的会话（老版本没有明细表），用会话表的汇总顶上
            with_main = {row.get("session_id") for row in records if not row.get("task")}
            records += [dict(session, task="", first_seen=session.get("started_at"),
                             last_seen=session.get("started_at"))
                        for session_id, session in sessions.items() if session_id not in with_main]
            _attach_session_cost(records, sessions)
            starts = _session_starts(records, sessions)
            for row in records:
                session_id = row.get("session_id")
                if session_id not in starts:
                    continue
                day_key = datetime.fromtimestamp(starts[session_id]).astimezone().date().isoformat()
                day = days.setdefault(day_key, _hermes_day())
                amounts = [int(row.get(key) or 0) for key in ("input_tokens", "output_tokens", "cache_read_tokens",
                                                              "cache_write_tokens", "reasoning_tokens")]
                _shared.add_usage(day, *amounts, _cost(row), book.identity(row.get("model")))
                day["hours"][datetime.fromtimestamp(starts[session_id]).astimezone().hour] += sum(amounts)
                directory = (sessions.get(session_id) or {}).get("cwd")
                if _shared.is_absolute_project(directory):
                    bucket = day.setdefault("projects", {}).setdefault(
                        directory, {"tokens": 0, "cost": 0.0, "models": {}, "sessions": []})
                    bucket["tokens"] += sum(amounts)
                    bucket["cost"] += _cost(row)
                    model = book.identity(row.get("model")) or "unknown"
                    bucket["models"][model] = bucket["models"].get(model, 0) + sum(amounts)
                    if session_id not in bucket["sessions"]:
                        bucket["sessions"].append(str(session_id))
                if session_id in sessions:
                    counted.setdefault(day_key, set()).add(session_id)
            for day_key, ids in counted.items():
                days[day_key]["sessions"] = len(ids)
        finally:
            connection.close()
    except Exception:
        pass   # 与旧口径一致：已读到的日子保留，会话数只在整库读完时才填
    return days


# ---------------------------------------------------------------- 日志里的速度

def read_log(path):
    """{日期: {模型: 速度样本}}；latency 含排队和重试，算端到端，out 已含推理。"""
    days = {}
    with open(path, "r", encoding="utf-8", errors="ignore") as handle:
        for line in handle:
            if "API call #" not in line:
                continue
            match = _API_CALL.search(line)
            if match:
                perf.add_sample(days.setdefault(match.group(1), {}), match.group(2),
                                int(match.group(3)), float(match.group(4)))
    return days


# ---------------------------------------------------------------- 扫描

def valid_entry(entry):
    """形状不对的缓存条目丢掉重新解析：库条目是逐日 token 账，日志条目是逐日速度累加值。"""
    if not isinstance(entry.get("sig"), str):
        return False
    if entry.get("kind") == "log":
        days = entry.get("days")
        return isinstance(days, dict) and all(_shared.valid_perf(samples) for samples in days.values())
    return _shared.valid_token_days(entry.get("days"))


def _merge_day(target, day, fields):
    """逐项相加；模型行只带 fields 里的项。"""
    for key in _shared.TOKEN_FIELDS:
        target[key] += day.get(key, 0)
    target["cost"] += day.get("cost", 0)
    target["sessions"] += day.get("sessions", 0)
    _shared.add_hours(target, day.get("hours") or [])
    for model, usage in (day.get("models") or {}).items():
        row = target["models"].setdefault(model, dict.fromkeys(fields, 0))
        for key in fields:
            row[key] += usage.get(key, 0)


_DAY_MODEL_FIELDS = ("in", "out", "cr", "cw", "reason", "cost", "credits", "cost_cny")
_RANGE_MODEL_FIELDS = ("in", "out", "cr", "cw", "reason", "cost")


def scan(book, ranges, cache_dir=None):
    cache = ToolCache(TOOL, RULES_VERSION, cache_dir, valid_entry=valid_entry).load()
    prices = _shared.price_fingerprint(book)   # 模型名按价格表归并
    live, per_db, per_log = set(), [], []
    for path in databases():
        signature = _shared.sqlite_signature(path)
        if not signature:
            continue
        signature += "|" + prices
        entry = cache.files.get(path)
        if not entry or entry.get("sig") != signature:
            entry = {"sig": signature, "days": read_database(path, book)}
            cache.put(path, entry)
        live.add(path)
        per_db.append(entry["days"])
    for path in logs():
        try:
            st = os.stat(path)
            signature = f"{st.st_mtime_ns}:{st.st_size}"
            key = "log:" + path
            entry = cache.files.get(key)
            if not entry or entry.get("sig") != signature:
                entry = {"sig": signature, "kind": "log", "days": read_log(path)}
                cache.put(key, entry)
        except OSError:
            continue
        live.add(key)
        per_log.append(entry["days"])
    cache.keep_only(live)
    cache.save()

    days, footprints = {}, []
    for db_days in per_db:
        for day_key, day in db_days.items():
            if ranges.keys_for(day_key):
                _merge_day(days.setdefault(day_key, _hermes_day()), day, _DAY_MODEL_FIELDS)
                footprints.append((day_key, day))
    buckets = {key: dict(_hermes_day(), perf={}) for key in RANGE_KEYS}
    for day_key, day in ledger.reconcile("hermes", days).items():
        for key in ranges.keys_for(day_key):
            _merge_day(buckets[key], day, _RANGE_MODEL_FIELDS)
    for log_days in per_log:
        for day_key, samples in log_days.items():
            for key in ranges.keys_for(day_key):
                perf.merge(buckets[key]["perf"], samples)
    project_usage = {}
    for day_key, day in footprints:
        for project, bucket in (day.get("projects") or {}).items():
            _shared.add_project_usage(project_usage, day_key, project, bucket["tokens"], bucket["cost"],
                                      bucket["models"], bucket["sessions"])
    return {"ranges": {key: format_range(bucket, book) for key, bucket in buckets.items()}, "days": days,
            "project_usage_days": project_usage}


# ---------------------------------------------------------------- 一个范围

def format_range(bucket, book):
    prompt = bucket["cr"] + bucket["cw"] + bucket["in"]
    result = {"hit": (bucket["cr"] / prompt * 100) if prompt else 0.0,
              "in": bucket["in"], "out": bucket["out"], "cr": bucket["cr"], "cw": bucket["cw"],
              "reason": bucket["reason"], "cost": bucket["cost"], "sessions": bucket["sessions"],
              "models": _shared.token_model_rows(bucket["models"], book),
              "perf": _shared.perf_summary(bucket["perf"] or None, book)}
    return reprice_keeping_logged(result, book)


def reprice_keeping_logged(result, book):
    """库里记了成本的模型行原样保留（不取整），只填单价；没成本的按价格表算（取整到 6 位）。"""
    total = 0.0
    for row in result["models"]:
        model_id = row.get("model_id")
        price_id = book.pricing_id(model_id) if isinstance(model_id, str) else None
        if not price_id:
            price_id = book.pricing_id(row.get("name", ""))
        identity = model_id if isinstance(model_id, str) else book.identity(row.get("name", ""))
        row["pref"] = display_name(price_id) if price_id and book.identity(price_id) != identity else None
        logged = float(row.get("cost", 0) or 0)
        price = book.price(price_id) if price_id else None
        if logged:   # 没有价格时单价保持模型行里的 0.0
            total += logged
            if price:
                row["pin"], row["pout"], row["pcr"] = price["in"], price["out"], price["cache_read"]
            continue
        if not price:
            row["pin"] = row["pout"] = row["pcr"] = 0
            continue
        cost = (row["in"] / 1e6 * price["in"] + (row["out"] + row["reason"]) / 1e6 * price["out"]
                + row["cr"] / 1e6 * price["cache_read"] + row["cw"] / 1e6 * price["cache_write"])
        row["cost"] = round(cost, 6)
        row["pin"], row["pout"], row["pcr"] = price["in"], price["out"], price.get("cache_read", 0)
        total += cost
    result["cost"] = round(total, 6)
    return result
