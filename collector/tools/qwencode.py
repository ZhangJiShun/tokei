"""Qwen Code 的用量：逐次调用记录 usage/token-usage-*.jsonl，加会话累计 usage_record.jsonl 补缺。

口径见 docs/collector-spec/qwencode.md。日志不带成本，按价格表估（无公开价的模型记 0）。
逐次记录保留不全时（被清理过），会话累计减去逐次记录的差额作为“时间不明”的补充计入。
"""

import glob
import json
import os
from datetime import date, datetime

from ..core import ledger, paths
from ..core.cache import ToolCache
from ..core.timeutil import RANGE_KEYS, parse_timestamp
from . import _shared

TOOL = "qwencode"
RULES_VERSION = 1
_SUM_FIELDS = _shared.TOKEN_FIELDS + ("cost", "cost_cny")


def home():
    return os.path.abspath(os.path.expanduser(os.environ.get("QWEN_HOME", os.path.join(paths.home(), ".qwen"))))


def runtime_dirs(qwen_home):
    """逐次记录写在运行时目录：环境变量 QWEN_RUNTIME_DIR > settings.json 的 advanced.runtimeOutputDir > ~/.qwen。"""
    if os.environ.get("QWEN_RUNTIME_DIR"):
        return [os.path.abspath(os.path.expanduser(os.environ["QWEN_RUNTIME_DIR"]))]
    settings = _shared.read_json(os.path.join(qwen_home, "settings.json"), {})
    advanced = settings.get("advanced") if isinstance(settings, dict) else None
    configured = advanced.get("runtimeOutputDir") if isinstance(advanced, dict) else None
    if isinstance(configured, str) and configured and (
            os.path.isabs(os.path.expanduser(configured)) or configured.startswith("~")):
        return [os.path.abspath(os.path.expanduser(configured))]
    return [qwen_home]


def sources():
    qwen_home = home()
    requests = sorted({p for d in runtime_dirs(qwen_home) for p in glob.glob(os.path.join(d, "usage", "token-usage-*.jsonl"))})
    summary = os.path.join(qwen_home, "usage_record.jsonl")
    return requests, (summary if os.path.isfile(summary) else None)


def _moment(value):
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        try:
            return datetime.fromtimestamp(float(value) / 1000 if value > 10_000_000_000 else float(value)).astimezone()
        except (OSError, OverflowError, ValueError):
            return None
    if isinstance(value, str):
        parsed = parse_timestamp(value)
        return parsed.astimezone() if parsed else None
    return None


def usage_parts(model, values, book):
    """一组 token → (新输入, 输出, 缓存读, 思考, 成本)。inputTokens 含缓存；没有公开价的模型成本记 0。"""
    values = values if isinstance(values, dict) else {}
    total = _shared.count(values.get("inputTokens"))
    cached = _shared.count(values.get("cachedTokens"))
    if total == 0 and cached > 0:
        total = cached
    cached = min(cached, total)
    out, thoughts = _shared.count(values.get("outputTokens")), _shared.count(values.get("thoughtsTokens"))
    price_id = book.pricing_id(model)
    if price_id:
        price = book.price(price_id)
        cost = ((total - cached) * price["in"] + cached * price["cache_read"] + (out + thoughts) * price["out"]) / 1e6
    else:
        cost = 0.0
    return total - cached, out, cached, thoughts, cost


def _entry(day, hour, session, project=""):
    return dict(_shared.new_day(), date=day, hour=hour, session=session, project=project)


def request_entry(record, book):
    """逐次记录（schemaVersion 1）→ 一条用量；缺 ID、会话或日期返回 None。"""
    if not isinstance(record, dict) or _shared.count(record.get("schemaVersion")) != 1:
        return None
    record_id, session = str(record.get("id") or "").strip(), str(record.get("sessionId") or "").strip()
    if not record_id or not session:
        return None
    model = str(record.get("model") or "unknown")
    when = _moment(record.get("timestamp"))
    day = str(record.get("localDate") or "")
    try:
        date.fromisoformat(day)
    except ValueError:
        day = when.date().isoformat() if when else ""
    if not day:
        return None
    entry = _entry(day, when.hour if when else None, session)
    inp, out, cached, thoughts, cost = usage_parts(model, record, book)
    _shared.add_usage(entry, inp, out, cached, 0, thoughts, cost, model)
    return entry


def summary_entry(record, book):
    """会话累计（version 1）→ 一条用量（按模型分行）；不合格返回 None。"""
    if not isinstance(record, dict) or record.get("version") != 1:
        return None
    session = str(record.get("sessionId") or "").strip()
    when = _moment(record.get("timestamp") or record.get("startTime"))
    models = record.get("models") or {}
    if not session or not when or not isinstance(models, dict):
        return None
    entry = _entry(when.date().isoformat(), when.hour, session, record.get("project") or "")
    for model, values in models.items():
        inp, out, cached, thoughts, cost = usage_parts(str(model), values, book)
        _shared.add_usage(entry, inp, out, cached, 0, thoughts, cost, str(model))
    return entry


