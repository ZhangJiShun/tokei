"""Command Code CLI 的用量：读 projects/<项目>/<会话>.jsonl 里助手消息的 usage，按天、按模型汇总。

口径见 docs/collector-spec/cmdcode.md。四个桶彼此独立；costUsd 是日志里记的真实成本，不重算。
同一条消息可能出现在多个转录文件里：按消息身份跨文件只算一次（按路径顺序，先到先得）。
"""

import glob
import hashlib
import json
import math
import os
from datetime import datetime, timezone

from ..core import ledger, paths
from ..core.cache import ToolCache
from ..core.timeutil import RANGE_KEYS
from . import _shared

TOOL = "cmdcode"
RULES_VERSION = 2   # 事件带小时、会话带工作目录、账本来源口径
PARSER_VERSION = 3  # 账本来源快照的口径版本
_MARKERS = ('"assistant"', '"session"', '"model_change"')


def roots():
    return [os.path.abspath(os.path.expanduser(os.environ.get("TOKEI_CMDCODE_DIR")
                                               or os.path.join(paths.home(), ".commandcode")))]


def session_files():
    """会话转录；hooks-audit-* 是钩子审计日志，名字里带点的（x.backup.jsonl 之类）是副本，都不算。"""
    found = set()
    for root in roots():
        for path in glob.glob(os.path.join(root, "projects", "*", "*.jsonl")):
            name = os.path.basename(path)
            if name.startswith("hooks-audit-") or "." in name[:-len(".jsonl")]:
                continue
            if os.path.isfile(path):
                found.add(os.path.abspath(path))
    return sorted(found)


def _tokens(value):
    if isinstance(value, bool):
        return 0
    try:
        return max(int(value or 0), 0)
    except (TypeError, ValueError, OverflowError):
        return 0


def _dollars(value):
    """日志记的美元；坏值、负数、离谱的大数记 0。"""
    if isinstance(value, bool):
        return 0.0
    try:
        amount = float(value or 0)
    except (TypeError, ValueError, OverflowError):
        return 0.0
    return amount if math.isfinite(amount) and 0 <= amount <= 1_000_000 else 0.0


def _moment(value):
    """ISO 时间 → 本地时间；不带时区的按 UTC。"""
    if not isinstance(value, str) or not value:
        return None
    text = value.strip()
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    try:
        parsed = datetime.fromisoformat(text)
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=timezone.utc)
        return parsed.astimezone()
    except (TypeError, ValueError, OverflowError, OSError):
        return None


def _identity(record, nested, timestamp, usage, model):
    """消息身份：有消息 ID 用（ID, 时刻）；没有就用（时刻, 原样的 usage, 模型）。
    账本里的来源编号由它算出，写法必须保持不变，否则已存的历史会被当成另一批来源重复计入。"""
    message_id = record.get("id") or record.get("messageId") or nested.get("id")
    if isinstance(message_id, str) and message_id:
        text = f"{message_id}\0{timestamp}"
    else:
        text = json.dumps({"timestamp": timestamp, "usage": usage, "model": model},
                          sort_keys=True, separators=(",", ":"), ensure_ascii=False)
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def read_session(path, book):
    """一个转录 → (用量事件列表, 会话 ID)。文件内同一身份只留第一条。"""
    events, seen, sid, active_model, project = [], set(), None, None, None
    try:
        with open(path, "r", encoding="utf-8", errors="ignore") as handle:
            for line in handle:
                if not any(marker in line for marker in _MARKERS):
                    continue
                try:
                    record = json.loads(line)
                except ValueError:
                    continue
                if not isinstance(record, dict):
                    continue
                kind = record.get("type")
                if kind in ("session", "model_change"):
                    if kind == "session":
                        found = record.get("id") or record.get("sessionId")
                        if sid is None and isinstance(found, str) and found:
                            sid = found
                        workspace = record.get("cwd")
                        if isinstance(workspace, str) and workspace and project is None:
                            project = workspace
                    model = record.get("model")
                    if isinstance(model, str) and model:
                        active_model = model
                    continue
                nested = record.get("message")
                nested = nested if isinstance(nested, dict) else {}
                if (nested.get("role") or record.get("role")) != "assistant" or kind not in (None, "message"):
                    continue
                found = record.get("sessionId") or record.get("session_id")
                if sid is None and isinstance(found, str) and found:
                    sid = found
                usage = record.get("usage")
                usage = usage if isinstance(usage, dict) else nested.get("usage")
                if not isinstance(usage, dict):
                    continue
                values = [_tokens(usage.get(name)) for name in
                          ("inputTokens", "outputTokens", "cacheReadTokens", "cacheWriteTokens")]
                cost = _dollars(usage.get("costUsd"))
                if not sum(values) and not cost:
                    continue
                timestamp = record.get("timestamp") or nested.get("timestamp")
                when = _moment(timestamp)
                if when is None:
                    continue
                model = record.get("model") or nested.get("model") or active_model
                identity = _identity(record, nested, timestamp, usage, model)
                if identity in seen:
                    continue
                seen.add(identity)
                shown = book.known_or_raw(model) if isinstance(model, str) and model else None
                events.append({"id": identity, "day": when.date().isoformat(), "hour": when.hour, "in": values[0],
                               "out": values[1], "cr": values[2], "cw": values[3], "cost": cost, "model": shown})
    except OSError:
        return None, sid, project   # 读不了：调用方本轮记空、不写缓存
    return events, sid, project


