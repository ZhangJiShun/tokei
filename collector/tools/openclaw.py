"""OpenClaw 的用量：任务库里的任务数，加上各代理库 / 旧版会话 JSONL 里的 token 和成本。

口径见 docs/collector-spec/openclaw.md。三个来源：
- 任务库（task_runs）：按天数任务、成功、失败；
- 代理库：全局库 agent_databases 登记的每个代理 SQLite，transcript_events 一行一个事件，
  正文是 event_json，或 zstd 压缩的 event_zstd；
- 旧版：agents/*/sessions/*.jsonl（不含 .trajectory.jsonl）。
同一个会话可能在库和 JSONL 里各有一份，只取 token 最多（再比事件数，再优先库）的那份。
消息是 pi-ai 系格式，计时复用 pi.py。成本以日志为准，没有时按价格表里确切的型号估。
"""

import glob
import io
import hashlib
import json
import os
from datetime import datetime

from ..core import ledger, paths, perf
from ..core.cache import ToolCache
from ..core.timeutil import RANGE_KEYS, parse_timestamp
from . import _shared, pi

TOOL = "openclaw"
RULES_VERSION = 2   # 逐日记录带小时分布
LEDGER_VERSION = 2  # 账本按它判断新记录能否替换旧记录

_COMPLETED = {"completed", "succeeded", "success"}
_FAILED = {"failed", "error"}
# 单条事件解压后的上限和解码窗口上限：坏的或恶意的压缩块不能把内存撑爆
_MAX_EVENT_BYTES = 4 * 1024 * 1024
_MAX_WINDOW_LOG = 22
_ZSTD_MAGIC = b"\x28\xb5\x2f\xfd"
_COPY_TOKENS = ("in", "out", "cr", "cw")      # reasoningTokens 已含在 output 里，合计不再加
_ROW_FIELDS = ("in", "out", "cr", "cw", "reason", "cost")


# ---------------------------------------------------------------- 位置

def state_dir():
    configured = os.environ.get("OPENCLAW_STATE_DIR")
    return os.path.abspath(os.path.expanduser(configured or os.path.join(paths.home(), ".openclaw")))


def database_candidates(state):
    """全局库、任务库（可用 TOKEI_OPENCLAW_DB 另指，排在前面），只留存在的文件。"""
    return [path for path in paths.candidates("TOKEI_OPENCLAW_DB", os.path.join(state, "state", "openclaw.sqlite"),
                                              os.path.join(state, "tasks", "runs.sqlite"))
            if os.path.isfile(path)]


def _connect(path):
    connection = _shared.open_sqlite(path)
    connection.execute("PRAGMA query_only=ON")
    return connection


def _columns(connection, table):
    return {row[1] for row in connection.execute(f"PRAGMA table_info({table})")}


def _tables(connection):
    return {row[0] for row in connection.execute("SELECT name FROM sqlite_master WHERE type='table'")}


def task_database(candidates):
    """第一个有 task_runs(status, created_at) 的库。"""
    for path in candidates:
        try:
            connection = _connect(path)
        except Exception:
            continue
        try:
            if "task_runs" in _tables(connection) and {"status", "created_at"} <= _columns(connection, "task_runs"):
                return path
        except Exception:
            continue
        finally:
            connection.close()
    return None


def agent_databases(candidates, state):
    """(登记表读成功与否, [代理库路径])。登记表在第一个有 agent_databases(path) 的库里；
    相对路径相对状态目录（agents 目录的上一级，按真实路径），支持 ~ 和环境变量。"""
    failed = False
    base = os.path.dirname(os.path.realpath(os.path.join(state, "agents")))
    for path in candidates:
        try:
            connection = _connect(path)
        except Exception:
            failed = True
            continue
        try:
            if "agent_databases" not in _tables(connection) or "path" not in _columns(connection, "agent_databases"):
                continue
            found, seen = [], set()
            for (raw,) in connection.execute("SELECT path FROM agent_databases"):
                if not isinstance(raw, str) or not raw.strip():
                    continue
                expanded = os.path.expandvars(os.path.expanduser(raw.strip()))
                resolved = os.path.realpath(os.path.abspath(os.path.join(base, expanded)))
                key = os.path.normcase(resolved)
                if key not in seen:
                    seen.add(key)
                    found.append(resolved)
            return True, found
        except Exception:
            failed = True
        finally:
            connection.close()
    return not failed, []


