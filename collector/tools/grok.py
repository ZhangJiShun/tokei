"""Grok Build 的用量：会话指标（轮数、工具调用、上下文、延迟）加逐次推理的 token 和成本。

口径见 docs/collector-spec/grok.md。三路来源：
1. 会话目录 sessions/<项目>/<会话>/summary.json 等：每个会话一组运行指标，按会话最后更新日计；
2. 统一日志 logs/unified.jsonl：逐次推理的 token（较老版本），以及逐轮的阶段计时；
3. 会话目录里的 usage.json：逐轮的 token 和成本（较新版本），与第 2 路按时间对齐，
   同一轮两边都有时保留第 2 路的逐次明细。
"""

import hashlib
import json
import os
from bisect import bisect_left, bisect_right
from urllib.parse import unquote

from ..core import ledger, paths, perf
from ..core.cache import ToolCache
from ..core.timeutil import RANGE_KEYS, parse_timestamp
from . import _shared
from .codex import _complete_offset, _guard

TOOL = "grok"
RULES_VERSION = 1
LOG_KEY = "\0log"   # 缓存里统一日志那一条的键（不会和文件路径重名）

_TOKEN_KEYS = ("prompt_tokens", "cached_prompt_tokens", "completion_tokens", "reasoning_tokens")
_SAVED_KEYS = ("inputTokens", "outputTokens", "cachedReadTokens", "cacheCreationTokens",
               "reasoningTokens", "modelCalls")
_GENERATING = {"thinking", "responding"}
_CLOCK_TOLERANCE = 0.2      # 阶段时长与相邻时间戳之差的容忍（秒）
_TURN_MATCH_SECONDS = 2     # 一轮结束时刻与计时记录完成时刻的容忍（秒）
_TICKS_PER_USD = 10_000_000_000
_METRICS = ("turns", "tools", "duration", "ctx_used", "ctx_window", "errors", "cancellations",
            "ttft_sum", "response_sum", "latency_count")


def grok_home():
    return os.path.abspath(os.path.expanduser(os.environ.get("GROK_HOME", os.path.join(paths.home(), ".grok"))))


def _glob_sorted(*parts):
    import glob
    return sorted(glob.glob(os.path.join(*parts)))


def _int(value):
    try:
        return int(value or 0)
    except (TypeError, ValueError, OverflowError):
        return 0


def _read_lines(path):
    try:
        with open(path, "r", encoding="utf-8", errors="ignore") as handle:
            for line in handle:
                yield line
    except OSError:
        return


# ---------------------------------------------------------------- 1. 会话指标

