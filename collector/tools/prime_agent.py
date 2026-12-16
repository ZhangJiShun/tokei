"""Prime Agent 的用量：读会话 JSONL（pi-ai 系格式），按天、按模型汇总 token 和成本。

口径见 docs/collector-spec/prime_agent.md。消息解析与 Pi 相同（见 pi.py）；不同的是
会话可能在 sessions/ 和 session-artifacts/ 下各有一份副本，同一会话只取用量记录最多的那份，
再按记录 ID 全局去重。
"""

import os

from ..core import ledger, paths
from ..core.cache import ToolCache
from ..core.timeutil import RANGE_KEYS
from . import _shared, pi

TOOL = "prime_agent"
RULES_VERSION = 2

_MARKERS = ('"type"', '"usage"')
_EVENT_FIELDS = ("in", "out", "cr", "cw", "reason")


def session_dirs():
    explicit = os.environ.get("TOKEI_PRIME_AGENT_SESSION_DIR")
    if explicit:
        return paths.existing_dirs([explicit])
    agent = os.path.expanduser(os.environ.get("PRIME_AGENT_CODING_AGENT_DIR")
                               or os.path.join(paths.home(), ".prime", "agent"))
    sessions = (os.environ.get("PRIME_AGENT_SESSION_DIR", os.environ.get("PRIME_AGENT_CODING_AGENT_SESSION_DIR"))
                or os.path.join(agent, "sessions"))
    return paths.existing_dirs([sessions, os.path.join(agent, "session-artifacts")])


def read_session(path, book):
    """会话文件 → (会话 ID, [用量记录])。

    记录键是“当时的会话 ID:记录 ID”（记录 ID 依次取外层 id、message.id、responseId），都没有用行号。
    作答模型说不出来（unknown）时用最近一次 model_change 切换到的模型。
    """
    sid, current, events, project = os.path.basename(path), "", [], None
    for number, record in pi.json_lines(path, _MARKERS):
        kind = record.get("type")
        if kind == "session":
            sid = str(record.get("id") or sid)
            project = record.get("cwd") or project
            continue
        if kind == "model_change":
            current = pi.requested_model({"provider": record.get("provider"), "model": record.get("modelId")})
            continue
        found = pi.assistant_usage(record)
        if found is None:
            continue
        message, usage, when = found
        tokens = pi.usage_tokens(usage)
        model = pi.answering_model(message)
        if model == "unknown":
            model = current
        cost = pi.usage_cost(usage, model, book)
        if not sum(tokens) and cost <= 0:
            continue
        ident = record.get("id") or message.get("id") or message.get("responseId")
        events.append(dict(zip(_EVENT_FIELDS, tokens), key=f"{sid}:{ident if ident else number}",
                           date=when.date().isoformat(), hour=when.astimezone().hour, cost=cost, model=model))
    return sid, events, project


def _valid_event(event):
    return isinstance(event, dict) and isinstance(event.get("key"), str) and isinstance(event.get("date"), str) \
        and all(isinstance(event.get(field), (int, float)) for field in _EVENT_FIELDS + ("cost",))


def valid_entry(entry):
    """形状不对的缓存条目丢掉重新解析（汇总时会直接取这些字段）。"""
    return isinstance(entry.get("sig"), str) and isinstance(entry.get("events"), list) \
        and isinstance(entry.get("sid"), str) and all(_valid_event(event) for event in entry["events"])


def scan(book, ranges, cache_dir=None):
    files = pi.jsonl_files(session_dirs(), resolve=True)
    cache = ToolCache(TOOL, RULES_VERSION, cache_dir, valid_entry=valid_entry).load()
    fingerprint = _shared.price_fingerprint(book)
    entries = {}
    for path in files:
        try:
            st = os.stat(path)
        except OSError:
            continue
        signature = f"{st.st_mtime_ns}:{st.st_size}:{fingerprint}"
        entry = cache.files.get(path)
        if not entry or entry["sig"] != signature:
            try:
                sid, events, project = read_session(path, book)
            except OSError:   # 读不了的文件：本轮会话记成路径、没有用量；不写缓存，下轮重读
                entries[path] = {"sig": "", "sid": path, "events": [], "proj": None}
                continue
            entry = {"sig": signature, "sid": sid, "events": events, "proj": project}
            cache.put(path, entry)
        entries[path] = entry
    cache.keep_only(entries)
    cache.save()

    # 同一会话的多份副本只取记录最多的（一样多取路径排在前面的）
    chosen, chosen_path = {}, {}
    for path, entry in entries.items():
        sid = entry["sid"] or path
        if sid not in chosen or len(entry["events"]) > len(chosen[sid]["events"]):
            chosen[sid], chosen_path[sid] = entry, path

    days, day_sessions, day_projects, used, sources, project_usage = {}, {}, {}, set(), {}, {}
    for sid, entry in chosen.items():
        name = os.path.basename((entry.get("proj") or "").rstrip("/"))
        for event in entry["events"]:
            if event["key"] in used:
                continue
            used.add(event["key"])
            # 按项目用量：会话标识是文件路径；和天表一样按记录 ID 去重
            tokens = _shared.token_total(event)
            _shared.add_project_usage(project_usage, event["date"], entry.get("proj"), tokens, event["cost"],
                                      {event["model"]: tokens} if event.get("model") else None, [chosen_path[sid]])
            if not ranges.keys_for(event["date"]):
                continue
            _shared.add_record_source(sources, sid, event["date"], event, event.get("hour"))
            day = days.setdefault(event["date"], _shared.new_day())
            _shared.add_usage(day, *(event[field] for field in _EVENT_FIELDS), cost=event["cost"],
                              model=event["model"])
            if isinstance(event.get("hour"), int) and 0 <= event["hour"] < 24:
                day["hours"][event["hour"]] += _shared.token_total(event)
            day_sessions.setdefault(event["date"], set()).add(sid)
            if name:
                day_projects.setdefault(event["date"], set()).add(name)

    buckets = {key: _shared.new_bucket() for key in RANGE_KEYS}
    # 没有用量的会话也算进“全部”的会话数（与旧脚本一致）
    buckets["all"]["sessions"].update(chosen)
    # 会话与项目名随天入账本：日志被清理后，那天的会话数和“在干什么”仍答得出
    for day_key, day in days.items():
        day["sessions"] = sorted(day_sessions[day_key])
        day["projects"] = sorted(day_projects.get(day_key, set()))[:3]
    for day_key, day in ledger.reconcile(TOOL, days, sources).items():
        for key in ranges.keys_for(day_key):
            _shared.merge_day(buckets[key], day)
            buckets[key]["sessions"].update(day.get("sessions", []))
    return {"ranges": {key: _shared.token_range(bucket, book) for key, bucket in buckets.items()}, "days": days,
            "project_usage_days": project_usage}
