"""ZCode CLI 的用量：读本地数据库 db.sqlite 的 model_usage 表（每次模型调用一行），按天、按模型汇总。

口径见 docs/collector-spec/zcode.md。表里的输入含缓存、输出含推理，这里拆开记；
库里没有成本，按价格表估，范围里的模型行再按本次价格表重算。
"""

import os
from datetime import datetime

from ..core import ledger, paths, perf
from ..core.cache import ToolCache
from ..core.timeutil import RANGE_KEYS
from . import _shared

TOOL = "zcode"
RULES_VERSION = 2   # 逐日带小时分布

_CALLS = """
    SELECT id, session_id, model_id, input_tokens, output_tokens, reasoning_tokens,
           cache_creation_input_tokens, cache_read_input_tokens, started_at, completed_at
    FROM model_usage ORDER BY started_at ASC"""


def database():
    """$TOKEI_ZCODE_DB，否则 ~/.zcode/cli/db/db.sqlite；文件不在返回 None。"""
    configured = os.environ.get("TOKEI_ZCODE_DB")
    path = os.path.abspath(os.path.expanduser(
        configured or os.path.join(paths.home(), ".zcode", "cli", "db", "db.sqlite")))
    return path if os.path.isfile(path) else None


def call_cost(book, model, fresh, output, cr, cw):
    """一次调用的估算成本：输出按含推理的总数计。没有价格记 0。"""
    price_id = book.pricing_id(model)
    if not price_id:
        return 0.0
    price = book.price(price_id)
    return (fresh / 1e6 * price["in"] + output / 1e6 * price["out"]
            + cr / 1e6 * price["cache_read"] + cw / 1e6 * price["cache_write"])


def read_database(path, book):
    """→ {日期: 一天的用量（含会话列表、速度样本）}。"""
    days, sessions = {}, {}
    count = _shared.count
    connection = _shared.open_sqlite(path)
    try:
        connection.execute("PRAGMA query_only=ON")
        for row_id, session_id, model, prompt, output, reasoning, cw, cr, started, completed in \
                connection.execute(_CALLS):
            started, completed = count(started), count(completed)
            stamp = completed or started
            if not stamp:
                continue
            try:
                when = datetime.fromtimestamp(stamp / 1000).astimezone()
            except (OSError, OverflowError, ValueError):
                continue
            prompt, output, reasoning, cw, cr = count(prompt), count(output), count(reasoning), count(cw), count(cr)
            fresh = max(prompt - cr - cw, 0)          # 输入含两类缓存
            if fresh + output + cr + cw <= 0:
                continue
            name = book.known_or_raw(model) or str(model or "unknown")
            day_key = when.date().isoformat()
            day = days.setdefault(day_key, _shared.new_day())
            _shared.add_usage(day, fresh, max(output - reasoning, 0), cr, cw, reasoning,
                              call_cost(book, model, fresh, output, cr, cw), name)
            if completed > started > 0:   # 起止时刻：端到端速度，含首字等待
                perf.add_sample(day.setdefault("perf", {}), name, output, (completed - started) / 1000)
            day["hours"][when.hour] += fresh + output + cr + cw
            sessions.setdefault(day_key, set()).add(str(session_id or row_id or "unknown"))
    finally:
        connection.close()
    for day_key, ids in sessions.items():
        days[day_key]["sessions"] = sorted(ids)
    return days


# ---------------------------------------------------------------- 扫描

def valid_entry(entry):
    return isinstance(entry.get("sig"), str) and _shared.valid_token_days(entry.get("days"))


def row_cost(row, price):
    return (row["in"] / 1e6 * price["in"] + (row["out"] + row["reason"]) / 1e6 * price["out"]
            + row["cr"] / 1e6 * price["cache_read"] + row["cw"] / 1e6 * price["cache_write"])


def scan(book, ranges, cache_dir=None):
    cache = ToolCache(TOOL, RULES_VERSION, cache_dir, valid_entry=valid_entry).load()
    path = database()
    days = {}
    if path:
        key = os.path.realpath(path)
        # 模型名归并和估算成本都依赖价格表
        signature = f"{_shared.sqlite_signature(path)}|{_shared.price_fingerprint(book)}"
        entry = cache.files.get(key)
        if not entry or entry.get("sig") != signature:
            entry = {"sig": signature, "days": read_database(path, book)}
            cache.put(key, entry)
        cache.keep_only({key})
        days = entry["days"]
    else:
        cache.keep_only(set())
    cache.save()

    buckets = {key: _shared.new_bucket() for key in RANGE_KEYS}
    for day_key, day in ledger.reconcile(TOOL, days).items():
        for key in ranges.keys_for(day_key):
            _shared.merge_day(buckets[key], day)
            buckets[key]["sessions"].update(day.get("sessions", []))
    return {"ranges": {key: _shared.reprice_rows(_shared.token_range(bucket, book), book, row_cost)
                       for key, bucket in buckets.items()},
            "days": days}
