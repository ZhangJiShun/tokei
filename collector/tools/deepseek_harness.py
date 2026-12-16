"""DeepSeek Harness（dsh）的用量：读会话事件流，按天汇总 token 和成本。

口径见 docs/collector-spec/deepseek_harness.md。
- 优先读 Tokei App 解压好的副本目录（*.jsonl），没有这个目录才直接流式解压原始 *.jsonl.zstd；
- 同一步（turn, step）既有流里的 usage 块又有最终的 assistant/message，只认最终消息，
  中途断掉没有最终消息时才用 usage 块；跨文件同一会话的同一步只算最早那条；
- 官方直连（provider = deepseek-official）按调用时刻的人民币官方价计 cost_cny，其余按价格表计美元；
- 模型行的单价一律记 0（成本是逐次按时刻算的，汇总后没有单一单价可展示）。
只读，不清理解压目录（旧脚本扫描前会删掉目录里清单外的陈旧文件，这里不做）。
"""

import glob
import json
import os
from datetime import datetime

from ..core import ledger, paths, perf
from ..core.cache import ToolCache
from ..core.compressed import open_zstd
from ..core.deepseek_price import official_price
from ..core.models import display_name
from ..core.timeutil import RANGE_KEYS
from . import _shared

TOOL = "deepseek_harness"
RULES_VERSION = 2   # 调用带小时、会话带项目名
COST_VERSION = 7    # 账本里成本口径的版本
DEFAULT_MODEL = "deepseek-v4-pro"
DEFAULT_PROVIDER = "deepseek-official"
OFFICIAL_PROVIDER = "deepseek-official"
# 只有这些事件类型和用量有关；先按字样筛掉无关行，省得每行都解析 JSON
_WANTED = ('"session"', '"request/header"', '"step/start"', '"llm/retry-started"',
           '"assistant/chunk"', '"assistant/message"')
# 模型名是占位值时说不出是哪个模型
_PLACEHOLDER_MODELS = {"auto", "default", "unknown", "none"}


def decompressed_dir():
    return paths.expand(os.environ.get("TOKEI_DSH_DECOMPRESSED_DIR")
                        or os.path.join(paths.home(), ".tokei", "cache", "dsh-sessions"))


def raw_dir():
    return paths.expand(os.environ.get("TOKEI_DSH_DIR") or os.path.join(paths.home(), ".dsh", "sessions"))


def session_files():
    """解压目录存在就只读它（*.jsonl），否则读原始目录（*.jsonl.zstd）；都没有返回空。"""
    for root, suffix in ((decompressed_dir(), "*.jsonl"), (raw_dir(), "*.jsonl.zstd")):
        if os.path.isdir(root):
            return sorted(glob.glob(os.path.join(root, "**", suffix), recursive=True))
    return []


def _text_lines(path):
    """逐行读成文本；.zstd 边解压边读。坏的压缩文件读到半途会抛 OSError。"""
    if path.endswith(".zstd"):
        with open_zstd(path) as stream:
            for raw in stream:
                yield raw.decode("utf-8", "ignore")
    else:
        with open(path, "r", encoding="utf-8", errors="ignore") as handle:
            yield from handle


def _as_int(value):
    try:
        return int(value)
    except (TypeError, ValueError, OverflowError):
        return None


def _tokens(usage, key):
    return max(_as_int(usage.get(key, 0) or 0) or 0, 0)


def _names_model(name):
    name = (name or "").strip()
    if not name or name.startswith("group/"):
        return False
    return name.rsplit("/", 1)[-1].lower() not in _PLACEHOLDER_MODELS


def _served_model(source):
    """经网关选路由组时 source.model 是请求的分组名；真正作答的模型记在 replayState.response 里。"""
    replay = source.get("replayState") or source.get("replay_state")
    response = replay.get("response") if isinstance(replay, dict) else None
    if not isinstance(response, dict):
        return None
    served = response.get("responseModel") or response.get("response_model")
    if isinstance(served, str) and _names_model(served.strip()):
        return served.strip()
    return None


def _call_cost(model, provider, when, inp, raw_out, cr, cw, book):
    """一次调用的 (美元, 人民币)。官方直连按时刻取官方人民币价；其余查价格表，查不到记 0。"""
    price = official_price(model, when, book) if provider == OFFICIAL_PROVIDER else None
    official = price is not None
    if price is None:
        price_id = book.pricing_id(model)
        price = book.price(price_id) if price_id else None
    if not price:
        return 0.0, 0.0
    cost = (inp / 1e6 * price["in"] + raw_out / 1e6 * price["out"]
            + cr / 1e6 * price["cache_read"] + cw / 1e6 * price["cache_write"])
    return (0.0, cost) if official else (cost, 0.0)


