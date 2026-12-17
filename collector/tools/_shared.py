"""第 2 批工具共用的小件：数字容错、只读打开 SQLite、通用的 token 账本（in/out/cr/cw/reason）。

“通用 token 账”是 OpenCode、Kimi、Qwen、Copilot、Grok、Qoder CLI 共用的口径：
in 新输入（不含缓存）、out 可见输出（不含推理）、cr 缓存读、cw 缓存写、reason 推理，
外加 cost 美元、cost_cny 人民币（官方按人民币计价的路由）、credits 点数，按模型分行。
"""

import hashlib
import json
import math
import os
import re
import sqlite3
from pathlib import Path

from ..core import ledger, perf, price_data
from ..core.models import display_name, merge_spellings, representatives, token_model_rows

TOKEN_FIELDS = ("in", "out", "cr", "cw", "reason")


# ---------------------------------------------------------------- 数字

def count(value):
    """非负整数；布尔、坏值算 0。"""
    if isinstance(value, bool):
        return 0
    try:
        return max(int(value or 0), 0)
    except (TypeError, ValueError, OverflowError):
        return 0


def number(value):
    """有限的数字（数字或数字字符串）；布尔、坏值返回 None。"""
    if isinstance(value, bool):
        return None
    if isinstance(value, (int, float)):
        result = float(value)
    elif isinstance(value, str):
        try:
            result = float(value.strip())
        except ValueError:
            return None
    else:
        return None
    return result if math.isfinite(result) else None


def integer(value):
    """整数值（3、3.0、"3" 都行）；带小数、坏值返回 None。"""
    result = number(value)
    return int(result) if result is not None and result.is_integer() else None


def read_json(path, default=None):
    try:
        with open(path, "r", encoding="utf-8") as handle:
            return json.load(handle)
    except Exception:
        return default


# ---------------------------------------------------------------- SQLite

def open_sqlite(path, timeout=1.0):
    """只读打开。工具正常退出时会清掉 -wal 侧车，但库头仍是 WAL 模式，只读连接重建索引会失败；
    这时主库已含全部数据，改用 immutable 打开。侧车还在且非空时不能这样做（会读到旧数据）。"""
    uri = Path(path).resolve().as_uri() + "?mode=ro"
    try:
        return _checked(sqlite3.connect(uri, uri=True, timeout=timeout))
    except sqlite3.OperationalError:
        try:
            pending = os.path.getsize(str(path) + "-wal") > 0
        except OSError:
            pending = False
        if pending:
            raise
        return _checked(sqlite3.connect(uri + "&immutable=1", uri=True, timeout=timeout))


def _checked(connection):
    """试读一下；读不了就关掉连接再抛出（不是库、库头坏了）。"""
    try:
        connection.execute("SELECT 1")
    except Exception:
        connection.close()
        raise
    return connection


def price_fingerprint(book):
    """价格表内容的指纹。缓存里存了按价格算好的成本时拼进签名：价格一变就重算，热缓存与冷启动一致。"""
    payload = json.dumps([price_data.BASE_PRICES, book.catalog, book.overrides, book.aliases, book.official,
                          price_data.GROK_LONG_PROMPT_TIERS, price_data.CLAUDE_LONG_PROMPT_TIERS],
                         sort_keys=True, default=str)
    return hashlib.sha256(payload.encode("utf-8")).hexdigest()[:16]


def sqlite_signature(path):
    """库文件和 -wal 的修改时间、大小；新数据可能全在 -wal 里，只看主库会漏。-shm 只读也会变，不算。"""
    parts = []
    for candidate in (path, path + "-wal"):
        try:
            st = os.stat(candidate)
        except OSError:
            continue
        parts.append(f"{candidate}:{st.st_mtime_ns}:{st.st_size}")
    return "|".join(parts) or None


def file_signature(paths):
    parts = []
    for path in paths:
        try:
            st = os.stat(path)
        except OSError:
            continue
        parts.append(f"{path}:{st.st_mtime_ns}:{st.st_size}")
    return "|".join(parts)


# ---------------------------------------------------------------- 通用 token 账

def new_day():
    """cost_cny 第一次记账时才出现：没有数据的范围输出整数 0（与旧脚本一致）。"""
    return {"in": 0, "out": 0, "cr": 0, "cw": 0, "reason": 0, "cost": 0.0, "credits": 0.0, "models": {},
            "hours": [0] * 24}


def new_bucket():
    return dict(new_day(), sessions=set())


def add_model(models, model, inp=0, out=0, cr=0, cw=0, reason=0, cost=0.0, credits=0.0, cost_cny=0.0):
    """没有模型名的用量只进合计、不进模型行。"""
    if not model:
        return
    row = models.setdefault(model, {"in": 0, "out": 0, "cr": 0, "cw": 0, "reason": 0,
                                    "cost": 0.0, "credits": 0.0, "cost_cny": 0.0})
    row["in"] += int(inp or 0)
    row["out"] += int(out or 0)
    row["cr"] += int(cr or 0)
    row["cw"] += int(cw or 0)
    row["reason"] += int(reason or 0)
    row["cost"] += float(cost or 0)
    row["credits"] += float(credits or 0)
    row["cost_cny"] += float(cost_cny or 0)


