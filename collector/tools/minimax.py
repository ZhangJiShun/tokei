"""MiniMax Code 桌面端的用量：读本地运行时库 runtime-state.sqlite，按天、按模型汇总 token 并估成本。

口径见 docs/collector-spec/minimax.md。只管 token；账号额度在 collector/quotas/minimax.py。

库里每次模型调用一行，但 model 列是空的；真实模型名只出现在同级目录按小时轮转的
observability/logs/*.log 里（llm_response_identifiers 那一行带 turn_id 和 model）。日志会被删，
所以对上号的结果按行号区间压缩成「证据」存进缓存，日志没了模型也不丢；
日志里有、库里还没写到的轮次先挂起，两天内没对上就丢掉。
"""

import bisect
import json
import math
import os
import sqlite3
import time
from collections import Counter, defaultdict
from datetime import datetime

from ..core import ledger, paths, perf
from ..core.cache import ToolCache
from ..core.timeutil import RANGE_KEYS, parse_timestamp
from . import _shared
from .opencode import project_usage_of

TOOL = "minimax"
RULES_VERSION = 2   # 逐日带小时、项目、成本口径版本
LEDGER_VERSION = 2  # 账本里成本口径的版本
NO_MODEL = "minimax"
LOG_MARKER = b"llm_response_identifiers"
PENDING_TTL = 2 * 24 * 3600
_BUCKETS = ("input_tokens", "output_tokens", "cache_read", "cache_write")


# ---------------------------------------------------------------- 位置

def database():
    for path in paths.candidates("TOKEI_MINIMAX_DB",
                                 os.path.join(paths.home(), ".minimax", "v2", "sqlite", "runtime-state.sqlite")):
        if os.path.isfile(path):
            return os.path.realpath(path)
    return None


def log_dir(db_path):
    return os.path.join(os.path.dirname(os.path.dirname(db_path)), "observability", "logs")


# ---------------------------------------------------------------- 日志里的模型名

def learn_turn_models(folder, offsets, pending, now):
    """增量读日志：turn_id → [模型, 认识的时刻] 记进 pending，返回新认识的条数。

    offsets 是 {文件名: 已读到的字节}，文件变短（被重写）就从头读；没写完的半行留到下次。
    """
    try:
        names = sorted(name for name in os.listdir(folder) if name.endswith(".log"))
    except OSError:
        names = []
    for gone in [name for name in offsets if name not in names]:
        del offsets[gone]
    learned = 0
    for name in names:
        path = os.path.join(folder, name)
        try:
            size = os.path.getsize(path)
        except OSError:
            continue
        offset = offsets.get(name)
        if not (isinstance(offset, int) and not isinstance(offset, bool) and 0 <= offset <= size):
            offset = 0
        if offset == size:
            offsets[name] = offset
            continue
        try:
            with open(path, "rb") as handle:
                handle.seek(offset)
                for line in handle:
                    if not line.endswith(b"\n"):
                        break
                    offset += len(line)
                    found = _turn_model(line)
                    if found:
                        pending[found[0]] = [found[1], now]
                        learned += 1
        except OSError:
            continue
        offsets[name] = offset
    return learned


