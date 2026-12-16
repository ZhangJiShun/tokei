"""GitHub Copilot CLI 的用量：只统计输出 token（含推理）和高级请求次数（premium requests）。

口径见 docs/collector-spec/copilot.md。输入、缓存的数字口径不明（会话结束汇总与逐次记录对不上），
只记不算；也不估成本。来源：
- ~/.copilot 下的 *.jsonl（主要是 session-state/<会话>/events.jsonl）：会话结束事件 session.shutdown
  的 modelMetrics 是整个会话的权威汇总；没有汇总的会话退回逐次用量记录；
- ~/.copilot 下的 *.db / *.sqlite：assistant_usage_events 表（有的版本写库），库里有的会话以库为准。
"""

import json
import math
import os
from datetime import datetime, timezone

from ..core import ledger, paths
from ..core.cache import ToolCache
from ..core.timeutil import RANGE_KEYS
from . import _shared

TOOL = "copilot"
LEDGER_VERSION = 7   # 逐日记录的口径版本，账本据此替换旧版本算错的天
RULES_VERSION = 3   # 3：逐日记录的项目带用量；2：带项目
_DB_SUFFIXES = (".db", ".sqlite")
_ALIASES = (("inputTokens", "input_tokens", "prompt_tokens", "input"),
            ("outputTokens", "output_tokens", "completion_tokens", "output"),
            ("cacheReadTokens", "cache_read_tokens", "cacheRead", "cached_tokens"),
            ("cacheWriteTokens", "cache_write_tokens", "cacheWrite"),
            ("reasoningTokens", "reasoning_tokens", "reasoning"))
_USAGE_KEYS = ("inputTokens", "input_tokens", "prompt_tokens", "outputTokens", "output_tokens",
               "completion_tokens", "output")
_REPORTED = ("_reported_in", "_reported_cr", "_reported_cw")


def roots():
    configured = [os.environ.get("TOKEI_COPILOT_DIR") or os.path.join(paths.home(), ".copilot")]
    for name in ("TOKEI_COPILOT_DIR", "TOKEI_COPILOT_CLI_DIR", "COPILOT_HOME", "GITHUB_COPILOT_HOME",
                 "TOKEI_COPILOT_HOME"):
        if os.environ.get(name):
            configured.append(os.environ[name])
    result, seen = [], set()
    for candidate in configured:
        root = os.path.realpath(os.path.expanduser(candidate))
        if os.path.normcase(root) not in seen:
            seen.add(os.path.normcase(root))
            result.append(root)
    return result


def log_files():
    found = {}
    for root in roots():
        if not os.path.isdir(root):
            continue
        for directory, _, names in os.walk(root):
            for name in names:
                if name.endswith(".jsonl") or name.endswith(_DB_SUFFIXES):
                    path = os.path.realpath(os.path.join(directory, name))
                    found[os.path.normcase(path)] = path
    return sorted(found.values())


# ---------------------------------------------------------------- 数字与时间

def moment(value):
    """ISO 字符串（没时区按 UTC）或秒 / 毫秒 / 微秒时间戳 → 本地时间。"""
    if isinstance(value, str) and value:
        try:
            text = value.strip()
            parsed = datetime.fromisoformat(text[:-1] + "+00:00" if text.endswith("Z") else text)
            return (parsed if parsed.tzinfo else parsed.replace(tzinfo=timezone.utc)).astimezone()
        except ValueError:
            return None
    try:
        epoch = float(value)
    except (TypeError, ValueError, OverflowError):
        return None
    if not math.isfinite(epoch):
        return None
    if epoch > 100_000_000_000_000:
        epoch /= 1_000_000
    elif epoch > 100_000_000_000:
        epoch /= 1000
    try:
        return datetime.fromtimestamp(epoch).astimezone()
    except (OSError, OverflowError, ValueError):
        return None


def split_output(output, reasoning):
    """Copilot 的 outputTokens 含推理：拆成可见输出和推理。"""
    output = _shared.count(output)
    reasoning = min(output, _shared.count(reasoning))
    return output - reasoning, reasoning


def _text(*values):
    return next((v for v in values if isinstance(v, str) and v), None)


def _project(record, data):
    for source in (record, data):
        for key in ("cwd", "project", "workspace", "gitRoot"):
            if isinstance(source.get(key), str) and source[key]:
                return source[key]
        context = source.get("context")
        if isinstance(context, dict):
            value = _text(context.get("cwd"), context.get("gitRoot"))
            if value:
                return value
    return None


# ---------------------------------------------------------------- 用量

def _new_usage():
    return dict(_shared.new_day(), _reported_in=0, _reported_cr=0, _reported_cw=0)