def add_usage(target, inp=0, out=0, cr=0, cw=0, reason=0, cost=0.0, model=None, credits=0.0, cost_cny=0.0):
    target["in"] += int(inp or 0)
    target["out"] += int(out or 0)
    target["cr"] += int(cr or 0)
    target["cw"] += int(cw or 0)
    target["reason"] += int(reason or 0)
    target["cost"] += float(cost or 0)
    target["credits"] = float(target.get("credits", 0.0) or 0.0) + float(credits or 0)
    target["cost_cny"] = target.get("cost_cny", 0.0) + float(cost_cny or 0)
    add_model(target["models"], model, inp, out, cr, cw, reason, cost, credits, cost_cny)


def add_hours(target, hours):
    """24 小时 token 分布逐小时加进 target["hours"]。"""
    mine = target.setdefault("hours", [0] * 24)
    for hour, amount in enumerate(hours[:24]):
        mine[hour] += amount


_WINDOWS_ABS = re.compile(r"^(?:[A-Za-z]:[\\/]|\\\\)")


def is_absolute_project(path):
    """会话记下的工作目录是不是绝对路径：POSIX 的 /…，Windows 的 C:\\… 和 \\\\server\\share。"""
    return isinstance(path, str) and (path.startswith("/") or bool(_WINDOWS_ABS.match(path)))


def public_days(days):
    """输出给外面的逐日表：去掉账本内部的来源明细（_sources，体积大且只对账本有用）。"""
    return {key: {k: v for k, v in day.items() if k != "_sources"} if isinstance(day, dict) else day
            for key, day in days.items()}


def add_project_usage(usage, day_key, project, tokens, cost=0.0, models=None, sessions=(), cost_cny=0.0):
    """往 {日期: {项目路径: {tokens, cost, cost_cny, models, sessions}}} 里加一笔（统计类命令用，见
    commands/inputs.py）。没有项目路径记在空字符串下；会话标识去重、保持先后。"""
    item = usage.setdefault(day_key, {}).setdefault(
        project or "", {"tokens": 0, "cost": 0.0, "cost_cny": 0.0, "models": {}, "sessions": []})
    item["tokens"] += int(tokens or 0)
    item["cost"] += float(cost or 0.0)
    item["cost_cny"] += float(cost_cny or 0.0)
    for name, amount in (models or {}).items():
        item["models"][name] = item["models"].get(name, 0) + int(amount or 0)
    for sid in sessions:
        if sid and sid not in item["sessions"]:
            item["sessions"].append(sid)


def merge_day(target, day):
    """把一天（或一条记录）的合计、模型行、速度样本加进 target。"""
    add_usage(target, day.get("in", 0), day.get("out", 0), day.get("cr", 0), day.get("cw", 0),
              day.get("reason", 0), day.get("cost", 0), credits=day.get("credits", 0),
              cost_cny=day.get("cost_cny", 0))
    if day.get("perf"):
        perf.merge(target.setdefault("perf", {}), day["perf"])
    if isinstance(day.get("hours"), list):
        add_hours(target, day["hours"])
    for model, row in (day.get("models") or {}).items():
        add_model(target["models"], model, row.get("in", 0), row.get("out", 0), row.get("cr", 0),
                  row.get("cw", 0), row.get("reason", 0), row.get("cost", 0),
                  credits=row.get("credits", 0), cost_cny=row.get("cost_cny", 0))


def _is_number(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool)


def valid_perf(stats_by_model):
    """缓存里的速度累加值形状对不对：{模型: {"o": 整数, "g": 数, "n": 整数, 可选直方图 {桶: 整数}}}。"""
    if not isinstance(stats_by_model, dict):
        return False
    for stats in stats_by_model.values():
        if not isinstance(stats, dict) or not all(_is_number(stats.get(key, 0)) for key in ("o", "g", "n")):
            return False
        for key in ("en", "estimated"):
            if key in stats and not _is_number(stats[key]):
                return False
        for key in ("th", "t"):
            hist = stats.get(key, {})
            if not isinstance(hist, dict) or not all(_is_number(count) for count in hist.values()):
                return False
    return True


def valid_token_days(days):
    """缓存里的逐日通用 token 账形状对不对：{日期: {数字字段…, "models": {模型: {数字字段…}}}}。
    缓存文件被改坏或结构变了没升版本时，形状不对的条目丢掉重新解析，而不是每轮都在汇总时崩。"""
    if not isinstance(days, dict):
        return False
    for day_key, day in days.items():
        if not isinstance(day_key, str) or not isinstance(day, dict):
            return False
        if any(not _is_number(day[key]) for key in ("in", "out", "cr", "cw", "reason", "cost") if key in day):
            return False
        if "perf" in day and not valid_perf(day["perf"]):
            return False
        models = day.get("models", {})
        if not isinstance(models, dict) or not all(
                isinstance(row, dict) and all(_is_number(v) for k, v in row.items() if k in TOKEN_FIELDS)
                for row in models.values()):
            return False
    return True