def _read(paths_):
    for path in paths_:
        try:
            with open(path, encoding="utf-8", errors="ignore") as handle:
                for line in handle:
                    try:
                        value = json.loads(line)
                    except ValueError:
                        continue
                    if isinstance(value, dict):
                        yield value
        except OSError:
            continue


def _remainder(entry, requests):
    """会话累计减去已有的逐次记录：只补差额，不重复计、也不丢掉逐次记录的时间。"""
    for request in requests:
        for model, values in request["models"].items():
            target = entry["models"].get(model)
            if target is not None:
                for field in _SUM_FIELDS:
                    target[field] = target.get(field, 0) - values.get(field, 0)
    for values in entry["models"].values():
        # 逐次记录的缓存细分可能比累计更全：总输入不超过差额，缓存读写优先保留
        remaining = max(sum(values.get(k, 0) for k in ("in", "cr", "cw")), 0)
        for field in _SUM_FIELDS:
            values[field] = max(values.get(field, 0), 0)
        values["cr"] = min(values["cr"], remaining)
        values["cw"] = min(values["cw"], remaining - values["cr"])
        values["in"] = remaining - values["cr"] - values["cw"]
    for field in _SUM_FIELDS:
        entry[field] = sum(v.get(field, 0) for v in entry["models"].values())
    entry["hour"] = None   # 差额是哪些调用、在什么时候，累计里看不出来


def entries(request_files, summary_file, book):
    requests = {}
    for record in _read(request_files):
        record_id = str(record.get("id") or "").strip()
        entry = request_entry(record, book)
        if record_id and entry is not None:
            requests[record_id] = entry   # 同一 ID 重复写，以最后一次为准
    result = list(requests.values())
    with_requests = {e["session"] for e in result}
    summaries = {}
    if summary_file:
        for record in _read([summary_file]):
            session = str(record.get("sessionId") or "").strip()
            if session:
                summaries[session] = record   # 累计记录，取最后一条
    for session, record in summaries.items():
        entry = summary_entry(record, book)
        if entry is None:
            continue
        if session in with_requests:
            _remainder(entry, [r for r in requests.values() if r["session"] == session])
        if _shared.token_total(entry):
            result.append(entry)
    return group(result)


def group(found):
    """同一会话同一小时的调用合成一条（缓存小、相加顺序也与旧口径一致）。"""
    grouped = {}
    for entry in found:
        key = (entry["session"], entry["date"], entry["hour"])
        if key not in grouped:
            grouped[key] = _entry(entry["date"], entry["hour"], entry["session"], entry.get("project") or "")
        _shared.merge_day(grouped[key], entry)
    return list(grouped.values())


def _signature(files):
    parts = []
    for path in sorted(files):
        try:
            st = os.stat(path)
        except OSError:
            continue
        parts.append(f"{path}:{st.st_mtime_ns}:{st.st_size}")
    return "|".join(parts) or None


def valid_entry(entry):
    return isinstance(entry.get("sig"), str) and isinstance(entry.get("entries"), list) \
        and all(isinstance(e, dict) and isinstance(e.get("date"), str) for e in entry["entries"])


def scan(book, ranges, cache_dir=None):
    request_files, summary_file = sources()
    signature = _signature(request_files + ([summary_file] if summary_file else []))
    if signature:
        signature += "|" + _shared.price_fingerprint(book)   # 缓存里存的是估算后的成本
    cache = ToolCache(TOOL, RULES_VERSION, cache_dir, valid_entry=valid_entry).load()
    found = []
    if signature:
        entry = cache.files.get("usage")
        if not entry or entry.get("sig") != signature:
            entry = {"sig": signature, "entries": entries(request_files, summary_file, book)}
            cache.put("usage", entry)
        found = entry["entries"]
        cache.keep_only({"usage"})
    else:
        cache.keep_only(set())
    cache.save()

    ledger.active() and ledger.active().prepare_unpriced(TOOL, book)
    days, snapshots = {}, {}
    buckets = {key: _shared.new_bucket() for key in RANGE_KEYS}
    for entry in found:
        keys = ranges.keys_for(entry["date"])
        if not keys:
            continue
        _shared.add_record_source(snapshots, entry["session"] or "unknown", entry["date"], entry, entry.get("hour"))
        day = days.setdefault(entry["date"], _shared.new_day())
        _shared.merge_day(day, entry)
        if isinstance(entry.get("hour"), int) and 0 <= entry["hour"] < 24:
            day["hours"][entry["hour"]] += _shared.token_total(entry)
        for key in keys:
            buckets[key]["sessions"].add(entry["session"])
    for day_key, day in ledger.reconcile(TOOL, days, snapshots).items():
        for key in ranges.keys_for(day_key):
            _shared.merge_day(buckets[key], day)
    return {"ranges": {key: format_range(bucket, book) for key, bucket in buckets.items()}, "days": days}


def _row_cost(row, price):
    return (row["in"] / 1e6 * price["in"] + (row["out"] + row["reason"]) / 1e6 * price["out"]
            + row["cr"] / 1e6 * price["cache_read"])


def format_range(bucket, book):
    return _shared.reprice_rows(_shared.token_range(bucket, book), book, _row_cost)