def load_session(summary_path):
    """一个会话目录 → 指标条目；summary.json 读不了或没有时间返回 None。"""
    summary = _shared.read_json(summary_path)
    if not isinstance(summary, dict):
        return None
    stamp = parse_timestamp(summary.get("updated_at") or summary.get("created_at") or "") \
        if isinstance(summary.get("updated_at") or summary.get("created_at") or "", str) else None
    if stamp is None:
        return None
    local = stamp.astimezone()
    folder = os.path.dirname(summary_path)
    signals = _shared.read_json(os.path.join(folder, "signals.json"), {})
    if not isinstance(signals, dict):
        signals = {}

    peak = 0   # 上下文快照的最大值，signals 没写上下文时用
    for line in _read_lines(os.path.join(folder, "updates.jsonl")):
        if "totalTokens" not in line:
            continue
        try:
            update = json.loads(line)
            total = update["params"]["_meta"]["totalTokens"]
        except (ValueError, KeyError, TypeError):
            continue
        if isinstance(total, (int, float)) and not isinstance(total, bool) and total > peak:
            peak = int(total)

    turns = tools = tool_ms = tool_errors = turn_errors = cancelled = 0
    for line in _read_lines(os.path.join(folder, "events.jsonl")):
        try:
            event = json.loads(line)
        except ValueError:
            continue
        if not isinstance(event, dict):
            continue
        kind = event.get("type")
        if kind == "turn_started":
            turns += 1
        elif kind == "tool_completed":
            tools += 1
            tool_ms += _int(event.get("duration_ms"))
            if event.get("outcome") not in (None, "success"):
                tool_errors += 1
        elif kind == "turn_ended":
            if event.get("outcome") == "cancelled":
                cancelled += 1
            elif event.get("outcome") == "error":
                turn_errors += 1

    turn_count = _int(signals.get("turnCount") or turns)
    ctx_used = _int(signals.get("contextTokensUsed") or peak)
    samples = _int(signals.get("latencySampleCount") or turn_count)
    group = os.path.dirname(folder)
    project = unquote(os.path.basename(group))
    try:
        with open(os.path.join(group, ".cwd"), "r", encoding="utf-8", errors="ignore") as handle:
            project = handle.read().strip() or project
    except OSError:
        pass
    info = summary.get("info")
    return {"day": local.date().isoformat(),
            "sid": (info.get("id") if isinstance(info, dict) else None) or summary_path,
            "model": summary.get("current_model_id") or "unknown",
            "project": project if os.path.isabs(project) else "",
            "turns": turn_count,
            "tools": _int(signals.get("toolCallCount") or tools),
            "duration": _int(signals.get("sessionDurationSeconds")),
            "ctx_used": ctx_used,
            "ctx_window": _int(signals.get("contextWindowTokens")),
            "errors": max(_int(signals.get("errorCount")) + _int(signals.get("toolFailureCount")),
                          turn_errors, tool_errors),
            "cancellations": max(_int(signals.get("cancellationCount")), cancelled),
            "ttft_sum": _int(signals.get("avgTimeToFirstTokenMs")) * samples,
            "response_sum": _int(signals.get("avgResponseTimeMs")) * samples,
            "latency_count": samples}


def _session_files(folder):
    return [os.path.join(folder, name) for name in ("summary.json", "signals.json", "updates.jsonl", "events.jsonl")]


# ---------------------------------------------------------------- 2. 统一日志

def inference_record(obj):
    """shell.turn.inference_done 且带 token 的一行 → 一次推理；否则 None。"""
    if obj.get("msg") != "shell.turn.inference_done":
        return None
    ctx = obj.get("ctx")
    if not isinstance(ctx, dict) or not any(key in ctx for key in _TOKEN_KEYS):
        return None
    sid, ts = str(obj.get("sid") or ""), str(obj.get("ts") or "")
    if not sid or parse_timestamp(ts) is None:
        return None
    try:
        prompt, cached, completion, reasoning = (max(int(ctx.get(key) or 0), 0) for key in _TOKEN_KEYS)
        loop, attempts = int(ctx.get("loop_index") or 0), int(ctx.get("attempts") or 0)
    except (TypeError, ValueError, OverflowError):
        return None
    cached, reasoning = min(cached, prompt), min(reasoning, completion)
    record = {"id": f"{sid}:{ts}:{loop}:{attempts}:{prompt}:{cached}:{completion}:{reasoning}",
              "ts": ts, "sid": sid, "in": prompt - cached, "cr": cached,
              "out": completion - reasoning, "reason": reasoning}
    # 发出请求到结束的总耗时；日志自带的 ttft_ms 和客户端收到首段的时刻对不上，不拆首字
    elapsed = ctx.get("model_elapsed_ms")
    if isinstance(elapsed, (int, float)) and not isinstance(elapsed, bool) and elapsed > 0:
        record["gen"] = round(elapsed / 1000, 3)
    return record


def _turn_timing(phases, finished, elapsed_ms):
    """一轮的阶段切换 → 生成秒数和模型调用次数；切换记录对不上（缺行、时钟跳变）返回 None。"""
    start = finished - elapsed_ms / 1000
    last_time, last_phase = start, "waiting_model"
    seconds, calls = 0.0, 0
    for stamp, before, after, duration in phases:
        if stamp < start:
            continue
        gap = stamp - last_time
        if gap < 0 or abs(gap - duration) > _CLOCK_TOLERANCE:
            return None
        if (before in _GENERATING or last_phase in _GENERATING) and before != last_phase:
            return None
        if before in _GENERATING:
            seconds += duration
        if before == "waiting_model" and after in _GENERATING:
            calls += 1
        last_time, last_phase = stamp, after
    if calls and last_time <= finished:
        return {"start": start, "last": last_time, "phase": last_phase, "time": finished,
                "seconds": round(seconds, 3), "calls": calls}
    return None