def _call(event, model, provider, book):
    """assistant/message（优先级 2）或 usage 块（优先级 1）→ 一次调用；不是用量事件返回 None。"""
    data = event.get("data") or {}
    if not isinstance(data, dict):
        return None
    if event.get("type") == "assistant/message":
        usage, priority = data.get("usage"), 2
        message = data.get("message") or {}
        source = (message.get("source") or {}) if isinstance(message, dict) else {}
        if isinstance(source, dict):
            model = source.get("model") or model
            provider = source.get("provider") or provider
            model = _served_model(source) or model
    elif event.get("type") == "assistant/chunk":
        chunk = data.get("chunk") or {}
        if not isinstance(chunk, dict) or chunk.get("type") != "usage":
            return None
        usage, priority = chunk.get("usage"), 1
    else:
        return None
    if not isinstance(usage, dict):
        return None
    ts = _as_int(event.get("time"))
    turn, step = _as_int(data.get("turn")), _as_int(data.get("step"))
    if ts is None or turn is None or step is None:
        return None
    try:
        when = datetime.fromtimestamp(ts / 1000).astimezone()
    except (ValueError, OSError, OverflowError):
        return None
    inp, raw_out = _tokens(usage, "inputTokens"), _tokens(usage, "outputTokens")
    cr, cw = _tokens(usage, "cacheReadTokens"), _tokens(usage, "cacheWriteTokens")
    if inp + raw_out + cr + cw <= 0:
        return None
    reason = min(_tokens(usage, "reasoningTokens"), raw_out)   # 推理含在输出里，拆出来
    model, provider = str(model or DEFAULT_MODEL), str(provider or "")
    cost, cost_cny = _call_cost(model, provider, when, inp, raw_out, cr, cw, book)
    return {"date": when.date().isoformat(), "hour": when.hour, "ts": ts, "turn": turn, "step": step, "priority": priority,
            "model": model, "in": inp, "out": raw_out - reason, "cr": cr, "cw": cw, "reason": reason,
            "cost": cost, "cost_cny": cost_cny}


def _note_timing(timing, event):
    """记每步的请求开始、第一个内容块、流结束（毫秒）；重试从重试那一刻重新计。"""
    data = event.get("data") or {}
    moment = event.get("time")
    if not isinstance(data, dict) or not isinstance(moment, (int, float)):
        return
    kind = event.get("type")
    if kind == "assistant/chunk":
        chunk = data.get("chunk")
        kind = chunk.get("type") if isinstance(chunk, dict) else None
        if kind not in ("block-start", "finish"):
            return
    step = timing.setdefault((data.get("turn"), data.get("step")), {})
    if kind == "block-start":
        step.setdefault("first", moment)
    elif kind == "finish":
        step["end"] = moment
    else:   # step/start、llm/retry-started
        step.clear()
        step["start"] = moment


def _speed(call, step):
    """(生成秒数, 首字秒数)：有首块就从首块算到流结束，否则从请求开始算；没有可信时间返回 None。"""
    start, first = step.get("start"), step.get("first")
    end = step.get("end") or call["ts"]
    if start is not None and first is not None and start <= first <= end:
        return (end - first) / 1000, (first - start) / 1000
    if start is not None and start < end:
        return (end - start) / 1000, None
    return None


def read_session(path, book):
    """一个会话文件 → (会话 ID, [调用])，调用按时刻排序、每步一条。读不了返回 None。"""
    name = os.path.basename(path)
    if name.endswith(".zstd"):
        name = name[:-len(".zstd")]
    session = os.path.splitext(name)[0]
    model, provider = DEFAULT_MODEL, DEFAULT_PROVIDER
    calls, timing, project = {}, {}, ""
    try:
        for line in _text_lines(path):
            if '"type"' not in line or not any(word in line for word in _WANTED):
                continue
            try:
                event = json.loads(line)
            except ValueError:
                continue
            if not isinstance(event, dict):
                continue
            kind = event.get("type")
            if kind in ("step/start", "llm/retry-started", "assistant/chunk"):
                _note_timing(timing, event)
            if kind == "session":
                session = str(event.get("id") or session)
                project = event.get("cwd") or project
            elif kind == "request/header":
                data = event.get("data") or {}
                header = (data.get("header") or {}) if isinstance(data, dict) else {}
                config = (header.get("config") or {}) if isinstance(header, dict) else {}
                if isinstance(config, dict):
                    model = config.get("model") or model
                    provider = config.get("provider") or provider
            elif kind in ("assistant/message", "assistant/chunk"):
                call = _call(event, model, provider, book)
                if call is None:
                    continue
                key = (call["turn"], call["step"])
                if key not in calls or call["priority"] >= calls[key]["priority"]:
                    calls[key] = call
    except OSError:
        return None
    for key, call in calls.items():
        speed = _speed(call, timing.get(key) or {})
        if speed:
            call["gen"], call["ttft"] = speed
    return session, sorted(calls.values(), key=lambda call: call["ts"]), str(project)