def token_total(values):
    return sum(values.get(key, 0) for key in TOKEN_FIELDS)


def perf_summary(stats, book):
    """速度统计；模型名和模型行同一套归并、同一个展示名，App 才对得上。"""
    reps = representatives(stats or {})
    return perf.summary(stats, lambda m: display_name(book.identity(reps.get(m, m)) or reps.get(m, m)))


def token_range(bucket, book):
    """通用 token 账的一个统计范围 → 输出格式（命中率、模型行、会话数、速度）。"""
    prompt = bucket["cr"] + bucket["cw"] + bucket["in"]
    return {"hit": (bucket["cr"] / prompt * 100) if prompt else 0.0,
            "in": bucket["in"], "out": bucket["out"], "cr": bucket["cr"], "cw": bucket["cw"],
            "reason": bucket["reason"], "cost": bucket["cost"], "cost_cny": bucket.get("cost_cny", 0),
            "credits": bucket.get("credits", 0.0), "sessions": len(bucket["sessions"]),
            "models": token_model_rows(bucket["models"], book), "perf": perf_summary(bucket.get("perf"), book)}


def unpriced_model_rows(models, book):
    """不展示单价的模型行（按点数计费、或只有输出 token 的工具）：按 token 多少排序，单价记 0。"""
    canonical = {}
    for model, usage in merge_spellings(models).items():
        row = canonical.setdefault(book.identity(model), {})
        for field in ("in", "out", "cr", "cw", "reason", "cost", "cost_cny", "credits"):
            row[field] = row.get(field, 0) + usage.get(field, 0)
    return [{"model_id": model_id, "name": display_name(model_id),
             "in": v.get("in", 0), "out": v.get("out", 0), "cr": v.get("cr", 0), "cw": v.get("cw", 0),
             "reason": v.get("reason", 0), "cost": v.get("cost", 0), "cost_cny": v.get("cost_cny", 0),
             "credits": v.get("credits", 0), "pin": 0.0, "pout": 0.0, "pcr": 0.0, "pref": None}
            for model_id, v in sorted(canonical.items(), key=lambda kv: -token_total(kv[1]))]


def reprice_rows(result, book, formula, keep_logged=False):
    """按模型行的 token 重新算成本（日志不带成本的工具，单价以本次价格表为准）。

    formula(row, price) → 美元。没有价格的模型保留原成本、单价记 0；
    keep_logged：行里已有日志记的成本就用它（按请求计价、汇总后算不回来的工具）。
    """
    total = 0.0
    for row in result["models"]:
        model_id = row.get("model_id")
        price_id = book.pricing_id(model_id) if isinstance(model_id, str) else None
        if not price_id:
            price_id = book.pricing_id(row.get("name", ""))
        identity = model_id if isinstance(model_id, str) else book.identity(row.get("name", ""))
        row["pref"] = display_name(price_id) if price_id and book.identity(price_id) != identity else None
        logged = float(row.get("cost", 0) or 0)
        if not price_id:
            total += logged
            row["pin"] = row["pout"] = row["pcr"] = 0
            continue
        price = book.price(price_id)
        cost = (logged or formula(row, price)) if keep_logged else formula(row, price)
        row["cost"] = round(cost, 6)
        row["pin"], row["pout"], row["pcr"] = price["in"], price["out"], price.get("cache_read", 0)
        total += cost
    result["cost"] = round(total, 6)
    return result


def file_sources(entries, identity_field=None, accounting_version=1):
    """账本的来源快照：每个日志文件按去重后的贡献记一份，同一会话（identity_field 指的字段）的文件合成一个来源。"""
    sources = {}
    for path, entry in entries.items():
        if not isinstance(entry, dict) or not entry.get("days"):
            continue
        identity = (identity_field(path, entry) if callable(identity_field)
                    else entry.get(identity_field) if identity_field else None)
        target = sources.setdefault(str(identity or path), {})
        for day_key, day in entry["days"].items():
            target[day_key] = ledger.combine(target.get(day_key, {}), day)
            target[day_key]["_accounting_version"] = accounting_version
    return sources


def add_record_source(sources, identity, day_key, record, hour=None):
    """一条用量记录记进账本来源快照（按会话/来源 identity 分开）：token、成本、模型行、速度样本、小时分布。"""
    days = sources.setdefault(str(identity), {})
    contribution = {field: record.get(field, 0) for field in (*TOKEN_FIELDS, "cost", "cost_cny", "credits")}
    if record.get("models"):
        contribution["models"] = record["models"]
    elif record.get("model"):
        contribution["models"] = {record["model"]: dict(contribution)}
    if record.get("perf"):
        contribution["perf"] = record["perf"]
    if isinstance(hour, int) and 0 <= hour < 24:
        contribution["hours"] = [0] * 24
        contribution["hours"][hour] = token_total(record)
    days[day_key] = ledger.combine(days.get(day_key, {}), contribution)
