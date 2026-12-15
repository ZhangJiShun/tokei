"""Grok Bot 桌面应用的活动量：读它本地存的会话快照（*.blob，JSON），按天数会话、提问、调用、工具和活跃时长。

口径见 docs/collector-spec/grok_bot.md。快照里没有模型、token 和计费字段，所以只数活动，
token 恒为 0（不能拿文字长度冒充 token）。额度另见 collector/quotas/grok_bot.py。
- 花名册快照（value.rows）列出各会话的 ID 和最后一条消息的标记；
- 会话快照（value.entries）是一个会话的条目流，不带会话 ID，靠标记和花名册对上；
- 同一个会话可能存了几份快照（不同键），按条目边界的指纹去重，留修改时间最新的那份。
"""

import glob
import hashlib
import json
import os
from datetime import datetime, timezone

from ..core import paths
from ..core.cache import ToolCache
from ..core.timeutil import RANGE_KEYS
from . import _shared

TOOL = "grok_bot"
RULES_VERSION = 1
MAX_BLOB_BYTES = 64 * 1024 * 1024   # 更大的不读，免得一个异常文件撑爆内存
ACTIVE_GAP_SECONDS = 5 * 60         # 相邻两条间隔不超过 5 分钟才算在活跃时长里
COUNTERS = ("calls", "turns", "tools", "duration")


def roots():
    appdata = os.environ.get("APPDATA") or os.path.join(paths.home(), "AppData", "Roaming")
    tail = ("Grok Bot", "sand-client-persistence")
    return paths.existing_dirs(paths.candidates(
        "TOKEI_GROK_BOT_DIR",
        os.path.join(paths.home(), "Library", "Application Support", *tail),
        os.path.join(appdata, *tail),
        os.path.join(paths.home(), ".config", *tail)))


def blob_files():
    """[(真实路径, stat)]：各根目录下的 *.blob；软链接指到根目录外的不读。"""
    found = {}
    for root in roots():
        for path in glob.glob(os.path.join(root, "*.blob")):
            try:
                real = os.path.realpath(path)
                if os.path.commonpath((root, real)) != root:
                    continue
                found[real] = os.stat(real)
            except (OSError, ValueError):
                continue
    return sorted(found.items())


def _roster(rows):
    """花名册：每个会话的 ID 和能认出它的标记（最后一条消息 / 条目的 ID、请求 ID）。"""
    result = []
    for row in rows:
        if not isinstance(row, dict) or not isinstance(row.get("id"), str) or not row["id"]:
            continue
        last = row.get("lastEntry") if isinstance(row.get("lastEntry"), dict) else {}
        markers = {value for value in (row.get("lastMessageId"), row.get("newestEntryId"),
                                       last.get("id"), last.get("requestId"))
                   if isinstance(value, str) and value}
        result.append({"id": row["id"], "markers": sorted(markers)})
    return result


def _seconds(value):
    """timestampMs → 秒；也接受秒。坏值、非正数返回 None。"""
    number = _shared.number(value)
    if number is None or number <= 0:
        return None
    return number / 1000.0 if number > 100_000_000_000 else number


def _active_seconds(moments):
    ordered = sorted(set(moments))
    return sum(int(b - a) for a, b in zip(ordered, ordered[1:]) if 0 < b - a <= ACTIVE_GAP_SECONDS)


def _transcript(entries):
    """会话条目流 → 逐日计数、用于对花名册的标记、去重用的指纹。"""
    days, ids = {}, []
    for entry in entries:
        if not isinstance(entry, dict):
            continue
        moment = _seconds(entry.get("timestampMs"))
        if moment is None:
            continue
        try:
            day_key = datetime.fromtimestamp(moment, timezone.utc).astimezone().date().isoformat()
        except (OverflowError, OSError, ValueError):
            continue
        day = days.setdefault(day_key, {"turns": set(), "calls": set(), "tools": set(), "moments": []})
        entry_id = entry.get("id") if isinstance(entry.get("id"), str) and entry.get("id") else None
        # 没有 ID 的条目用（前面有几条带 ID 的, 毫秒时刻）区分
        key = entry_id or (len(ids), int(moment * 1000))
        if entry_id:
            ids.append(entry_id)
        day["moments"].append(moment)
        kind = entry.get("kind")
        if kind == "message" and entry.get("role") == "user":
            day["turns"].add(key)
        elif kind == "send-message":
            request = entry.get("requestId")
            day["calls"].add(request if isinstance(request, str) and request else key)
            message = entry.get("message")
            if isinstance(message, dict) and message.get("type") == "connector":
                day["tools"].add(key)
    boundary = "\0".join([str(len(ids)), ids[0] if ids else "", ids[-1] if ids else ""])
    return {"kind": "transcript",
            "days": {day_key: {"turns": len(day["turns"]), "calls": len(day["calls"]),
                               "tools": len(day["tools"]), "duration": _active_seconds(day["moments"])}
                     for day_key, day in days.items()},
            "markers": sorted(set(ids[:4] + ids[-64:])),
            "fingerprint": hashlib.sha256(boundary.encode("utf-8")).hexdigest()}