def _report(target, inp=0, cr=0, cw=0):
    """输入、缓存只记录原数，不进统计。"""
    for key, value in zip(_REPORTED, (inp, cr, cw)):
        target[key] = target.get(key, 0) + _shared.count(value)


def normalized_usage(usage, model):
    if not any(key in usage for key in ("inputTokens", "input_tokens", "prompt_tokens")) \
            and isinstance(usage.get("input"), dict):
        usage = usage["input"]   # 老格式把各项放在 input 里
    values = [_shared.count(next((usage[k] for k in aliases if k in usage), 0)) for aliases in _ALIASES]
    out, reason = split_output(values[1], values[4])
    result = _new_usage()
    _report(result, values[0], values[2], values[3])
    _shared.add_usage(result, out=out, reason=reason, model=model)
    return result


def _merge(target, usage):
    _shared.merge_day(target, usage)
    _report(target, *(usage.get(k) for k in _REPORTED))


def _has_output(usage):
    value = usage.get("outputTokens")
    if value is None or isinstance(value, bool):
        return False
    try:
        return int(value) >= 0
    except (TypeError, ValueError, OverflowError):
        return False


def add_record(days, day_key, event):
    day = days.setdefault(day_key, _new_usage())
    _merge(day, event["usage"])
    if event["session"] not in day.setdefault("sessions", []):
        day["sessions"].append(event["session"])
    if event.get("project"):
        _add_footprint(day, event["project"], _shared.token_total(event["usage"]), event["usage"]["models"],
                       event["session"])


def _add_footprint(day, project, tokens, models, session):
    """当天在这个项目里的用量：token（只有输出和推理）、模型、会话。"""
    bucket = day.setdefault("projects", {}).setdefault(
        project, {"tokens": 0, "cost": 0.0, "models": {}, "sessions": []})
    bucket["tokens"] += tokens
    for model, usage in models.items():
        bucket["models"][model] = bucket["models"].get(model, 0) + _shared.token_total(usage)
    if session and session not in bucket["sessions"]:
        bucket["sessions"].append(session)


# ---------------------------------------------------------------- 一个文件

def read_database(path):
    """→ (逐日, 第一个会话 ID)。读到一半出错就停在那里。"""
    days, sid, connection = {}, None, None
    try:
        connection = _shared.open_sqlite(path, timeout=5.0)
        rows = connection.execute(
            "SELECT e.session_id, e.model, e.input_tokens, e.output_tokens, e.cache_read_tokens, "
            "e.cache_write_tokens, e.reasoning_tokens, e.created_at, s.cwd FROM assistant_usage_events e "
            "LEFT JOIN sessions s ON s.id = e.session_id").fetchall()
        for session, model, inp, out, cr, cw, reason, created, cwd in rows:
            local = moment(created)
            if local is None:
                continue
            day = days.setdefault(local.date().isoformat(), _new_usage())
            visible, thinking = split_output(out, reason)
            _report(day, inp, cr, cw)
            _shared.add_usage(day, out=visible, reason=thinking, model=model)
            if isinstance(cwd, str) and cwd:
                _add_footprint(day, cwd, visible + thinking, {model: {"out": visible, "reason": thinking}} if model else {},
                               session if isinstance(session, str) else None)
            if isinstance(session, str) and session:
                if session not in day.setdefault("sessions", []):
                    day["sessions"].append(session)
                if sid is None:
                    sid = session
    except Exception:
        pass
    finally:
        if connection is not None:
            try:
                connection.close()
            except Exception:
                pass
    return days, sid


