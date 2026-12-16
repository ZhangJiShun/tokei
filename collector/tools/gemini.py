"""Gemini CLI 与 Antigravity 的用量：按天、按模型汇总 token 和成本。

口径见 docs/collector-spec/gemini.md。两类来源：
- Gemini CLI 的会话文件（session-*.json 整份快照、*.jsonl 追加式变更日志），助手消息带 tokens；
- Antigravity 的会话库 conversations/<id>.db，gen_metadata 表里每次生成一条 protobuf 记录。
同一会话可能有多份文件（快照、变更日志、会话库），只取最完整的一份。
"""

import json
import os
from datetime import datetime, timezone

from ..core import ledger, memo, paths, perf
from ..core.cache import ToolCache
from ..core.models import display_name
from ..core.pricing import _effort_aliases
from ..core import price_data
from ..core.timeutil import RANGE_KEYS, parse_timestamp
from . import _shared

TOOL = "gemini"
RULES_VERSION = 1

# Tokei 自动唤醒 Antigravity 时用的工作目录名；agy 会把它写进会话库，认出来的会话不算用量。
# 必须与 Swift `AntigravityWake.workDirectoryName` 一致。
WAKE_DIR_NAME = "tokei-agy-wake"
_MAX_TOKENS = 100_000_000          # 单次生成超过这个数，是记录解错位了
_MIN_EPOCH = 1_577_836_800         # 2020-01-01，更早的时间必然是解错位
_MAX_EPOCH = 1 << 34
_VARINT_BYTES = 10                 # 64 位整数最多 10 个字节
_EFFORT = _effort_aliases()
_ROLE_MODELS = price_data.ANTIGRAVITY_ROLE_MODELS
# 价格按 Antigravity 角色核实过的模型；这些模型的不同写法合成一行
_ANTIGRAVITY_MODELS = frozenset((*_ROLE_MODELS.values(), *_EFFORT.values()))
_FIELDS = ("in", "out", "cached", "thoughts")
# 逐日记录里的口径版本：账本按它判断新记录能否替换旧记录（改了解析口径就升版本）
LEDGER_VERSION = 3
ROLE_PRICING_VERSION = 2


# ---------------------------------------------------------------- 找文件

def _learned_dirs():
    """采集器从运行中的 `agy --gemini-dir X` 学到的会话目录（App 那边写进 ~/.tokei/antigravity_dirs.json）。"""
    data = _shared.read_json(os.path.join(paths.user_dir(), "antigravity_dirs.json"), {})
    dirs = data.get("dirs") if isinstance(data, dict) else None
    return [d for d in dirs if isinstance(d, str) and os.path.isabs(d)] if isinstance(dirs, list) else []


def roots():
    home = paths.home()
    gemini = os.path.join(home, ".gemini")
    t3 = os.path.join(home, ".t3", "userdata", "providers", "antigravity")
    t3_dirs = []
    if os.path.isdir(t3):
        t3_dirs = sorted(os.path.join(t3, name, "antigravity-acp", "conversations")
                         for name in os.listdir(t3) if not name.startswith("."))
    extra = [os.environ["TOKEI_ANTIGRAVITY_DIR"]] if "TOKEI_ANTIGRAVITY_DIR" in os.environ else []
    return paths.candidates(
        "TOKEI_GEMINI_DIR",
        os.path.join(gemini, "tmp"),
        os.path.join(gemini, "antigravity-cli", "conversations"),
        os.path.join(gemini, "antigravity", "conversations"),
        os.path.join(gemini, "antigravity-ide", "conversations"),
        os.path.join(gemini, "gemini-cli", "conversations"),
        *t3_dirs, *extra, *_learned_dirs())


def _wanted(root, directory, name):
    if name.endswith(".db"):
        return not name.endswith("conversation_summaries.db")
    if name.startswith("session-") and name.endswith((".json", ".jsonl")):
        return True
    if not name.endswith(".jsonl"):
        return False
    # <root>/<项目>/chats/ 下面任意深度的 .jsonl（子代理会话放在以父会话命名的子目录里）
    parts = os.path.relpath(directory, root).split(os.sep)
    return len(parts) >= 2 and parts[1] == "chats"