def _valid_call(call):
    numbers = ("ts", "in", "out", "cr", "cw", "reason", "cost", "cost_cny", "priority")
    return isinstance(call, dict) and isinstance(call.get("date"), str) and isinstance(call.get("model"), str) \
        and all(isinstance(call.get(key), (int, float)) and not isinstance(call.get(key), bool) for key in numbers) \
        and "turn" in call and "step" in call


def valid_entry(entry):
    """形状不对的缓存条目丢掉重新解析（去重和汇总时会直接取这些字段）。"""
    return isinstance(entry.get("sig"), str) and isinstance(entry.get("sid"), str) \
        and isinstance(entry.get("proj"), str) \
        and isinstance(entry.get("calls"), list) and all(_valid_call(call) for call in entry["calls"])


def unique_calls(entries):
    """跨文件去重：同一会话同一步只认最早的一条（同一时刻按文件路径先后）。→ (文件, 缓存条目, 调用)"""
    ordered = sorted(((call["ts"], path, entry, call)
                      for path, entry in entries.items() for call in entry["calls"]),
                     key=lambda item: (item[0], item[1]))
    seen = set()
    for _, path, entry, call in ordered:
        key = (entry["sid"] or path, call["turn"], call["step"])
        if key not in seen:
            seen.add(key)
            yield path, entry, call


def finish_range(result, book):
    """成本是逐次算好的：模型行保留原成本、单价记 0（单价借自别的模型时仍注明参照），合计取模型行之和。"""
    total = 0.0
    for row in result["models"]:
        model_id = row.get("model_id")
        price_id = book.pricing_id(model_id) if isinstance(model_id, str) else None
        if not price_id:
            price_id = book.pricing_id(row.get("name", ""))
        identity = model_id if isinstance(model_id, str) else book.identity(row.get("name", ""))
        row["pref"] = display_name(price_id) if price_id and book.identity(price_id) != identity else None
        row["pin"] = row["pout"] = row["pcr"] = 0
        total += float(row.get("cost", 0) or 0)
    result["cost"] = round(total, 6)
    return result


def scan(book, ranges, cache_dir=None):
    fingerprint = _shared.price_fingerprint(book)
    cache = ToolCache(TOOL, RULES_VERSION, cache_dir, valid_entry=valid_entry).load()
    entries = {}
    for path in session_files():
        try:
            st = os.stat(path)
        except OSError:
            continue
        signature = f"{st.st_mtime_ns}:{st.st_size}:{fingerprint}"
        entry = cache.files.get(path)
        if not entry or entry.get("sig") != signature:
            parsed = read_session(path, book)
            if parsed is None:   # 这次读不了（比如正在写的压缩流）：沿用上次读好的结果，下次再试
                if entry:
                    entries[path] = entry
                continue
            entry = {"sig": signature, "sid": parsed[0], "calls": parsed[1], "proj": parsed[2]}
            cache.put(path, entry)
        entries[path] = entry
    cache.keep_only(entries)
    cache.save()

    days, sessions, snapshots, day_projects, project_usage = {}, {}, {}, {}, {}
    for path, entry, call in unique_calls(entries):
        session = entry["sid"]
        identity = str(session or path)
        _shared.add_record_source(snapshots, identity, call["date"], call, call["hour"])
        day = days.setdefault(call["date"], _shared.new_day())
        _shared.add_usage(day, call["in"], call["out"], call["cr"], call["cw"], call["reason"], call["cost"],
                          model=call["model"], cost_cny=call["cost_cny"])
        amount = _shared.token_total(call)
        day["hours"][call["hour"]] += amount
        _shared.add_project_usage(project_usage, call["date"], entry.get("proj") or "", amount, call["cost"],
                                  {call["model"]: amount}, [session or path], cost_cny=call["cost_cny"])
        if call.get("gen"):
            for target in (day, snapshots[identity][call["date"]]):
                perf.add_sample(target.setdefault("perf", {}), call["model"], call["out"] + call["reason"],
                                call["gen"], call.get("ttft"))
        sessions.setdefault(call["date"], set()).add(str(session or "unknown"))
        name = os.path.basename((entry.get("proj") or "").rstrip("/"))
        if name:
            day_projects.setdefault(call["date"], set()).add(name)
    for day_key, names in day_projects.items():
        days[day_key]["projects"] = sorted(names)[:3]
    for day in days.values():
        day["_cost_version"] = COST_VERSION
    for snap in snapshots.values():
        for day in snap.values():
            day["_cost_version"] = COST_VERSION
    buckets = {key: _shared.new_bucket() for key in RANGE_KEYS}
    for day_key in days:
        for key in ranges.keys_for(day_key):
            buckets[key]["sessions"].update(sessions[day_key])
    for day_key, day in ledger.reconcile(TOOL, days, snapshots).items():
        for key in ranges.keys_for(day_key):
            _shared.merge_day(buckets[key], day)
    return {"ranges": {key: finish_range(_shared.token_range(bucket, book), book)
                       for key, bucket in buckets.items()},
            "days": days, "project_usage_days": project_usage}