def _line_records(handle):
    """逐行 → (会话 ID, 项目, 会话开始时刻, [用量记录])。"""
    sid = project = start = None
    records = []
    for line in handle:
        try:
            record = json.loads(line)
        except ValueError:
            continue
        if not isinstance(record, dict):
            continue
        data = record.get("data")
        data = data if isinstance(data, dict) else {}
        row_sid = _text(record.get("sessionId"), record.get("session_id"), data.get("sessionId"),
                        data.get("session_id"))
        row_project = _project(record, data)
        sid = sid or row_sid
        project = project or row_project
        when = next((t for source in (record, data) for key in ("timestamp", "startTime", "createdAt", "created_at")
                     if (t := moment(source.get(key))) is not None), None)
        identity = _text(record.get("id"), record.get("eventId"), record.get("requestId"),
                         record.get("request_id"), data.get("eventId"), data.get("requestId"), data.get("request_id"))
        kind = record.get("type")
        if kind == "session.start":
            if start is None:
                start = moment(data.get("startTime")) or when
            continue
        if kind == "session.shutdown":
            usage, authoritative = _new_usage(), False
            metrics = data.get("modelMetrics")
            for model, info in (metrics.items() if isinstance(metrics, dict) else ()):
                detail = info.get("usage") if isinstance(info, dict) else None
                if isinstance(detail, dict) and _has_output(detail):
                    authoritative = True
                    _merge(usage, normalized_usage(detail, model))
            try:
                premium = float(data.get("totalPremiumRequests", 0))
                if math.isfinite(premium) and premium >= 0:
                    usage["credits"] = premium
            except (TypeError, ValueError, OverflowError):
                pass
            if authoritative or usage["credits"] > 0:
                records.append({"id": identity, "kind": "shutdown" if authoritative else "premium",
                                "timestamp": when.isoformat() if when is not None else None, "day": None,
                                "session_start": data.get("sessionStartTime"), "session": row_sid,
                                "project": row_project, "usage": usage})
            continue
        # 其他带用量的记录：usage 在顶层或 data 里，或者 token 字段直接写在记录上
        usage = record.get("usage")
        if not isinstance(usage, dict):
            usage = data.get("usage")
        if not isinstance(usage, dict):
            usage = next((s for s in (record, data) if any(k in s for k in _USAGE_KEYS)), None)
        if not isinstance(usage, dict) or when is None:
            continue
        model = _text(record.get("model"), record.get("modelId"), record.get("model_id"), data.get("model"),
                      data.get("modelId"), data.get("model_id"))
        records.append({"id": identity, "kind": "fallback",
                        "timestamp": when.astimezone(timezone.utc).isoformat(), "day": when.date().isoformat(),
                        "session": row_sid, "project": row_project, "usage": normalized_usage(usage, model)})
    return sid, project, start, records


def read_events(path):
    """一个 .jsonl → (逐日, 会话 ID)。逐日里附 _events：每条记录的标识和用量，供跨文件去重。"""
    try:
        with open(path, "r", encoding="utf-8", errors="ignore") as handle:
            sid, project, start, records = _line_records(handle)
    except OSError:
        return {}, None
    sid = sid or (os.path.basename(os.path.dirname(path)) if os.path.basename(path) == "events.jsonl"
                  else os.path.splitext(os.path.basename(path))[0])
    if start is None:
        start = next((t for r in records if (t := moment(r.get("session_start"))) is not None), None)
    for record in records:
        record["session"] = record["session"] or sid
        record["project"] = record["project"] or project   # 同一时刻、同样用量的两条记录，项目不同就不是镜像
        if record["day"] is None:
            # 会话汇总记在会话开始那天
            record["day"] = (start or datetime.now().astimezone()).date().isoformat()
        record.pop("session_start", None)
    # 有会话汇总的会话，只用汇总
    summarized = {r["session"] for r in records if r["kind"] == "shutdown"}
    days = {}
    for record in records:
        if record["session"] in summarized and record["kind"] != "shutdown":
            continue
        add_record(days, record["day"], record)
        days[record["day"]].setdefault("_events", []).append(record)
    return days, sid


# ---------------------------------------------------------------- 跨文件

def canonical_days(entries):
    """同一份记录可能出现在几个文件里（镜像、备份）：数据库里有的会话以库为准；
    日志里有 ID 的按 ID 去重；没 ID 有时间的，同一文件里的重复照算、跨文件的相同记录只算一次；
    既没 ID 也没时间的分不清，整体取记录最多的那个文件。"""
    canonical, sessions, covered = {}, {}, set()
    for path, entry in sorted(entries.items()):
        canonical[path] = {}
        if path.endswith(_DB_SUFFIXES):
            canonical[path] = entry["days"]
            for day in entry["days"].values():
                covered.update(s for s in day.get("sessions", []) if isinstance(s, str) and s.strip())
    for path, entry in sorted(entries.items()):
        if path.endswith(_DB_SUFFIXES):
            continue
        for day_key, day in entry["days"].items():
            for event in day.get("_events", []):
                event = dict(event)
                event.setdefault("session", entry.get("sid") or path)
                event.setdefault("day", day_key)
                if event["session"] not in covered:
                    sessions.setdefault(event["session"], []).append((path, event))

    for records in sessions.values():
        if any(e["kind"] == "shutdown" for _, e in records):
            records = [(p, e) for p, e in records if e["kind"] == "shutdown"]
        seen_ids, per_file, mirrored, untimed = set(), {}, {}, {}
        for path, event in records:
            if event.get("id"):
                key = (event["kind"], event["id"])
                if key in seen_ids:
                    continue
                seen_ids.add(key)
            elif event.get("timestamp"):
                key = json.dumps([event["kind"], event["timestamp"], event.get("project"), event["usage"]],
                                 sort_keys=True)
                occurrence = per_file.get((path, key), 0) + 1
                per_file[(path, key)] = occurrence
                if occurrence <= mirrored.get(key, 0):
                    continue
                mirrored[key] = occurrence
            else:
                untimed.setdefault(path, []).append(event)
                continue
            add_record(canonical[path], event["day"], event)
        if untimed:
            path, events = max(untimed.items(), key=lambda item: (
                len(item[1]), sum(_shared.token_total(e["usage"]) for e in item[1]), item[0]))
            for event in events:
                add_record(canonical[path], event["day"], event)
    return canonical