def _collect_timing(obj, pending, timings):
    msg = obj.get("msg")
    if msg not in ("turn.phase_transition", "turn.complete"):
        return
    sid, pid, ctx = obj.get("sid"), obj.get("pid"), obj.get("ctx")
    stamp = parse_timestamp(obj.get("ts")) if isinstance(obj.get("ts"), str) else None
    if not isinstance(sid, str) or not sid or type(pid) is not int or not isinstance(ctx, dict) or not stamp:
        return
    stream = f"{sid}:{pid}"
    if msg == "turn.phase_transition":
        before, after = ctx.get("from"), ctx.get("to")
        duration = _shared.number(ctx.get("phase_elapsed_ms"))
        if not isinstance(before, str) or not isinstance(after, str) or duration is None or duration < 0:
            return
        phase = [stamp.timestamp(), before, after, duration / 1000]
        phases = pending.setdefault(stream, [])
        if not phases or list(phases[-1]) != phase:
            phases.append(phase)
        return
    phases = pending.pop(stream, [])
    elapsed = _shared.number(ctx.get("elapsed_ms"))
    if not phases or ctx.get("ok") is not True or elapsed is None or not 0 < elapsed <= perf.MAX_SECONDS * 1000:
        return
    if ctx.get("was_cancelling") or ctx.get("send_now_cancel") or ctx.get("removed_from_queue"):
        return
    timing = _turn_timing(phases, stamp.timestamp(), elapsed)
    if timing:
        timings.append(dict(timing, sid=sid, pid=pid))


def read_log(path, previous):
    """统一日志 → 缓存条目 {file, end, guard, records, timings, pending}；能续读就从上次的位置接着读。

    日志换了文件（轮转）时，已经算好的完整计时保留下来——它们对应的轮次可能还在 usage.json 里。
    """
    previous = previous if isinstance(previous, dict) else {}
    kept_timings = list(previous.get("timings") or [])
    try:
        st = os.stat(path)
    except OSError:
        return {"timings": kept_timings} if kept_timings else None
    identity = f"{st.st_dev}:{st.st_ino}"
    signature = f"{st.st_mtime_ns}:{st.st_size}"
    try:
        with open(path, "rb") as handle:
            end = _complete_offset(handle, st.st_size)
            resume = (previous.get("file") == identity and isinstance(previous.get("end"), int)
                      and (previous["end"] < end
                           or (previous["end"] == end and previous.get("sig") == signature))   # 同长度但改过时间：整份重读
                      and previous.get("guard") == _guard(handle, previous["end"]))
            records = list(previous.get("records") or []) if resume else []
            pending = {k: [list(p) for p in v] for k, v in (previous.get("pending") or {}).items()} if resume else {}
            timings = kept_timings
            seen = {record["id"] for record in records}
            offset = previous["end"] if resume else 0
            handle.seek(offset)
            while offset < end:
                raw = handle.readline()
                if not raw:
                    break
                offset += len(raw)
                try:
                    obj = json.loads(raw.decode("utf-8", errors="ignore"))
                except ValueError:
                    continue
                if not isinstance(obj, dict):
                    continue
                _collect_timing(obj, pending, timings)
                record = inference_record(obj)
                if record and record["id"] not in seen:
                    records.append(record)
                    seen.add(record["id"])
            guard = _guard(handle, end)
    except OSError:
        return {"timings": kept_timings} if kept_timings else None
    unique = {}
    for timing in timings:
        unique[(timing["sid"], timing["pid"], timing["time"])] = timing
    return {"file": identity, "sig": signature, "end": end, "guard": guard, "records": records,
            "timings": list(unique.values()),
            # 太久没收尾的轮次不会再有结果了
            "pending": {k: v for k, v in pending.items() if v and v[-1][0] >= _now() - perf.MAX_SECONDS}}