# ---------------------------------------------------------------- 任务数

def read_tasks(path):
    """{日期: {tasks, completed, failed}}，日期按本地时区（created_at 是毫秒）。"""
    days = {}
    connection = _connect(path)
    try:
        rows = connection.execute("SELECT date(created_at / 1000, 'unixepoch', 'localtime'), lower(status) "
                                  "FROM task_runs WHERE created_at > 0").fetchall()
    finally:
        connection.close()
    for day_key, status in rows:
        if not day_key:
            continue
        day = days.setdefault(day_key, {"tasks": 0, "completed": 0, "failed": 0})
        day["tasks"] += 1
        day["completed"] += status in _COMPLETED
        day["failed"] += status in _FAILED
    return days


# ---------------------------------------------------------------- zstd 正文

def _zstd_module():
    """标准库 compression.zstd（3.14+），否则第三方 zstandard；都没有返回 None（压缩事件读不了）。"""
    try:
        from compression import zstd
        return zstd
    except Exception:
        pass
    try:
        import zstandard
        return zstandard
    except Exception:
        return None


def zstd_available():
    return _zstd_module() is not None


def inflate(blob):
    """解压一条事件正文；不是完整的单个 zstd 帧、超过上限、或没有解码器都返回 None。"""
    if not isinstance(blob, (bytes, bytearray, memoryview)):
        return None
    data = bytes(blob)
    module = _zstd_module()
    if data[:4] != _ZSTD_MAGIC or module is None:
        return None
    try:
        if hasattr(module, "ZstdDecompressor") and hasattr(module, "DecompressionParameter"):
            decoder = module.ZstdDecompressor(options={module.DecompressionParameter.window_log_max: _MAX_WINDOW_LOG})
            result = decoder.decompress(data, max_length=_MAX_EVENT_BYTES + 1)
            ok = len(result) <= _MAX_EVENT_BYTES and decoder.eof and not decoder.unused_data
            return result if ok else None
        # zstandard：先限量读一遍定上限（声明了大小的帧会无视输出上限），再确认是完整的单帧
        if module.get_frame_parameters(data).window_size > 1 << _MAX_WINDOW_LOG:
            return None
        with module.ZstdDecompressor(max_window_size=_MAX_EVENT_BYTES).stream_reader(
                io.BytesIO(data), read_across_frames=True) as reader:
            if len(reader.read(_MAX_EVENT_BYTES + 1)) > _MAX_EVENT_BYTES:
                return None
        whole = module.ZstdDecompressor(max_window_size=_MAX_EVENT_BYTES).decompressobj()
        result = whole.decompress(data)
        ok = len(result) <= _MAX_EVENT_BYTES and whole.eof and not whole.unused_data
        return result if ok else None
    except Exception:
        return None


# ---------------------------------------------------------------- 一条事件

def _moment(value):
    """秒或毫秒时间戳、ISO 字符串 → 本地时间。"""
    try:
        if isinstance(value, (int, float)) and not isinstance(value, bool):
            return datetime.fromtimestamp(value / 1000 if value > 10_000_000_000 else float(value)).astimezone()
        if isinstance(value, str):
            parsed = parse_timestamp(value)
            return parsed.astimezone() if parsed is not None else None
    except (OSError, OverflowError, ValueError):
        return None
    return None


def _money(value):
    if isinstance(value, bool):
        return 0.0
    try:
        return max(float(value or 0), 0.0)
    except (TypeError, ValueError, OverflowError):
        return 0.0