def valid_entry(entry):
    return isinstance(entry.get("sig"), str) and isinstance(entry.get("days"), dict)


def scan(book, ranges, cache_dir=None):
    cache = ToolCache(TOOL, RULES_VERSION, cache_dir, valid_entry=valid_entry).load()
    entries = {}
    for path in log_files():
        try:
            st = os.stat(path)
        except OSError:
            continue
        signature = f"{st.st_mtime_ns}:{st.st_size}"
        if path.endswith(_DB_SUFFIXES):
            try:
                wal = os.stat(path + "-wal")
                signature += f":{wal.st_mtime_ns}:{wal.st_size}"
            except OSError:
                signature += ":no-wal"
        entry = cache.files.get(path)
        if not entry or entry.get("sig") != signature:
            days, sid = read_database(path) if path.endswith(_DB_SUFFIXES) else read_events(path)
            entry = {"sig": signature, "days": days, "sid": sid or path}
            cache.put(path, entry)
        entries[path] = entry
    cache.keep_only(entries)
    cache.save()

    days, day_sessions, day_projects, project_usage = {}, {}, {}, {}
    for path, by_day in canonical_days(entries).items():
        for day_key, day in by_day.items():
            if not ranges.keys_for(day_key):
                continue
            for project, bucket in (day.get("projects") or {}).items():
                _shared.add_project_usage(project_usage, day_key, project, bucket.get("tokens", 0),
                                          bucket.get("cost", 0), bucket.get("models"), bucket.get("sessions") or ())
            _shared.merge_day(days.setdefault(day_key, _shared.new_day()), day)
            day_sessions.setdefault(day_key, set()).update(day.get("sessions") or [entries[path]["sid"]])
            day_projects.setdefault(day_key, set()).update(day.get("projects") or {})
    for day_key, day in days.items():
        # 口径升级：账本按版本号换掉之前重复计算的天
        day["_ledger_version"] = LEDGER_VERSION
        day["sessions"] = sorted(day_sessions.get(day_key, set()))
        day["projects"] = sorted(day_projects.get(day_key, set()))
    _upgrade_archived_days(days)
    buckets = {key: _shared.new_bucket() for key in RANGE_KEYS}
    for day_key, day in ledger.reconcile("copilot", days).items():
        for key in ranges.keys_for(day_key):
            _shared.merge_day(buckets[key], day)
            buckets[key]["sessions"].update(day.get("sessions") or day_sessions.get(day_key, set()))
    return {"ranges": {key: format_range(bucket, book) for key, bucket in buckets.items()}, "days": days,
            "project_usage_days": project_usage}


def _upgrade_archived_days(live):
    """账本里已经没有日志可对的老天：输入、缓存、成本不可信，一律清零（版本 5 以前连输出也按含推理的口径重拆）。"""
    active = ledger.active()
    if active is None:
        return
    for day_key, day in active.stored_days("copilot").items():
        if day_key in live or not isinstance(day, dict) or day.get("_ledger_version", 0) >= LEDGER_VERSION:
            continue
        legacy = day.get("_ledger_version", 0) < 5
        for value in [day, *day.get("models", {}).values()]:
            if legacy:
                value["out"], value["reason"] = split_output(value.get("out"), value.get("reason"))
            for key in ("in", "cr", "cw", "cost", "cost_cny"):
                value[key] = 0
        day["_ledger_version"] = LEDGER_VERSION
        active.mark_dirty([day_key])


def format_range(bucket, book):
    """只有输出和高级请求是可信的：输入、缓存、成本一律 0，并标明覆盖范围。"""
    return {"coverage": "output_only", "in": 0, "cr": 0, "cw": 0, "hit": 0, "cost": 0, "cost_cny": 0,
            "out": bucket["out"], "reason": bucket["reason"], "credits": bucket.get("credits", 0),
            "sessions": len(bucket["sessions"]), "models": _shared.unpriced_model_rows(bucket["models"], book)}