def read_blob(path, size):
    """一个快照 → 花名册 / 会话 / 不相关（ignored）。空文件、超大、坏 JSON 都算不相关。"""
    if size <= 0 or size > MAX_BLOB_BYTES:
        return {"kind": "ignored"}
    try:
        with open(path, "r", encoding="utf-8") as handle:
            root = json.load(handle)
    except (OSError, UnicodeDecodeError, ValueError, RecursionError):
        return {"kind": "ignored"}
    value = root.get("value") if isinstance(root, dict) else None
    if not isinstance(value, dict):
        return {"kind": "ignored"}
    if isinstance(value.get("rows"), list):
        return {"kind": "roster", "rows": _roster(value["rows"])}
    if isinstance(value.get("entries"), list):
        return _transcript(value["entries"])
    return {"kind": "ignored"}


def _valid_counts(days):
    fields = ("turns", "calls", "tools", "duration")
    return isinstance(days, dict) and all(
        isinstance(day, dict) and all(isinstance(day.get(key), int) for key in fields) for day in days.values())


def valid_entry(entry):
    """形状不对的缓存条目丢掉重新解析（汇总时会直接取这些字段）。"""
    if not isinstance(entry.get("sig"), str) or not isinstance(entry.get("mtime"), int):
        return False
    kind = entry.get("kind")
    if kind == "roster":
        return isinstance(entry.get("rows"), list) and all(
            isinstance(row, dict) and isinstance(row.get("id"), str) and isinstance(row.get("markers"), list)
            for row in entry["rows"])
    if kind == "transcript":
        return isinstance(entry.get("fingerprint"), str) and isinstance(entry.get("markers"), list) \
            and _valid_counts(entry.get("days"))
    return kind == "ignored"


def match_sessions(transcripts, roster):
    """{快照路径: 会话 ID}。按路径顺序逐个找第一个还没被认领、有共同标记的花名册行；
    只有一份快照和一行花名册时，对不上标记也认作同一个会话。认不出来的用指纹当会话 ID。"""
    free = list(range(len(roster)))
    owner = {}
    for path, entry in transcripts:
        markers = set(entry.get("markers") or [])
        hit = next((index for index in free if markers.intersection(roster[index]["markers"])), None)
        if hit is not None:
            owner[path] = roster[hit]["id"]
            free.remove(hit)
    if len(transcripts) == 1 and len(roster) == 1 and transcripts[0][0] not in owner:
        owner[transcripts[0][0]] = roster[0]["id"]
    return {path: owner.get(path) or entry["fingerprint"] or path for path, entry in transcripts}


def scan(book, ranges, cache_dir=None):
    cache = ToolCache(TOOL, RULES_VERSION, cache_dir, valid_entry=valid_entry).load()
    entries = {}
    for path, st in blob_files():
        signature = f"{st.st_mtime_ns}:{st.st_size}"
        entry = cache.files.get(path)
        if not entry or entry.get("sig") != signature:
            entry = dict(read_blob(path, st.st_size), sig=signature, mtime=st.st_mtime_ns)
            cache.put(path, entry)
        entries[path] = entry
    cache.keep_only(entries)
    cache.save()

    roster = [row for entry in entries.values() if entry["kind"] == "roster" for row in entry.get("rows") or []]
    newest = {}
    for path, entry in entries.items():
        if entry["kind"] != "transcript":
            continue
        current = newest.get(entry["fingerprint"])
        if current is None or entry["mtime"] > current[1]["mtime"]:
            newest[entry["fingerprint"]] = (path, entry)
    transcripts = list(newest.values())
    owners = match_sessions(transcripts, roster)

    days = {}
    buckets = {key: dict(dict.fromkeys(COUNTERS, 0), sessions=set()) for key in RANGE_KEYS}
    for path, entry in transcripts:
        sid = owners[path]
        for day_key, counts in (entry.get("days") or {}).items():
            day = days.setdefault(day_key, dict(dict.fromkeys(COUNTERS, 0), sessions=set()))
            day["sessions"].add(sid)
            for field in COUNTERS:
                day[field] += int(counts.get(field, 0) or 0)
            for key in ranges.keys_for(day_key):
                buckets[key]["sessions"].add(sid)
                for field in COUNTERS:
                    buckets[key][field] += int(counts.get(field, 0) or 0)
    for day in days.values():
        day["sessions"] = sorted(day["sessions"])
    return {"ranges": {key: {"in": 0, "out": 0, "sessions": len(bucket["sessions"]),
                             **{field: bucket[field] for field in COUNTERS}}
                       for key, bucket in buckets.items()},
            "days": days}