def usage_record(event, book, created_at=None, session_model=None):
    """助手消息事件 → 一条用量；不是带 usage 的助手消息、或说不出时间返回 None。

    时间依次取事件 timestamp（落盘时刻）、库里的 created_at、message.timestamp（开始请求时刻）。
    模型依次取 responseModel、model、会话窗口的模型。
    """
    if not isinstance(event, dict):
        return None
    message = event.get("message")
    if not isinstance(message, dict) or message.get("role") != "assistant":
        return None
    usage = message.get("usage")
    if not isinstance(usage, dict):
        return None
    when = _moment(event.get("timestamp")) or _moment(created_at) or _moment(message.get("timestamp"))
    if when is None:
        return None
    tokens = {"in": _shared.count(usage.get("input")), "out": _shared.count(usage.get("output")),
              "cr": _shared.count(usage.get("cacheRead")), "cw": _shared.count(usage.get("cacheWrite")),
              "reason": _shared.count(usage.get("reasoningTokens"))}
    raw = next((name.strip() for name in (message.get("responseModel"), message.get("model"), session_model)
                if isinstance(name, str) and name.strip()), "")
    model = book.identity(raw) or raw or "unknown"
    logged = usage.get("cost")
    if isinstance(logged, dict):
        cost = _money(logged.get("total"))
        if cost <= 0:
            cost = sum(_money(logged.get(key)) for key in ("input", "output", "cacheRead", "cacheWrite"))
    else:
        cost = _money(logged)
    if cost <= 0 and book.in_catalog(model):
        price = book.price(model)
        cost = (tokens["in"] * price["in"] + tokens["out"] * price["out"] + tokens["cr"] * price["cache_read"]
                + tokens["cw"] * price["cache_write"]) / 1e6
        cost *= book.grok_long_prompt_factor(model, tokens["in"] + tokens["cr"] + tokens["cw"])
    record = dict(tokens, date=when.date().isoformat(), hour=when.hour, cost=cost, model=model)
    seconds = pi.stream_seconds(event.get("timestamp"), message.get("timestamp"))
    if seconds:
        record["gen"] = round(seconds, 3)
    return record


def _add_record(days, record):
    day = days.setdefault(record["date"], _shared.new_day())
    _shared.add_usage(day, record["in"], record["out"], record["cr"], record["cw"], record["reason"],
                      record["cost"], record["model"])
    day["hours"][record["hour"]] += record["in"] + record["out"] + record["cr"] + record["cw"]   # 推理已含在输出里
    if record.get("gen"):
        perf.add_sample(day.setdefault("perf", {}), record["model"], record["out"], record["gen"])


def _event_key(event, raw):
    """去重键：事件 id；没有 id 时，文本正文按原文，压缩正文按规范化后的 JSON。"""
    ident = event.get("id") if isinstance(event, dict) else None
    if isinstance(ident, str) and ident:
        return "id:" + ident
    text = raw if isinstance(raw, str) else json.dumps(event, sort_keys=True, separators=(",", ":"))
    # 只存摘要：没有 id 的正文可能很大（单条上限几 MB），整库读完前集合一直在
    return "raw:" + hashlib.sha256(text.encode("utf-8", "surrogatepass")).hexdigest()


# ---------------------------------------------------------------- 代理库、旧版 JSONL

def read_agent_database(path, book):
    """{会话 ID: {"days", "events"}}；表结构不对抛出异常（调用方跳过这个库）。"""
    connection = _connect(path)
    try:
        tables = _tables(connection)
        if "transcript_events" not in tables:
            raise ValueError("missing transcript_events")
        columns = _columns(connection, "transcript_events")
        if not {"session_id", "seq", "created_at"} <= columns or not columns & {"event_json", "event_zstd"}:
            raise ValueError("incompatible transcript_events")
        window_models = {}
        if "session_windows" in tables and {"session_id", "model"} <= _columns(connection, "session_windows"):
            window_models = {str(sid): model for sid, model in
                             connection.execute("SELECT session_id, model FROM session_windows")}
        text = "event_json" if "event_json" in columns else "NULL"
        packed = "event_zstd" if "event_zstd" in columns else "NULL"
        rows = connection.execute(f"SELECT session_id, {text}, {packed}, created_at FROM transcript_events "
                                  "ORDER BY session_id, seq")
        sessions, seen = {}, {}
        for session_id, body, blob, created_at in rows:
            raw = body if body is not None else inflate(blob)
            if raw is None:
                continue
            try:
                event = json.loads(raw)
            except (TypeError, ValueError):
                continue
            sid = str(session_id)
            key = _event_key(event, raw)
            if key in seen.setdefault(sid, set()):
                continue
            seen[sid].add(key)
            record = usage_record(event, book, created_at, window_models.get(sid))
            if record is None:
                continue
            copy = sessions.setdefault(sid, {"days": {}, "events": 0})
            _add_record(copy["days"], record)
            copy["events"] += 1
        return sessions
    finally:
        connection.close()