def _now():
    import time
    return time.time()


# ---------------------------------------------------------------- 3. usage.json

def _counters(value):
    result = []
    for key in _SAVED_KEYS:
        amount = _shared.integer(value.get(key))
        result.append(amount if amount is not None and amount >= 0 else 0)
    return tuple(result)


def load_saved_usage(path):
    """usage.json → {sid, project, turns: [{time, id, records}]}；不是这个格式返回 None。"""
    data = _shared.read_json(path, {})
    if not isinstance(data, dict):
        return None
    sid, raw_turns = data.get("sessionId"), data.get("turns")
    if not isinstance(sid, str) or not sid or not isinstance(raw_turns, list):
        return None
    meta = _shared.read_json(os.path.join(os.path.dirname(path), "meta.json"), {})
    workspaces = meta.get("workspacePaths") if isinstance(meta, dict) else None
    project = next((w for w in workspaces if isinstance(w, str) and os.path.isabs(w)), "") \
        if isinstance(workspaces, list) else ""
    turns = []
    for index, turn in enumerate(raw_turns):
        if not isinstance(turn, dict):
            continue
        ended = parse_timestamp(turn.get("endedAt")) if isinstance(turn.get("endedAt"), str) else None
        if ended is None:
            continue
        totals = _counters(turn)
        if totals[0] + totals[1] == 0:
            continue
        primary = turn.get("primaryModelId")
        if not isinstance(primary, str) or not 0 < len(primary) <= 200:
            primary = "grok"
        by_model = turn.get("modelUsage")
        rows = [(name, row) for name, row in by_model.items()
                if isinstance(name, str) and 0 < len(name) <= 200 and isinstance(row, dict)] \
            if isinstance(by_model, dict) else []
        row_totals = tuple(map(sum, zip(*(_counters(row) for _, row in rows))))
        turn_ticks = _shared.integer(turn.get("costUsdTicks"))
        if len(rows) == 1 and row_totals == totals and turn_ticks is not None:
            rows = [(rows[0][0], turn)]   # 只有一个模型：用整轮的数（成本更全）
        else:
            row_ticks = sum(_shared.integer(row.get("costUsdTicks")) or 0 for _, row in rows)
            # 分模型的数加起来对不上整轮：分不清是谁的，整轮记一行
            if row_totals != totals or (turn_ticks is not None and row_ticks != turn_ticks):
                rows = [(primary if len(rows) <= 1 else "unknown", turn)]
        records = []
        for name, row in rows:
            inp, out, read, written, reason, calls = _counters(row)
            read = min(read, inp)
            written = min(written, inp - read)
            reason = min(reason, out)
            record = {"ts": ended.isoformat(), "sid": sid, "model": name, "in": inp - read - written,
                      "cr": read, "cw": written, "out": out - reason, "reason": reason, "calls": calls}
            ticks = _shared.integer(row.get("costUsdTicks"))
            if ticks is not None and ticks >= 0:
                record["cost_usd_ticks"] = ticks
            records.append(record)
        turn_id = turn.get("turnId")
        turns.append({"time": ended.timestamp(), "id": turn_id if isinstance(turn_id, str) and turn_id else index,
                      "records": records})
    return {"sid": sid, "project": project, "turns": turns}


def saved_usage_files(home):
    layouts = ((home, "sessions", "*", "*"), (home, "agent-host", "sessions", "*"),
               (home, "agent-host-daemon", "sessions", "*"))
    return sorted({p for layout in layouts for p in _glob_sorted(*layout, "usage.json")})