def valid_entry(entry):
    return (isinstance(entry.get("sig"), str) and isinstance(entry.get("sid"), str)
            and isinstance(entry.get("proj"), (str, type(None)))
            and isinstance(entry.get("events"), list) and all(_valid_event(e) for e in entry["events"]))


def _valid_event(event):
    """汇总时会直接取这些字段；形状不对的缓存条目丢掉重新解析。"""
    return isinstance(event, dict) and isinstance(event.get("id"), str) and isinstance(event.get("day"), str) \
        and all(isinstance(event.get(key), (int, float)) for key in ("in", "out", "cr", "cw", "cost")) \
        and (event.get("model") is None or isinstance(event.get("model"), str))


def scan(book, ranges, cache_dir=None):
    cache = ToolCache(TOOL, RULES_VERSION, cache_dir, valid_entry=valid_entry).load()
    prices = _shared.price_fingerprint(book)   # 模型行的名字按价格表归一，价格表一变就重读
    entries = {}
    for path in session_files():
        try:
            st = os.stat(path)
        except OSError:
            continue
        signature = f"{st.st_mtime_ns}:{st.st_size}|{prices}"
        entry = cache.files.get(path)
        if not entry or entry["sig"] != signature:
            events, sid, project = read_session(path, book)
            if events is None:   # 读不了的文件：本轮记空，不写缓存，下轮重读
                entries[path] = {"sig": "", "events": [], "sid": sid or path, "proj": project}
                continue
            entry = {"sig": signature, "events": events, "sid": sid or path, "proj": project}
            cache.put(path, entry)
        entries[path] = entry
    cache.keep_only(entries)
    cache.save()

    # 先按文件记账再并进逐日（与逐文件合计的相加顺序一致，成本没有浮点尾差）
    days, sessions, projects, snapshots, counted, project_usage = {}, {}, {}, {}, set(), {}
    for path in sorted(entries):
        entry, own = entries[path], {}
        for event in entry["events"]:
            if event["id"] in counted:
                continue
            counted.add(event["id"])
            day = own.setdefault(event["day"], _shared.new_day())
            _shared.add_usage(day, event["in"], event["out"], event["cr"], event["cw"], 0,
                              event["cost"], event["model"])
            hour = event.get("hour")
            if isinstance(hour, int) and 0 <= hour < 24:
                day["hours"][hour] += _shared.token_total(event)
            _shared.add_record_source(snapshots, event["id"], event["day"], event, hour)
            snapshots[event["id"]][event["day"]]["_accounting_version"] = PARSER_VERSION
        for day_key, day in own.items():
            _shared.merge_day(days.setdefault(day_key, _shared.new_day()), day)
            sessions.setdefault(day_key, set()).add(entry["sid"])
            if isinstance(entry.get("proj"), str) and entry["proj"]:
                projects.setdefault(day_key, set()).add(entry["proj"])
            _shared.add_project_usage(project_usage, day_key, entry.get("proj"), _shared.token_total(day), day["cost"],
                                      {model: _shared.token_total(row) for model, row in day["models"].items()}, [entry["sid"]])
    for day_key, day in days.items():
        day["sessions"] = sorted(sessions[day_key])
        day["projects"] = sorted(projects.get(day_key, ()))
    buckets = {key: _shared.new_bucket() for key in RANGE_KEYS}
    for day_key, day in ledger.reconcile(TOOL, days, snapshots).items():
        for key in ranges.keys_for(day_key):
            _shared.merge_day(buckets[key], day)
    for day_key in days:
        for key in ranges.keys_for(day_key):
            buckets[key]["sessions"].update(sessions[day_key])
    return {"ranges": {key: _shared.token_range(bucket, book) for key, bucket in buckets.items()}, "days": days,
            "project_usage_days": project_usage}