def read_jsonl(path, book):
    """旧版会话文件 → (会话 ID, {"days", "events"})。会话 ID 取 session 行的 id，没有用文件名。"""
    sid, days, events, seen = os.path.basename(path)[:-len(".jsonl")], {}, 0, set()
    with open(path, "r", encoding="utf-8", errors="ignore") as handle:
        for line in handle:
            if '"usage"' not in line and '"type"' not in line:
                continue
            try:
                event = json.loads(line)
            except ValueError:
                continue
            if not isinstance(event, dict):
                continue
            if event.get("type") == "session" and isinstance(event.get("id"), str) and event["id"]:
                sid = event["id"]
            key = _event_key(event, line)
            if key in seen:
                continue
            seen.add(key)
            record = usage_record(event, book)
            if record is not None:
                _add_record(days, record)
                events += 1
    return sid, {"days": days, "events": events}


def jsonl_files(state):
    return sorted(path for path in glob.glob(os.path.join(state, "agents", "*", "sessions", "*.jsonl"))
                  if not path.endswith(".trajectory.jsonl"))


# ---------------------------------------------------------------- 汇总

def valid_entry(entry):
    if not isinstance(entry.get("sig"), str):
        return False
    kind = entry.get("kind")
    if kind == "tasks":   # 汇总时会直接取这些字段：形状不对的条目丢掉重新读
        days = entry.get("days")
        return isinstance(days, dict) and all(
            isinstance(counts, dict) and all(isinstance(counts.get(f), int) for f in ("tasks", "completed", "failed"))
            for counts in days.values())
    if kind == "sqlite":
        sessions = entry.get("sessions")
        return isinstance(sessions, dict) and all(_valid_copy(copy) for copy in sessions.values())
    return kind == "jsonl" and isinstance(entry.get("sid"), str) and _valid_copy(entry.get("copy"))


def _valid_copy(copy):
    return isinstance(copy, dict) and _shared.valid_token_days(copy.get("days"))


def _copy_score(copy, source):
    tokens = sum(day.get(field, 0) for day in copy["days"].values() for field in _COPY_TOKENS)
    return tokens, copy.get("events", 0), 1 if source == "sqlite" else 0


def _refresh(cache, key, signature, read, kind, field):
    """签名没变用缓存；变了重读，读失败时沿用旧条目（库被锁、读到一半）。"""
    entry = cache.files.get(key)
    if entry and entry.get("kind") == kind and entry["sig"] == signature:
        return entry
    try:
        value = read()
    except Exception:
        return entry if entry and entry.get("kind") == kind else None
    entry = dict(value, kind=kind, sig=signature) if field is None else {"kind": kind, "sig": signature, field: value}
    cache.put(key, entry)
    return entry