def merge_saved(inference, saved, timings, known_sessions):
    """把 usage.json 的逐轮记录并进推理日志的逐次记录。

    同一会话按时间切轮：某轮结束前（上一轮结束后）的推理记录若已覆盖这一轮（调用次数够、或 token 不少），
    这轮用推理记录；否则用 usage.json 的这一轮，替换掉那几条推理记录。
    单模型的轮次若恰好对上一条完整计时，附上推算的生成秒数。
    """
    if not saved:
        return inference
    by_time = {}
    for index, row in enumerate(inference):
        stamp = parse_timestamp(row["ts"])
        if stamp is not None:
            by_time.setdefault(row["sid"], []).append((stamp.timestamp(), index))
    timings_of = {}
    for timing in timings:
        timings_of.setdefault(timing["sid"], []).append(timing)
    candidates, settled = [], set()
    for sid, entry in saved.items():
        matches = sorted(by_time.get(sid, ()))
        times = [stamp for stamp, _ in matches]
        session_timings = sorted(timings_of.get(sid, ()), key=lambda t: t["time"])
        finished = [t["time"] for t in session_timings]
        previous = 0.0
        for turn in sorted(entry["turns"], key=lambda t: t["time"]):
            end = turn["time"]
            first, last = bisect_right(times, previous), bisect_right(times, end)
            previous_end, previous = previous, end
            identity = (turn["id"], end) if isinstance(turn["id"], str) else (sid, end, turn["id"])
            records = turn["records"]
            covered = [index for _, index in matches[first:last]]
            calls = sum(r["calls"] for r in records)
            if covered and (calls <= len(covered) or sum(_shared.token_total(r) for r in records)
                            <= sum(_shared.token_total(inference[i]) for i in covered)):
                settled.add(identity)
                continue
            lo, hi = bisect_left(finished, end), bisect_right(finished, end + _TURN_MATCH_SECONDS)
            if len(records) == 1 and records[0]["model"] != "unknown" and hi == lo + 1:
                timing = session_timings[lo]
                if timing["start"] >= previous_end and timing["last"] <= end and timing["calls"] == calls:
                    tail = end - timing["last"] if timing["phase"] in _GENERATING else 0
                    records = [dict(records[0], gen=round(timing["seconds"] + tail, 3), gen_estimated=True)]
            candidates.append((identity, sid, entry["project"], records, covered))
    added, replaced = [], set()
    for identity, sid, project, records, covered in candidates:
        if identity in settled:
            continue
        settled.add(identity)
        replaced.update(covered)
        for index, record in enumerate(records):
            row = dict(record, project=project)
            if index == 0 and sid not in known_sessions:
                row["turns"] = 1   # 没有会话目录指标的会话，轮数靠这里补
            added.append(row)
    return [row for index, row in enumerate(inference) if index not in replaced] + added


# ---------------------------------------------------------------- 汇总

def record_cost(record, model, book):
    """日志带成本（以 1e-10 美元为单位）就用它；否则按价格表算，无价的记 0。"""
    if record.get("cost_usd_ticks") is not None:
        return record["cost_usd_ticks"] / _TICKS_PER_USD
    price_id = book.pricing_id(model)
    if not price_id:
        return 0.0
    price = book.price(price_id)
    cost = (int(record.get("in", 0) or 0) * price["in"] + int(record.get("cr", 0) or 0) * price["cache_read"]
            + int(record.get("cw", 0) or 0) * price["cache_write"]
            + (int(record.get("out", 0) or 0) + int(record.get("reason", 0) or 0)) * price["out"]) / 1_000_000
    prompt = sum(int(record.get(key, 0) or 0) for key in ("in", "cr", "cw"))
    if record.get("calls", 1) == 1:
        cost *= book.grok_long_prompt_factor(price_id, prompt)
    return cost