def _turn_model(line):
    marker = line.find(LOG_MARKER)
    if marker < 0:
        return None
    start = line.find(b"{", marker)
    if start < 0:
        return None
    try:
        record = json.loads(line[start:].decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        return None
    if not isinstance(record, dict):
        return None
    turn, model = record.get("turn_id"), record.get("model")
    if isinstance(turn, str) and turn and isinstance(model, str) and model.strip():
        return turn, model.strip()
    return None


class Evidence:
    """按行号区间压缩的模型证据：[[起始行号, 模型或 None], …]，只覆盖到 through 为止的行。"""

    def __init__(self, runs, through):
        self.runs, self.through = runs, through
        self.starts = [start for start, _ in runs]

    def model(self, row_id):
        if row_id > self.through:
            return None
        index = bisect.bisect_right(self.starts, row_id) - 1
        return self.runs[index][1] if index >= 0 else None

    @staticmethod
    def compress(row_ids, models):
        runs = []
        for row_id, model in zip(row_ids, models):
            if not runs or runs[-1][1] != model:
                runs.append([row_id, model])
        return runs


# ---------------------------------------------------------------- 计时

def _ms(value):
    """非负有限的毫秒数；布尔、坏值返回 None。"""
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        try:
            return value if math.isfinite(value) and value >= 0 else None
        except OverflowError:
            return None
    return None


def _fingerprint(values):
    """四个 token 桶都是非负整数时 → 元组，用来把用量行和回复消息配对。"""
    try:
        if all(isinstance(v, (int, float)) and not isinstance(v, bool) and math.isfinite(v) and v >= 0
               and int(v) == v for v in values):
            return tuple(int(v) for v in values)
    except OverflowError:
        pass
    return None


def _assistant_messages(connection, tables):
    """→ (按 会话+轮次+四个桶 分组的回复计时, 旧回复（没存桶）的计时, 每轮回复条数, 调过工具的轮次)。

    计时是（回复写入时刻, 生成耗时, 请求总耗时），都是毫秒。
    """
    grouped, legacy, counts, tool_turns = defaultdict(list), {}, Counter(), set()
    if "local_runtime_message_rows" not in tables:
        return None
    columns = {row[1] for row in connection.execute("PRAGMA table_info(local_runtime_message_rows)")}
    if not {"session_id", "role", "turn_id", "created_at_ms", "data_json"} <= columns:
        return None
    for session_id, turn_id, created_ms, raw in connection.execute(
            "SELECT session_id, turn_id, created_at_ms, CASE WHEN json_valid(data_json) "
            "THEN json_extract(data_json, '$.usage', '$.tool_calls') END "
            "FROM local_runtime_message_rows WHERE role = 'assistant'"):
        if not session_id or not turn_id:
            continue
        turn = (session_id, turn_id)
        counts[turn] += 1
        try:
            usage, tool_calls = json.loads(raw)
        except (TypeError, ValueError):
            continue
        if tool_calls:
            tool_turns.add(turn)
        usage = {} if usage is None else usage
        if not isinstance(usage, dict):
            continue
        timing = (_ms(created_ms), _ms(usage.get("decode_duration_ms")), _ms(usage.get("request_duration_ms")))
        if not any(field in usage for field in _BUCKETS):
            legacy[turn] = timing
            continue
        key = _fingerprint((usage.get("input_tokens"), usage.get("output_tokens"),
                            usage.get("cache_read", 0), usage.get("cache_write", 0)))
        if key is not None:
            grouped[turn + (key,)].append(timing)
    return grouped, legacy, counts, tool_turns


def request_timings(connection, tables, rows):
    """用量行号 → (回复写入, 生成耗时, 请求总耗时, 能否用落盘时刻推算)。

    同一轮可能多次调用模型：按会话、轮次和四个桶配对。桶相同的几次调用，只在各自的请求时间窗口
    （本次开始到下一次开始）里恰好有一条回复时才配；旧回复没存桶的，只在一轮一次调用一条回复时配。
    配不准的不猜。
    """
    try:
        found = _assistant_messages(connection, tables)
    except Exception:
        return {}
    if found is None:
        return {}
    messages, legacy, counts, tool_turns = found
    by_key, by_turn = defaultdict(list), defaultdict(list)
    for row in rows:
        if not row[1] or not row[2]:
            continue
        turn = (row[1], row[2])
        by_turn[turn].append(row)
        key = _fingerprint((row[5], row[6], row[8] or 0, row[9] or 0))
        if key is not None:
            by_key[turn + (key,)].append(row)

    timings, windows = {}, {}
    for key, group in by_key.items():
        candidates = messages.get(key, [])
        if len(group) == 1 and len(candidates) == 1:
            timings[group[0][0]] = candidates[0]
            continue
        if not candidates:
            continue
        turn = key[:2]
        if turn not in windows:
            windows[turn] = _request_windows(by_turn[turn])
        for row in group:
            start = _ms(row[4])
            end = windows[turn].get(start)
            if end is None:
                continue
            inside = [c for c in candidates if c[0] is not None and start < c[0] <= end]
            if len(inside) == 1:
                timings[row[0]] = inside[0]
    for turn, timing in legacy.items():
        if counts[turn] == 1 and len(by_turn.get(turn, ())) == 1:
            timings[by_turn[turn][0][0]] = timing
    single = {group[0][0] for turn, group in by_turn.items()
              if len(group) == 1 and counts[turn] == 1 and turn not in tool_turns}
    return {row_id: timing + (row_id in single,) for row_id, timing in timings.items()}


def _request_windows(turn_rows):
    """一轮里各次请求的开始时刻 → 下一次开始（最后一次到无穷）；开始时刻撞车的不给窗口。"""
    starts = Counter(value for value in (_ms(row[4]) for row in turn_rows) if value is not None)
    ordered = sorted(starts)
    return {value: ordered[i + 1] if i + 1 < len(ordered) else math.inf
            for i, value in enumerate(ordered) if starts[value] == 1}


def request_duration(timing, started_ms):
    """→ (生成秒数, 首字秒数或 None, 秒数是否含首字等待)；算不出返回 None。"""
    written, decode, request, may_use_written = timing
    if decode is not None and decode > 0 and (request is None or request >= decode):
        return decode / 1000, (request - decode) / 1000 if request is not None else None, False
    if request is not None and request > 0:
        return request / 1000, None, True
    start = _ms(started_ms)
    # 回复可能等工具跑完才落盘：只有一轮一次调用、没调工具时才拿落盘时刻推算
    if may_use_written and written is not None and start is not None and written > start:
        return (written - start) / 1000, None, True
    return None


# ---------------------------------------------------------------- 数据库

def _tokens(value):
    try:
        return max(int(value or 0), 0)
    except (TypeError, ValueError, OverflowError):
        return 0


def _epoch_seconds(value):
    number = _shared.number(value)
    if number is not None:
        if number > 100_000_000_000:
            number /= 1000.0
        return int(number) if number > 0 else None
    parsed = parse_timestamp(value) if isinstance(value, str) else None
    return int(parsed.timestamp()) if parsed else None


def project_path(workdir, is_default):
    """会话的工作目录才算项目；应用自己管的目录（每个会话的临时 workspace、~/.minimax… 这类默认根）不算。"""
    if is_default or not isinstance(workdir, str) or not os.path.isabs(workdir):
        return None
    try:
        relative = os.path.relpath(workdir, paths.home())
    except ValueError:
        return workdir
    if relative.split(os.sep)[0].startswith(".minimax"):
        return None
    return workdir


def _session_projects(connection, tables):
    found = {}
    if "local_runtime_sessions" not in tables:
        return found
    columns = {row[1] for row in connection.execute("PRAGMA table_info(local_runtime_sessions)")}
    workdir = next((name for name in ("project_workspace_dir", "workspace_dir") if name in columns), None)
    if not workdir:
        return found
    default = "is_default_workspace" if "is_default_workspace" in columns else "0"
    try:
        for session_id, directory, is_default in connection.execute(
                f"SELECT session_id, {workdir}, {default} FROM local_runtime_sessions"):
            project = project_path(directory, is_default)
            if project:
                found[session_id] = project
    except sqlite3.Error:
        pass
    return found


def read_rows(path):
    """→ (用量行, 行号 → 计时, 会话 → 项目目录)。用量行：(id, 会话, 轮次, 模型, 时刻, 输入, 输出, 推理, 缓存读, 缓存写, raw)。"""
    connection = _shared.open_sqlite(path)
    try:
        connection.execute("PRAGMA query_only=ON")
        connection.execute("BEGIN")   # 客户端还在写：用量和消息读同一份快照
        tables = {row[0] for row in connection.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        if "local_runtime_token_usage" not in tables:
            return [], {}, {}
        columns = {row[1] for row in connection.execute("PRAGMA table_info(local_runtime_token_usage)")}
        if not {"id", "session_id", "ts", "input_tokens", "output_tokens"} <= columns:
            return [], {}, {}
        projects = _session_projects(connection, tables)
        pick = [name if name in columns else "NULL" for name in (
            "id", "session_id", "turn_id", "model", "ts", "input_tokens", "output_tokens", "reasoning_tokens",
            "cache_read_tokens", "cache_write_tokens", "raw")]
        rows = connection.execute(f"SELECT {', '.join(pick)} FROM local_runtime_token_usage ORDER BY id").fetchall()
        return rows, request_timings(connection, tables, rows), projects
    finally:
        connection.close()


def _reasoning(row, inp, out, cr, cw):
    """推理 token 是否已含在输出里以 raw 的 totalTokens 为准：对不上就不计，宁少勿重。"""
    reason = _tokens(row[7])
    if not reason:
        return 0
    try:
        total = _tokens(json.loads(row[10]).get("totalTokens"))
    except (TypeError, ValueError, AttributeError):
        total = 0
    return reason if total == inp + out + cr + cw + reason else 0


def build_days(rows, timings, models, projects, book):
    """用量行 + 每行的模型证据 → 逐日用量。没有证据的行借同一会话里出现最多的模型（只用于展示和计价）。"""
    session_models = {}
    for row, model in zip(rows, models):
        if model:
            counts = session_models.setdefault(row[1], {})
            counts[model] = counts.get(model, 0) + 1
    days, sessions = {}, {}
    for row, model in zip(rows, models):
        inp, out, cr, cw = _tokens(row[5]), _tokens(row[6]), _tokens(row[8]), _tokens(row[9])
        reason = _reasoning(row, inp, out, cr, cw)
        if inp + out + cr + cw + reason <= 0:
            continue
        stamp = _epoch_seconds(row[4])
        if stamp is None:
            continue
        try:
            when = datetime.fromtimestamp(stamp)
        except (OSError, OverflowError, ValueError):
            continue
        if not model:
            counts = session_models.get(row[1])
            model = max(counts, key=counts.get) if counts else None
        shown = (book.known_or_raw(model) or model) if model else NO_MODEL
        price_id = book.pricing_id(model) if model else None
        cost = 0.0
        if price_id:
            price = book.price(price_id)
            cost = (inp / 1e6 * price["in"] + (out + reason) / 1e6 * price["out"]
                    + cr / 1e6 * price["cache_read"] + cw / 1e6 * price["cache_write"])
        day_key = when.date().isoformat()
        day = days.setdefault(day_key, _shared.new_day())
        day["_cost_version"] = LEDGER_VERSION
        _shared.add_usage(day, inp, out, cr, cw, reason, cost, shown)
        total = inp + out + cr + cw + reason
        day["hours"][when.hour] += total
        directory = projects.get(row[1])
        if directory:
            bucket = day.setdefault("projects", {}).setdefault(
                directory, {"tokens": 0, "cost": 0.0, "models": {}, "sessions": []})
            bucket["tokens"] += total
            bucket["cost"] += cost
            bucket["models"][shown] = bucket["models"].get(shown, 0) + total
            if row[1] not in bucket["sessions"]:
                bucket["sessions"].append(str(row[1]))
        timing = timings.get(row[0])
        duration = request_duration(timing, row[4]) if timing else None
        if duration:
            seconds, ttft, includes_wait = duration
            perf.add_sample(day.setdefault("perf", {}), shown, out + reason, seconds, ttft,
                            includes_wait=includes_wait)
        sessions.setdefault(day_key, set()).add(str(row[1] or "unknown"))
    for day_key, ids in sessions.items():
        days[day_key]["sessions"] = sorted(ids)
    return days


def read_database(path, state, book):
    """读库算逐日用量，顺带更新证据（runs/through）并把对上号的挂起轮次删掉。"""
    rows, timings, projects = read_rows(path)
    runs, through = state["runs"], state["through"]
    if rows and rows[-1][0] < through:   # 库被重建过，行号从头再来，旧证据作废
        runs, through = [], 0
    known, pending, matched, models = Evidence(runs, through), state["pending"], set(), []
    for row in rows:
        model = row[3].strip() if isinstance(row[3], str) and row[3].strip() else None
        turn = row[2]
        if not model and isinstance(turn, str) and turn in pending:
            model = pending[turn][0]
            matched.add(turn)
        models.append(model or known.model(row[0]))
    state["runs"] = Evidence.compress([row[0] for row in rows], models)
    state["through"] = rows[-1][0] if rows else 0
    horizon = int(time.time()) - PENDING_TTL
    for turn in [turn for turn, value in pending.items()
                 if turn in matched or not isinstance(value, list) or len(value) != 2
                 or not isinstance(value[1], int) or value[1] < horizon]:
        del pending[turn]
    return build_days(rows, timings, models, projects, book)


# ---------------------------------------------------------------- 扫描

def valid_entry(entry):
    """形状不对的缓存条目丢掉重来（证据、挂起轮次、读到的字节都会被直接按类型使用）。"""
    return (isinstance(entry.get("logs"), dict) and isinstance(entry.get("pending"), dict)
            and isinstance(entry.get("runs"), list) and isinstance(entry.get("through"), int)
            and all(isinstance(offset, int) and not isinstance(offset, bool) for offset in entry["logs"].values())
            and all(isinstance(run, list) and len(run) == 2 and isinstance(run[0], int)
                    and (run[1] is None or isinstance(run[1], str)) for run in entry["runs"])
            and all(isinstance(value, list) and len(value) == 2 and isinstance(value[0], str)
                    and isinstance(value[1], int) for value in entry["pending"].values())
            and (entry.get("days") is None or _shared.valid_token_days(entry["days"])))


def scan(book, ranges, cache_dir=None):
    cache = ToolCache(TOOL, RULES_VERSION, cache_dir, valid_entry=valid_entry).load()
    days, live = {}, {}
    path = database()
    if path:
        entry = cache.files.get(path) or {"logs": {}, "pending": {}, "runs": [], "through": 0, "days": None}
        before = (dict(entry["logs"]), len(entry["pending"]))
        learned = learn_turn_models(log_dir(path), entry["logs"], entry["pending"], int(time.time()))
        # 缓存里存的是按价格算好的成本，价格表一变就重算（证据留着）
        signature = f"{_shared.sqlite_signature(path)}|{_shared.price_fingerprint(book)}"
        if learned or entry.get("days") is None or entry.get("sig") != signature:
            entry["days"] = read_database(path, entry, book)
            entry["sig"] = signature
            cache.put(path, entry)
        elif (dict(entry["logs"]), len(entry["pending"])) != before:
            cache.put(path, entry)
        live[path] = entry
        days = entry["days"]
    cache.keep_only(live)
    cache.save()

    buckets = {key: _shared.new_bucket() for key in RANGE_KEYS}
    for day_key, day in ledger.reconcile(TOOL, days).items():
        for key in ranges.keys_for(day_key):
            _shared.merge_day(buckets[key], day)
            buckets[key]["sessions"].update(day.get("sessions", []))
    formula = lambda row, p: (row["in"] / 1e6 * p["in"] + (row["out"] + row["reason"]) / 1e6 * p["out"]
                              + row["cr"] / 1e6 * p["cache_read"] + row["cw"] / 1e6 * p["cache_write"])
    return {"ranges": {key: _shared.reprice_rows(_shared.token_range(bucket, book), book, formula)
                       for key, bucket in buckets.items()},
            "days": days, "project_usage_days": project_usage_of(days)}