def scan(book, ranges, cache_dir=None):
    state = state_dir()
    candidates = database_candidates(state)
    cache = ToolCache(TOOL, RULES_VERSION, cache_dir, valid_entry=valid_entry).load()
    fingerprint = _shared.price_fingerprint(book)
    live = {}

    task_days = {}
    task_path = task_database(candidates)
    if task_path:
        signature = _shared.sqlite_signature(task_path)
        entry = _refresh(cache, "tasks:" + task_path, signature, lambda: read_tasks(task_path), "tasks", "days") \
            if signature else cache.files.get("tasks:" + task_path)
        if entry:
            live["tasks:" + task_path] = entry
            task_days = entry["days"]

    copies = []   # (会话 ID, 副本, 来源)，按库的登记顺序、再按 JSONL 路径
    registry_ok, databases = agent_databases(candidates, state) if candidates else (True, [])
    packed = "zstd" if databases and zstd_available() else "plain"
    for path in databases:
        key = "sqlite:" + os.path.realpath(path)
        signature = _shared.sqlite_signature(path)
        entry = cache.files.get(key)
        if signature:
            entry = _refresh(cache, key, f"{signature}|{packed}|{fingerprint}",
                             lambda: read_agent_database(path, book), "sqlite", "sessions")
        if entry and entry.get("kind") == "sqlite":
            live[key] = entry
            copies.extend((sid, copy, "sqlite") for sid, copy in entry["sessions"].items())
    if not registry_ok:   # 登记表一时读不了：已缓存的代理库照用，不当成被删
        for key, entry in cache.files.items():
            if entry.get("kind") == "sqlite" and key not in live:
                live[key] = entry
                copies.extend((sid, copy, "sqlite") for sid, copy in entry["sessions"].items())

    for path in jsonl_files(state):
        try:
            st = os.stat(path)
        except OSError:
            continue
        entry = _refresh(cache, path, f"{st.st_mtime_ns}:{st.st_size}:{fingerprint}",
                         lambda: dict(zip(("sid", "copy"), read_jsonl(path, book))), "jsonl", None)
        if entry:
            live[path] = entry
            copies.append((entry["sid"], entry["copy"], "jsonl"))
    cache.keep_only(live)
    cache.save()

    # 每个会话只取一份：token 多的、事件多的、库里的优先；完全一样取先出现的
    chosen = {}
    for sid, copy, source in copies:
        score = _copy_score(copy, source)
        if sid not in chosen or score > chosen[sid][0]:
            chosen[sid] = (score, copy)

    days, day_sessions = {}, {}
    for sid, (_score, copy) in chosen.items():
        for day_key, day in copy["days"].items():
            if not ranges.keys_for(day_key):
                continue
            _shared.merge_day(days.setdefault(day_key, _shared.new_day()), day)
            day_sessions.setdefault(day_key, set()).add(sid)

    buckets = {key: dict(_shared.new_bucket(), tasks=0, completed=0, failed=0) for key in RANGE_KEYS}
    for day_key, counts in task_days.items():
        for key in ranges.keys_for(day_key):
            for field in ("tasks", "completed", "failed"):
                buckets[key][field] += counts[field]
    for day_key, day in days.items():
        day["_ledger_version"] = LEDGER_VERSION
        for key in ranges.keys_for(day_key):
            buckets[key]["sessions"].update(day_sessions[day_key])
    sources = _shared.file_sources({sid: copy for sid, (_score, copy) in chosen.items()})
    for day_key, day in ledger.reconcile("openclaw", days, sources).items():
        for key in ranges.keys_for(day_key):
            bucket = buckets[key]
            for field in _ROW_FIELDS:
                bucket[field] += day.get(field, 0)
            if day.get("perf"):
                perf.merge(bucket.setdefault("perf", {}), day["perf"])
            for model, usage in (day.get("models") or {}).items():
                row = bucket["models"].setdefault(model, {"in": 0, "out": 0, "cr": 0, "cw": 0, "reason": 0,
                                                          "cost": 0.0})
                for field in _ROW_FIELDS:
                    row[field] += usage.get(field, 0)
    return {"ranges": {key: _range(bucket, book) for key, bucket in buckets.items()}, "days": days}


def _range(bucket, book):
    """与通用 token 账相同，但多任务三项，没有 cost_cny / credits；模型行的这两项是整数 0。"""
    result = _shared.token_range(bucket, book)
    del result["cost_cny"], result["credits"]
    result.update(tasks=bucket["tasks"], completed=bucket["completed"], failed=bucket["failed"])
    return result