def usage_days(records, sessions, latest_model, book):
    days, day_sessions = {}, {}
    for record in records:
        stamp = parse_timestamp(record.get("ts") or "")
        if stamp is None:
            continue
        day_key = stamp.astimezone().date().isoformat()
        day = days.setdefault(day_key, dict(_shared.new_day(), tokens=0, calls=0, turns=0,
                                            hours=[0] * 24, projects={}, sessions=set()))
        sid = record.get("sid") or ""
        model = record.get("model") or (sessions.get(sid) or {}).get("model") or latest_model or "grok"
        cost = record_cost(record, model, book)
        _shared.add_usage(day, record.get("in", 0), record.get("out", 0), record.get("cr", 0),
                          record.get("cw", 0), record.get("reason", 0), cost, model)
        if record.get("gen"):
            estimated = bool(record.get("gen_estimated"))
            perf.add_sample(day.setdefault("perf", {}), model,
                            int(record.get("out", 0) or 0) + int(record.get("reason", 0) or 0), record["gen"],
                            includes_wait=not estimated, samples=record.get("calls", 1), estimated=estimated)
        amount = _shared.token_total(record)
        day["tokens"] += amount
        day["calls"] += record.get("calls", 1)
        day["turns"] += record.get("turns", 0)
        day["hours"][stamp.astimezone().hour] += amount
        if sid:
            day_sessions.setdefault(day_key, set()).add(sid)
            day["sessions"].add(sid)
        project = record.get("project") or (sessions.get(sid) or {}).get("project") or ""
        if project:
            bucket = day["projects"].setdefault(project, {"tokens": 0, "cost": 0.0, "sessions": set(), "models": {}})
            bucket["tokens"] += amount
            bucket["cost"] += cost
            if sid:
                bucket["sessions"].add(sid)
            bucket["models"][model] = bucket["models"].get(model, 0) + amount
    return days, day_sessions


def valid_entry(entry):
    if "summary" in entry:
        return isinstance(entry.get("sig"), str) and isinstance(entry.get("mtime"), int) and \
            (entry["summary"] is None or isinstance(entry["summary"], dict))
    if "saved" in entry:
        return isinstance(entry.get("sig"), str) and (entry["saved"] is None or isinstance(entry["saved"], dict))
    return isinstance(entry.get("timings"), list)


def scan(book, ranges, cache_dir=None, home=None):
    home = home or grok_home()
    cache = ToolCache(TOOL, RULES_VERSION, cache_dir, valid_entry=valid_entry).load()
    live = {}

    summaries = []
    sessions_dir = os.path.join(home, "sessions")
    for path in (_glob_sorted(sessions_dir, "*", "*", "summary.json") if os.path.isdir(sessions_dir) else []):
        try:
            mtime = os.stat(path).st_mtime_ns
        except OSError:
            continue
        signature = _shared.file_signature(_session_files(os.path.dirname(path)))
        entry = cache.files.get(path)
        if not entry or entry.get("sig") != signature or "summary" not in entry:
            entry = {"sig": signature, "mtime": mtime, "summary": load_session(path)}
            cache.put(path, entry)
        live[path] = entry
        if entry["summary"] is not None:
            summaries.append((entry["mtime"], entry["summary"]))

    saved = {}
    for path in saved_usage_files(home):
        try:
            mtime = os.stat(path).st_mtime_ns
        except OSError:
            continue
        signature = _shared.file_signature((path, os.path.join(os.path.dirname(path), "meta.json")))
        entry = cache.files.get(path)
        if not entry or entry.get("sig") != signature or "saved" not in entry:
            entry = {"sig": signature, "saved": load_saved_usage(path)}
            cache.put(path, entry)
        live[path] = entry
        parsed = entry["saved"]
        if parsed is None:
            continue
        rank = (max((t["time"] for t in parsed["turns"]), default=0), len(parsed["turns"]),
                bool(parsed["project"]), mtime)
        if parsed["sid"] not in saved or rank > saved[parsed["sid"]][0]:
            saved[parsed["sid"]] = (rank, parsed)

    log = read_log(os.path.join(home, "logs", "unified.jsonl"), cache.files.get(LOG_KEY))
    if log is not None:
        if log != cache.files.get(LOG_KEY):
            cache.put(LOG_KEY, log)
        live[LOG_KEY] = log
    cache.keep_only(live)
    cache.save()

    # 同一会话多份摘要取最新修改的
    sessions = {}
    for mtime, summary in summaries:
        sid = summary["sid"]
        if sid not in sessions or mtime > sessions[sid][0]:
            sessions[sid] = (mtime, summary)
    buckets = {key: dict(_shared.new_bucket(), usage_sessions=set(), usage_calls=0,
                         **dict.fromkeys(_METRICS, 0)) for key in RANGE_KEYS}
    latest_mtime, latest_model = -1, None
    for sid, (mtime, summary) in sessions.items():
        if mtime > latest_mtime:
            latest_mtime, latest_model = mtime, summary["model"]
        for key in ranges.keys_for(summary["day"]):
            buckets[key]["sessions"].add(sid)
            for field in _METRICS:
                buckets[key][field] += summary[field]

    session_map = {sid: summary for sid, (_, summary) in sessions.items()}
    records = merge_saved(list((log or {}).get("records") or []), {sid: e for sid, (_, e) in saved.items()},
                          (log or {}).get("timings") or [], session_map)
    days, day_sessions = usage_days(records, session_map, latest_model, book)
    for day_key, day in days.items():   # 会话数只能来自现存日志（被清掉的日志无从归属）
        for key in ranges.keys_for(day_key):
            bucket = buckets[key]
            bucket["usage_sessions"].update(day_sessions.get(day_key, ()))
            bucket["sessions"].update(day_sessions.get(day_key, ()))
            bucket["turns"] += day["turns"]
    # 会话和项目分桶里有集合，不进账本
    live = {day_key: {k: v for k, v in day.items() if k not in ("sessions", "projects")}
            for day_key, day in days.items()}
    for day_key, day in ledger.reconcile("grok", live).items():
        for key in ranges.keys_for(day_key):
            bucket = buckets[key]
            _shared.merge_day(bucket, day)
            bucket["usage_calls"] += int(day.get("calls", 0) or 0)
    return {"ranges": {key: format_range(bucket, book) for key, bucket in buckets.items()},
            "model": latest_model, "days": days,
            "project_usage_days": _project_usage(days, [summary for _, summary in summaries])}


