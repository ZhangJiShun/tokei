"""Kimi Code CLI 的用量：读会话目录里的 wire.jsonl，按天汇总 token（不估成本）。

口径见 docs/collector-spec/kimicode.md。两代写法：
- 协议 1：会话根目录 wire.jsonl，StatusUpdate（子代理的包在 SubagentEvent 里）带 token_usage；
- 协议 1.5：每个代理一个 agents/<代理>/wire.jsonl，usage.record 带 usage 和模型名。
过渡版本两种并存时，根 wire 里与代理 wire 相同的记录只算一次。不读 server/events 等镜像目录。
"""

import glob
import hashlib
import json
import math
import os
from datetime import datetime

from ..core import ledger, paths
from ..core.cache import ToolCache
from ..core.timeutil import RANGE_KEYS, parse_timestamp
from . import _shared, pi

TOOL = "kimicode"
COST_VERSION = 6   # 账本按它判断新记录能否替换旧记录
RULES_VERSION = 2   # 逐日记录带小时分布


def roots():
    configured = (os.environ.get("TOKEI_KIMI_DIR") or os.environ.get("KIMI_CODE_HOME")
                  or os.environ.get("KIMI_SHARE_DIR"))
    candidates = [configured] if configured else [os.path.join(paths.home(), ".kimi-code"),
                                                  os.path.join(paths.home(), ".kimi")]
    result, seen = [], set()
    for candidate in candidates:
        root = os.path.abspath(os.path.expanduser(candidate))
        key = os.path.normcase(os.path.realpath(root))
        if key not in seen:
            seen.add(key)
            result.append(root)
    return result


def wire_groups():
    """每个会话一组：([代理 wire...], 根 wire 或 None)。"""
    groups = []
    for root in roots():
        for session_dir in glob.glob(os.path.join(root, "sessions", "*", "*")):
            if not os.path.isdir(session_dir):
                continue
            agents = sorted(os.path.abspath(p) for p in glob.glob(os.path.join(session_dir, "agents", "*", "wire.jsonl")))
            main = os.path.join(session_dir, "wire.jsonl")
            main = os.path.abspath(main) if os.path.isfile(main) else None
            if agents or main:
                groups.append((agents, main))
    return groups


def session_of(path):
    """wire 属于哪个会话：协议 1.5 取会话目录 state.json 的 id（没有就用目录名），协议 1 用目录名。"""
    agent_dir = os.path.dirname(path)
    if os.path.basename(os.path.dirname(agent_dir)) == "agents":
        session_dir = os.path.dirname(os.path.dirname(agent_dir))
        state = _shared.read_json(os.path.join(session_dir, "state.json"), {})
        state = state if isinstance(state, dict) else {}
        return str(state.get("id") or os.path.basename(session_dir))
    return os.path.basename(agent_dir)


def project_map():
    """老协议的会话目录名是工作目录路径的 md5（可带运行环境前缀）：从各数据根的 kimi.json 反查路径。"""
    result = {}
    for root in roots():
        metadata = _shared.read_json(os.path.join(root, "kimi.json"), {})
        for item in metadata.get("work_dirs", []) if isinstance(metadata, dict) else []:
            project = item.get("path") if isinstance(item, dict) else None
            if not isinstance(project, str) or not project:
                continue
            digest = hashlib.md5(project.encode("utf-8")).hexdigest()
            result[digest] = project
            kaos = item.get("kaos")
            if isinstance(kaos, str) and kaos:
                result[f"{kaos}_{digest}"] = project
    return result


def project_of(path, legacy):
    """wire 所属会话的工作目录：协议 1.5 取会话目录 state.json 的 cwd，协议 1 用目录名反查。"""
    agent_dir = os.path.dirname(path)
    if os.path.basename(os.path.dirname(agent_dir)) == "agents":
        state = _shared.read_json(os.path.join(os.path.dirname(os.path.dirname(agent_dir)), "state.json"), {})
        project = state.get("cwd") if isinstance(state, dict) else None
        return project if isinstance(project, str) and project else None
    return legacy.get(os.path.basename(os.path.dirname(agent_dir)))


def _token(value):
    try:
        return max(int(value or 0), 0)
    except (TypeError, ValueError, OverflowError):
        return 0


def _moment(record, key):
    """秒或毫秒时间戳，或 ISO 字符串 → 本地时间。"""
    value = record.get(key)
    try:
        epoch = float(value)
        if not math.isfinite(epoch):
            return None
        if epoch > 100_000_000_000:
            epoch /= 1000
        return datetime.fromtimestamp(epoch).astimezone()
    except (TypeError, ValueError, OverflowError, OSError):
        parsed = parse_timestamp(value) if isinstance(value, str) else None
        return parsed.astimezone() if parsed is not None else None


def _status_updates(message, scope="main"):
    """消息 → (所属代理, StatusUpdate 内容)；子代理事件递归展开，代理名接在路径后面。"""
    if not isinstance(message, dict) or not isinstance(message.get("payload"), dict):
        return
    payload = message["payload"]
    if message.get("type") == "SubagentEvent":
        agent = payload.get("agent_id") or payload.get("parent_tool_call_id") or payload.get("task_tool_call_id")
        yield from _status_updates(payload.get("event"), f"{scope}/{agent}" if isinstance(agent, str) and agent else scope)
    elif message.get("type") == "StatusUpdate":
        yield scope, payload