def session_files(dirs=None):
    """会话文件的真实路径，排好序。跳过 . 开头的文件和目录。"""
    found = set()
    for root in (dirs if dirs is not None else roots()):
        if not os.path.isdir(root):
            continue
        visited = set()
        for directory, subdirs, names in os.walk(root, followlinks=True):
            real = os.path.realpath(directory)
            if real in visited:
                subdirs[:] = []
                continue
            visited.add(real)
            subdirs[:] = [d for d in subdirs if not d.startswith(".")]
            for name in names:
                if name.startswith(".") or not _wanted(root, directory, name):
                    continue
                path = os.path.join(directory, name)
                if os.path.isfile(path):
                    found.add(os.path.realpath(path))
    return sorted(found)


# ---------------------------------------------------------------- protobuf

def _varint(data, offset):
    value = shift = 0
    for _ in range(_VARINT_BYTES):
        if offset >= len(data):
            break
        byte = data[offset]
        offset += 1
        value |= (byte & 0x7F) << shift
        if not byte & 0x80:
            return value, offset
        shift += 7
    raise ValueError("bad varint")


def fields(data):
    """[(字段号, 线型, 值)]；遇到坏数据就停在那里，前面解出来的照用。"""
    if not isinstance(data, (bytes, bytearray)):
        return []
    result, offset = [], 0
    while offset < len(data):
        try:
            key, offset = _varint(data, offset)
            wire = key & 0x7
            if wire == 0:
                value, offset = _varint(data, offset)
            elif wire == 2:
                length, offset = _varint(data, offset)
                if offset + length > len(data):
                    break
                value = data[offset:offset + length]
                offset += length
            elif wire in (1, 5):
                width = 8 if wire == 1 else 4
                if offset + width > len(data):
                    break
                value = data[offset:offset + width]
                offset += width
            else:
                break
        except ValueError:
            break
        result.append((key >> 3, wire, value))
    return result


def _duration(data):
    """google.protobuf.Duration → 秒；纳秒部分不合法返回 None。"""
    seconds = nanos = 0
    for number, wire, value in fields(data):
        if wire == 0 and number == 1:
            seconds = value
        elif wire == 0 and number == 2:
            nanos = value
    return seconds + nanos / 1e9 if nanos < 1_000_000_000 else None


def _valid_epoch(value):
    return isinstance(value, int) and _MIN_EPOCH <= value <= _MAX_EPOCH


def generation(record, fallback_epoch=None):
    """一条生成记录 → (模型, 输入不含缓存, 回复输出, 缓存读, 思考, 秒级时间, (首字秒, 流式秒)|None)；
    解不出或数字不可信返回 None。

    记录字段（Antigravity 2.36 的描述符）：19 模型名；4 用量 {2 输入, 3 输出含思考, 5 缓存读,
    9 思考, 10 回复}；11 首字延迟、12 首字到结束的流式时长（Duration）；9→4→1 开始时间（秒）。
    """
    model, inp, out, cached, thoughts, reply, epoch = "unknown", 0, 0, 0, 0, None, None
    ttft = stream = None
    for number, wire, value in fields(record):
        if wire != 2:
            continue
        if number == 11:
            ttft = _duration(value)
        elif number == 12:
            stream = _duration(value)
        elif number == 19:
            try:
                model = value.decode("utf-8")
            except UnicodeDecodeError:
                pass
        elif number == 4:
            for sub, sub_wire, amount in fields(value):
                if sub_wire != 0:
                    continue
                if sub == 2:
                    inp = amount
                elif sub == 3:
                    out = amount
                elif sub == 5:
                    cached = amount
                elif sub == 9:
                    thoughts = amount
                elif sub == 10:
                    reply = amount
        elif number == 9:
            for sub, sub_wire, inner in fields(value):
                if sub == 4 and sub_wire == 2:
                    for leaf, leaf_wire, stamp in fields(inner):
                        if leaf == 1 and leaf_wire == 0:
                            epoch = stamp
    # 宁可丢一条也不记错：错位解出的天文数字会污染逐日统计
    if not _valid_epoch(epoch):
        epoch = fallback_epoch
    if not _valid_epoch(epoch):
        return None
    if max(inp, out, cached, thoughts, reply or 0) > _MAX_TOKENS:
        return None
    if not model or len(model) > 120 or not model.isprintable():
        model = "unknown"
    # 字段 4.3 已含思考；只记回复部分，思考单独记
    visible = reply if reply is not None else max(out - thoughts, 0)
    timing = (ttft, stream) if ttft is not None and stream is not None else None
    return model, inp, visible, cached, thoughts, epoch, timing


def _step_epoch(metadata):
    """steps.metadata 的字段 1 是 google.protobuf.Timestamp。"""
    for number, wire, value in fields(metadata):
        if number != 1 or wire != 2:
            continue
        for sub, sub_wire, stamp in fields(value):
            if sub == 1 and sub_wire == 0 and _valid_epoch(stamp):
                return stamp
    return None