def _project_usage(days, summaries):
    """{日期: {项目路径: 用量}}（形状见 commands/inputs.py）：用量记录按项目分桶；
    有项目的会话在摘要那天也留一笔空记录（会话标识），当天没有用量的会话照样算在项目里。"""
    usage = {}
    for day_key, day in days.items():
        for project, bucket in day["projects"].items():
            _shared.add_project_usage(usage, day_key, project, bucket["tokens"], bucket["cost"],
                                      bucket["models"], sorted(bucket["sessions"]))
    for summary in summaries:
        if summary.get("project") and summary.get("day"):
            _shared.add_project_usage(usage, summary["day"], summary["project"], 0, 0.0, {}, [summary["sid"]])
    return usage


def _row_cost(row, price):
    return (row["in"] / 1e6 * price["in"] + (row["out"] + row["reason"]) / 1e6 * price["out"]
            + row["cr"] / 1e6 * price["cache_read"])


def format_range(bucket, book):
    total = _shared.token_total(bucket)
    available = total > 0 or bucket["usage_calls"] > 0
    prompt = bucket["in"] + bucket["cr"] + bucket["cw"]
    window, samples = bucket["ctx_window"], bucket["latency_count"]
    result = {"tokens": total if available else bucket["ctx_used"],
              "hit": (bucket["cr"] / prompt * 100) if prompt else 0.0,
              "in": bucket["in"], "out": bucket["out"], "cr": bucket["cr"], "cw": bucket["cw"],
              "reason": bucket["reason"], "cost": bucket["cost"],
              "models": _shared.token_model_rows(bucket["models"], book),
              "perf": _shared.perf_summary(bucket.get("perf"), book),
              "usage_available": available, "usage_calls": bucket["usage_calls"],
              "usage_sessions": len(bucket["usage_sessions"]), "sessions": len(bucket["sessions"]),
              "turns": bucket["turns"], "tools": bucket["tools"], "duration": bucket["duration"],
              "ctx_used": bucket["ctx_used"], "ctx_window": window,
              "ctx": (bucket["ctx_used"] / window * 100) if window else 0.0,
              "errors": bucket["errors"], "cancellations": bucket["cancellations"],
              "ttft": int(bucket["ttft_sum"] / samples) if samples else 0,
              "response": int(bucket["response_sum"] / samples) if samples else 0}
    # 按请求计价（长提示翻倍）汇总后算不回来，日志或扫描时算好的成本优先
    return _shared.reprice_rows(result, book, _row_cost, keep_logged=True)