def read_wire(path, exclude=None, seen=None):
    """一个 wire → 逐日用量。

    exclude：记录键 → 次数，命中就跳过并减一（根 wire 扣掉代理 wire 里已有的记录）；
    seen：传进来就把本文件每条记录的键计进去。协议 1.5 的记录没有 ID，按时刻 + 模型 + 四个数定身份；
    协议 1 有消息 ID 就用它。
    """
    days, seen_messages = {}, set()
    track = exclude is not None or seen is not None

    def counted(key):
        if exclude and exclude.get(key, 0) > 0:
            exclude[key] -= 1
            return False
        if seen is not None:
            seen[key] = seen.get(key, 0) + 1
        return True

    def add(when, inp, out, cr, cw, model=None):
        day = days.setdefault(when.date().isoformat(), _shared.new_day())
        _shared.add_usage(day, inp, out, cr, cw, model=model)
        day["hours"][when.hour] += inp + out + cr + cw

    try:
        with open(path, "r", encoding="utf-8", errors="ignore") as handle:
            for line in handle:
                if '"usage.record"' not in line and '"StatusUpdate"' not in line and '"SubagentEvent"' not in line:
                    continue
                try:
                    record = json.loads(line)
                except ValueError:
                    continue
                if not isinstance(record, dict):
                    continue
                if record.get("type") == "usage.record":
                    usage, when = record.get("usage"), _moment(record, "time")
                    if not isinstance(usage, dict) or when is None:
                        continue
                    values = (_token(usage.get("inputOther")), _token(usage.get("output")),
                              _token(usage.get("inputCacheRead")), _token(usage.get("inputCacheCreation")))
                    if not sum(values):
                        continue
                    model = record.get("model")
                    model = model if isinstance(model, str) and model.strip() else None
                    if track and not counted(("u", round(when.timestamp() * 1000), model) + values):
                        continue
                    add(when, *values, model=model)
                    continue
                when = _moment(record, "timestamp")
                if when is None:
                    continue
                for scope, payload in _status_updates(record.get("message")):
                    usage = payload.get("token_usage")
                    if not isinstance(usage, dict):
                        continue
                    message_id = payload.get("message_id")
                    if isinstance(message_id, str) and message_id:
                        if f"{scope}:{message_id}" in seen_messages:
                            continue
                        seen_messages.add(f"{scope}:{message_id}")
                    else:
                        message_id = None
                    values = (_token(usage.get("input_other")), _token(usage.get("output")),
                              _token(usage.get("input_cache_read")), _token(usage.get("input_cache_creation")))
                    if not sum(values):
                        continue
                    key = ("m", scope, message_id) if message_id else \
                        ("t", round(when.timestamp() * 1000), scope) + values
                    if track and not counted(key):
                        continue
                    add(when, *values)
    except OSError:
        return {}
    return days


def _signature(path):
    try:
        st = os.stat(path)
        return f"{st.st_mtime_ns}:{st.st_size}"
    except OSError:
        return None


def valid_entry(entry):
    return isinstance(entry.get("sig"), str) and isinstance(entry.get("days"), dict) \
        and isinstance(entry.get("sid"), str)


def scan(book, ranges, cache_dir=None):
    groups = wire_groups()
    # 两种写法并存的会话：根 wire 要扣掉代理 wire 的记录，代理 wire 一变根 wire 就得重算
    mirrors = {main: tuple(agents) for agents, main in groups if main and agents}
    files = sorted({p for agents, main in groups for p in agents + ([main] if main else [])})
    cache = ToolCache(TOOL, RULES_VERSION, cache_dir, valid_entry=valid_entry).load()
    legacy_projects = project_map()
    entries = {}
    for path in files:
        signature = _signature(path)
        if signature is None:
            continue
        mirror_of = mirrors.get(path)
        if mirror_of:
            signature += ":" + "|".join(f"{p}:{_signature(p) or '-'}" for p in mirror_of)
        sid = session_of(path)
        entry = cache.files.get(path)
        if not entry or entry.get("sig") != signature:
            exclude = None
            if mirror_of:
                exclude = {}
                for agent in mirror_of:
                    read_wire(agent, seen=exclude)
            entry = {"sig": signature, "days": read_wire(path, exclude=exclude), "sid": sid}
            cache.put(path, entry)
        if entry.get("sid") != sid:
            entry = dict(entry, sid=sid)
            cache.put(path, entry)
        # 工作目录可能在日志不变时改变（kimi.json、state.json），不进缓存签名，每轮重新取
        entry = dict(entry, proj=project_of(path, legacy_projects))
        entries[path] = entry
    cache.keep_only(entries)
    cache.save()

    days, sessions, projects = {}, {}, {}
    for path, entry in entries.items():
        for day_key, day in entry["days"].items():
            if not ranges.keys_for(day_key):
                continue
            _shared.merge_day(days.setdefault(day_key, _shared.new_day()), day)
            sessions.setdefault(day_key, set()).add(entry["sid"] or path)
            if entry.get("proj"):
                projects.setdefault(day_key, set()).add(entry["proj"])
    buckets = {key: _shared.new_bucket() for key in RANGE_KEYS}
    for day_key, day in days.items():
        day["sessions"] = sorted(sessions.get(day_key, set()))
        day["_cost_version"] = COST_VERSION
        day["projects"] = sorted(projects.get(day_key, set()))
    for day_key, day in ledger.reconcile("kimicode", days, _shared.file_sources(entries, "sid")).items():
        for key in ranges.keys_for(day_key):
            _shared.merge_day(buckets[key], day)
            buckets[key]["sessions"].update(day.get("sessions", []))
    return {"ranges": {key: _shared.token_range(bucket, book) for key, bucket in buckets.items()}, "days": days,
            "project_usage_days": pi.project_usage(entries, lambda path, entry: entry["sid"] or path, cost=False)}