def _packed(data):
    values, offset = [], 0
    while offset < len(data):
        value, offset = _varint(data, offset)
        values.append(value)
    return values


def _is_wake(connection):
    try:
        rows = connection.execute("SELECT data FROM trajectory_metadata_blob").fetchall()
    except Exception:
        return False
    marker = ("/" + WAKE_DIR_NAME).encode()
    return any(isinstance(data, (bytes, bytearray)) and marker in data for (data,) in rows)


def _iso(epoch):
    return datetime.fromtimestamp(epoch, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


# 读到了但没有可记的用量（自动唤醒建的库、空会话、内容不是会话快照）。和 None（这一刻读不了）分开：
# 前者是这份文件的长期状态，不影响结果复用；后者下一轮要重读
NOTHING = "nothing"


def load_database(path):
    """Antigravity 会话库 → 会话条目；是自动唤醒、没有用量返回 NOTHING，读不了（库被锁等）返回 None。"""
    connection = None
    try:
        connection = _shared.open_sqlite(path)
        connection.execute("BEGIN")   # 两张表读同一个快照
        if _is_wake(connection):
            return NOTHING
        rows = connection.execute("SELECT idx, data FROM gen_metadata ORDER BY idx ASC").fetchall()
        try:
            step_rows = connection.execute("SELECT idx, metadata FROM steps").fetchall()
        except Exception:
            step_rows = []
    except Exception:
        return None
    finally:
        if connection is not None:
            connection.close()

    step_epochs = {}
    for idx, metadata in step_rows:
        epoch = _step_epoch(metadata)
        if epoch is not None and isinstance(idx, int):
            step_epochs[idx] = epoch
    name = os.path.basename(path)
    events, newest = [], ""
    for idx, data in rows:
        if not data:
            continue
        top = fields(data)
        # 字段 2 是这次生成引用的步骤号；记录自己没写时间时借步骤的时间
        steps = []
        for number, wire, value in top:
            if number == 2 and wire == 2:
                try:
                    steps.extend(_packed(value))
                except ValueError:
                    pass
        fallback = next((step_epochs[s] for s in steps if step_epochs.get(s) is not None), None)
        index = 0
        for number, wire, value in top:
            if number != 1 or wire != 2:
                continue
            try:
                parsed = generation(value, fallback)
            except Exception:   # 一条坏记录不连累同一个库里的其他记录
                parsed = None
            if parsed is None:
                continue
            model, inp, out, cached, thoughts, epoch, timing = parsed
            stamp = _iso(epoch)
            newest = max(newest, stamp)
            events.append({"id": f"{name}:{idx}:{index}", "ts": stamp, "model": model,
                           "in": inp + cached, "out": out, "cached": cached, "thoughts": thoughts,
                           "timing": list(timing) if timing else None})
            index += 1
    if not events:
        return NOTHING
    return {"sid": name[:-3] if name.endswith(".db") else name, "updated": newest, "rank": 3,
            "events": events}


# ---------------------------------------------------------------- Gemini CLI 会话文件

def _apply(messages, value, replace=False):
    if replace:
        messages.clear()
    if isinstance(value, dict):
        value = [value]
    if not isinstance(value, list):
        return
    for message in value:
        if isinstance(message, dict) and message.get("id"):
            messages[str(message["id"])] = message


def _replay(handle, metadata, messages):
    """变更日志逐行重放：整条消息、$set、$push、$rewindTo（回退到某条消息之前）、会话头。"""
    for line in handle:
        try:
            record = json.loads(line)
        except ValueError:
            continue
        if not isinstance(record, dict):
            continue
        rewind = record.get("$rewindTo")
        if isinstance(rewind, str):
            if rewind in messages:
                keys = list(messages)
                for key in keys[keys.index(rewind):]:
                    del messages[key]
            else:
                messages.clear()
            continue
        if isinstance(record.get("id"), str):
            messages[record["id"]] = record
            continue
        updates = record.get("$set")
        if isinstance(updates, dict):
            if isinstance(updates.get("messages"), list):
                _apply(messages, updates["messages"], replace=True)
            metadata.update(updates)
            continue
        pushed = record.get("$push")
        if isinstance(pushed, dict):
            _apply(messages, pushed.get("messages"))
            continue
        if isinstance(record.get("sessionId"), str):
            metadata.update(record)
            _apply(messages, record.get("messages"))


def _int(value):
    try:
        return int(value or 0)
    except (TypeError, ValueError, OverflowError):
        return 0


def load_session_file(path):
    """session-*.json（整份快照）或 *.jsonl（变更日志）→ 会话条目；打不开返回 None，内容不是会话快照返回 NOTHING
    （写到一半的快照写完后修改时间和大小会变，下一轮自然重读）。"""
    metadata, messages = {}, {}
    snapshot = not path.endswith(".jsonl")
    try:
        with open(path, "r", encoding="utf-8", errors="ignore") as handle:
            if snapshot:
                try:
                    record = json.loads(handle.read())
                except ValueError:
                    return NOTHING
                if not isinstance(record, dict):
                    return NOTHING
                metadata.update(record)
                _apply(messages, record.get("messages"))
            else:
                _replay(handle, metadata, messages)
    except OSError:
        return None
    events = []
    for message_id, message in messages.items():
        tokens = message.get("tokens")
        if message.get("type") != "gemini" or not isinstance(tokens, dict) or not message.get("timestamp"):
            continue
        events.append({"id": message_id, "ts": message["timestamp"], "model": message.get("model") or "unknown",
                       "in": _int(tokens.get("input")), "out": _int(tokens.get("output")),
                       "cached": _int(tokens.get("cached")), "thoughts": _int(tokens.get("thoughts")),
                       "timing": None})
    return {"sid": metadata.get("sessionId") or os.path.basename(path),
            "updated": metadata.get("lastUpdated") or "", "rank": 1 if snapshot else 2, "events": events}


# ---------------------------------------------------------------- 汇总

def event_cost(book, model, inp, out, cached, thoughts):
    """inp 含缓存；思考按输出价。"""
    price = book.price(model)
    return (max(inp - cached, 0) * price["in"] + cached * price["cache_read"]
            + (out + thoughts) * price["out"]) / 1e6


def _local_day_hour(stamp):
    parsed = parse_timestamp(stamp) if isinstance(stamp, str) else None
    if parsed is None:
        return None
    try:
        local = parsed.astimezone()
    except (ValueError, OverflowError, OSError):
        return None
    return local.date().isoformat(), local.hour


def _new_row():
    return {"in": 0, "out": 0, "cached": 0, "thoughts": 0, "cost": 0.0}


def _new_day():
    return dict(_new_row(), models={})


def _add(target, values):
    for key in _FIELDS:
        target[key] += values[key]
    target["cost"] += values["cost"]


def valid_entry(entry):
    events = entry.get("events")
    return (isinstance(entry.get("sig"), str) and isinstance(entry.get("mtime"), int)
            and isinstance(entry.get("rank"), int) and isinstance(events, list)
            and all(isinstance(e, dict) and isinstance(e.get("model"), str)
                    and all(type(e.get(k)) is int for k in _FIELDS) for e in events))


def scan(book, ranges, cache_dir=None, dirs=None):
    files = session_files(dirs)
    # 会话库的新数据可能全在 -wal 里，签名把它算上
    signatures = [(path, _shared.sqlite_signature(path)) if path.endswith(".db") else path for path in files]
    parts = {"dirs": dirs, "files": memo.files_digest([p for p in signatures if isinstance(p, str)]),
             "databases": [p for p in signatures if not isinstance(p, str)], "rules": RULES_VERSION}
    return memo.run(TOOL, parts, lambda: _scan(book, ranges, cache_dir, files), book, ranges, cache_dir)


def _scan(book, ranges, cache_dir, files):
    cache = ToolCache(TOOL, RULES_VERSION, cache_dir, valid_entry=valid_entry).load()
    entries = {}
    for path in files:
        try:
            st = os.stat(path)
        except OSError:
            continue
        database = path.endswith(".db")
        signature = _shared.sqlite_signature(path) if database else f"{st.st_mtime_ns}:{st.st_size}"
        entry = cache.files.get(path)
        if not entry or entry.get("sig") != signature:
            parsed = load_database(path) if database else load_session_file(path)
            if parsed is None or parsed is NOTHING:
                # 这一刻读不了（库被锁、打不开）：本轮结果不留作复用，下一轮重读。
                # 两种情况都沿用上次的结果，没有就跳过
                if parsed is None:
                    memo.mark_incomplete()
                if entry:
                    entries[path] = entry
                continue
            entry = parsed
            entry.update(sig=signature, mtime=st.st_mtime_ns)
            cache.put(path, entry)
        entries[path] = entry
    cache.keep_only(entries)
    cache.save()
    return summarize(entries, book, ranges)


def summarize(entries, book, ranges):
    # 同一会话的多份文件：会话库 > 变更日志 > 快照，再比最后更新时间、文件修改时间
    chosen = {}
    for path, entry in entries.items():
        sid = entry.get("sid") or path
        score = (entry["rank"], entry.get("updated") or "", entry["mtime"])
        if sid not in chosen or score > chosen[sid][0]:
            chosen[sid] = (score, entry)

    days = {}
    for sid, (_, entry) in chosen.items():
        for event in entry["events"]:
            located = _local_day_hour(event.get("ts"))
            if located is None:
                continue
            model = event.get("model") or "unknown"
            values = {key: event[key] for key in _FIELDS}
            values["cost"] = event_cost(book, model, *(values[k] for k in _FIELDS))
            day = days.setdefault(located[0], dict(
                _new_day(), sessions=set(), hours=[0] * 24,
                _ledger_version=LEDGER_VERSION, _role_pricing_version=ROLE_PRICING_VERSION))
            if event.get("timing"):
                ttft, stream = event["timing"]
                perf.add_sample(day.setdefault("perf", {}), model, values["out"], stream, ttft)
            _add(day, values)
            day["sessions"].add(sid)
            day["hours"][located[1]] += values["in"] + values["out"] + values["thoughts"]
            _add(day["models"].setdefault(model, _new_row()), values)

    buckets = {key: dict(_new_day(), sessions=set()) for key in RANGE_KEYS}
    for day_key, day in days.items():   # 会话数只能来自现存日志（被清掉的日志无从归属）
        for key in ranges.keys_for(day_key):
            buckets[key]["sessions"].update(day["sessions"])
    for day_key, day in ledger.reconcile("gemini", days).items():
        for key in ranges.keys_for(day_key):
            bucket = buckets[key]
            _add(bucket, {field: day.get(field, 0) for field in (*_FIELDS, "cost")})
            if day.get("perf"):
                perf.merge(bucket.setdefault("perf", {}), day["perf"])
            for model, usage in (day.get("models") or {}).items():
                _add(bucket["models"].setdefault(model, _new_row()),
                     {field: usage.get(field, 0) for field in (*_FIELDS, "cost")})
    for day in days.values():
        day["sessions"] = sorted(day["sessions"])
    return {"ranges": {key: format_range(bucket, book) for key, bucket in buckets.items()}, "days": days}


def group_key(model, book):
    """模型行按什么合并：Antigravity 的推理档写法（-high 等）合到实际模型，角色名保留原写法。"""
    normalized = book.normalize(model) or ""
    bare = normalized.rsplit("/", 1)[-1]
    reference = book.alias(model)
    if reference is not None and reference == _EFFORT.get(bare):
        return reference
    if reference and bare in _ROLE_MODELS:
        return bare
    return normalized if normalized in _ANTIGRAVITY_MODELS else model


def _row_cost(row, price):
    return (row["in"] / 1e6 * price["in"] + (row["out"] + row["thoughts"]) / 1e6 * price["out"]
            + row["cached"] / 1e6 * price["cache_read"])


def format_range(bucket, book):
    """输入按非缓存部分展示（与 Codex 一致）；成本按模型行以当前价格重算。"""
    grouped = {}
    for model, usage in bucket["models"].items():
        row = grouped.setdefault(group_key(model, book), _new_row())
        row["in"] += max(usage["in"] - usage["cached"], 0)
        for key in ("out", "cached", "thoughts", "cost"):
            row[key] += usage[key]
    rows = []
    for model, usage in sorted(grouped.items(), key=lambda item: -item[1]["cost"]):
        price = book.price(model)
        row = {"name": display_name(model), **usage,
               "pin": price["in"], "pout": price["out"], "pcr": price["cache_read"]}
        identity = book.alias(model) or book.normalize(model)
        if book.in_catalog(identity):
            row["model_id"] = identity
        rows.append(row)
    total_in = bucket["in"]
    result = {"hit": (bucket["cached"] / total_in * 100) if total_in else 0.0,
              "in": max(total_in - bucket["cached"], 0), "out": bucket["out"], "cached": bucket["cached"],
              "thoughts": bucket["thoughts"], "cost": bucket["cost"], "models": rows,
              "sessions": len(bucket["sessions"]),
              "perf": perf.summary(bucket.get("perf"), lambda m: display_name(group_key(m, book)))}
    return _shared.reprice_rows(result, book, _row_cost)
