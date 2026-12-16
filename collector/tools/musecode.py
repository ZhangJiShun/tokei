"""Muse Code 的用量：读会话日志 session.jsonl 里的 model_completed 事件，按天、按模型汇总并按价格表估成本。

口径见 docs/collector-spec/musecode.md。输入含缓存（与 Codex 同口径）：新输入 = 输入 − 缓存读；
推理单独记一桶。日志不带成本，按价格表估（muse-* 归到 meta/muse-*）。
"""

import glob
import json
import math
import os
from datetime import datetime

from ..core import ledger, paths, perf
from ..core.cache import ToolCache
from ..core.timeutil import RANGE_KEYS
from . import _shared, pi

TOOL = "musecode"
RULES_VERSION = 2   # 逐日带小时、会话带工作目录
SESSION_PATTERNS = (("sessions", "*", "*", "*", "*", "session.jsonl"), ("sessions", "*", "session.jsonl"))
_MARKERS = ('"model_completed"', '"run.model.configured"', '"runtime.session.metadata"')
_SAME_AS_MAIN = "same-as-main"


def roots():
    root = os.path.abspath(os.path.expanduser(os.environ.get("TOKEI_MUSE_DIR")
                                              or os.path.join(paths.home(), ".local", "share", "muse")))
    return [root]


def session_files():
    found = set()
    for root in roots():
        for pattern in SESSION_PATTERNS:
            for path in glob.glob(os.path.join(root, *pattern)):
                if os.path.isfile(path):
                    found.add(os.path.abspath(path))
    return sorted(found)


def _tokens(value):
    try:
        return max(int(value or 0), 0)
    except (TypeError, ValueError, OverflowError):
        return 0


def _moment(value):
    """秒、毫秒或微秒时间戳 → 本地时间。"""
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


def _estimate(book, model, inp, out, cr, cw):
    price_id = book.pricing_id(model)
    if not price_id:
        return 0.0
    price = book.price(price_id)
    return (inp / 1e6 * price["in"] + out / 1e6 * price["out"]
            + cr / 1e6 * price["cache_read"] + cw / 1e6 * price["cache_write"])


def _configured_model(record):
    """run.model.configured → (运行 ID, 模型)；「同主模型」不算。"""
    meta = record.get("payload", {}).get("record")
    if not isinstance(meta, dict):
        return None
    run, model = meta.get("run_stream"), meta.get("model_id")
    if isinstance(run, dict) and isinstance(model, str) and model and model != _SAME_AS_MAIN:
        run_id = run.get("id")
        if isinstance(run_id, str) and run_id:
            return run_id, model
    return None


def read_session(path, book):
    """一个 session.jsonl → (逐日用量, 会话 ID)。同一 source_run_record_id 的用量事件只算一次。"""
    days, seen, run_models, sid, project = {}, set(), {}, None, None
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
                stream = record.get("stream")
                if sid is None and isinstance(stream, dict) and isinstance(stream.get("id"), str) and stream["id"]:
                    sid = stream["id"]
                kind, payload = record.get("payload_type"), record.get("payload")
                if not isinstance(payload, dict):
                    continue
                if kind == "runtime.session.metadata":
                    meta = payload.get("record")
                    if isinstance(meta, dict) and isinstance(meta.get("workspace_root"), str) \
                            and meta["workspace_root"]:
                        project = meta["workspace_root"]
                    continue
                if kind == "run.model.configured":
                    configured = _configured_model(record)
                    if configured:
                        run_models[configured[0]] = configured[1]
                    continue
                if kind != "runtime.session" or payload.get("kind") != "run":
                    continue
                event = payload.get("event")
                usage = event.get("usage") if isinstance(event, dict) and event.get("kind") == "model_completed" \
                    else None
                if not isinstance(usage, dict):
                    continue
                prompt = _tokens(usage.get("input_tokens"))
                cr = min(_tokens(usage.get("cached_tokens", usage.get("cache_read_tokens"))), prompt)
                inp, out = prompt - cr, _tokens(usage.get("output_tokens"))
                cw, reason = _tokens(usage.get("cache_write_tokens")), _tokens(usage.get("reasoning_tokens"))
                if inp + out + cr + cw + reason == 0:
                    continue
                record_id = record.get("source_run_record_id")
                if isinstance(record_id, str) and record_id:
                    if record_id in seen:
                        continue
                    seen.add(record_id)
                model = event.get("model")
                if not isinstance(model, str) or not model or model == _SAME_AS_MAIN:
                    run_id = payload.get("run_id", "")
                    model = run_models.get(run_id, "") if isinstance(run_id, str) else ""
                model = model or None
                shown = book.known_or_raw(model) if model else None
                cost = _estimate(book, model or "unknown", inp, out, cr, cw)
                when = _moment(record.get("recorded_at"))
                if when is None:
                    continue
                day = days.setdefault(when.date().isoformat(), _shared.new_day())
                _shared.add_usage(day, inp, out, cr, cw, reason, cost, shown)
                # 这次模型调用的耗时：端到端，含首字等待
                duration = _tokens(event.get("duration_ms"))
                if duration > 0:
                    perf.add_sample(day.setdefault("perf", {}), shown, out + reason, duration / 1000)
                day["hours"][when.hour] += inp + out + cr + cw
    except OSError:
        return None, sid, project   # 读不了：调用方本轮记空、不写缓存
    return days, sid, project


def _token_total(values):
    """Muse Code 的 token 口径：推理已含在输出里，不再加。"""
    return sum(values.get(key, 0) for key in ("in", "out", "cr", "cw"))


def valid_entry(entry):
    return isinstance(entry.get("sig"), str) and _shared.valid_token_days(entry.get("days")) \
        and isinstance(entry.get("sid"), str) and isinstance(entry.get("proj"), (str, type(None)))


def scan(book, ranges, cache_dir=None):
    cache = ToolCache(TOOL, RULES_VERSION, cache_dir, valid_entry=valid_entry).load()
    prices = _shared.price_fingerprint(book)   # 缓存里存的是估算后的成本
    entries = {}
    for path in session_files():
        try:
            st = os.stat(path)
        except OSError:
            continue
        signature = f"{st.st_mtime_ns}:{st.st_size}|{prices}"
        entry = cache.files.get(path)
        if not entry or entry["sig"] != signature:
            days, sid, project = read_session(path, book)
            if days is None:   # 读不了的文件：本轮记空，不写缓存，下轮重读
                entries[path] = {"sig": "", "days": {}, "sid": sid or path, "proj": project}
                continue
            entry = {"sig": signature, "days": days, "sid": sid or path, "proj": project}
            cache.put(path, entry)
        entries[path] = entry
    cache.keep_only(entries)
    cache.save()

    days, sessions, projects = {}, {}, {}
    for path, entry in entries.items():
        for day_key, day in entry["days"].items():
            _shared.merge_day(days.setdefault(day_key, _shared.new_day()), day)
            sessions.setdefault(day_key, set()).add(entry["sid"])
            if isinstance(entry.get("proj"), str) and entry["proj"]:
                projects.setdefault(day_key, set()).add(entry["proj"])
    buckets = {key: _shared.new_bucket() for key in RANGE_KEYS}
    for day_key, day in days.items():
        day["sessions"] = sorted(sessions[day_key])
        day["projects"] = sorted(projects.get(day_key, ()))
    for day_key, day in ledger.reconcile(TOOL, days).items():
        for key in ranges.keys_for(day_key):
            _shared.merge_day(buckets[key], day)
            buckets[key]["sessions"].update(day["sessions"])
    return {"ranges": {key: _shared.token_range(bucket, book) for key, bucket in buckets.items()}, "days": days,
            "project_usage_days": pi.project_usage(entries, lambda path, entry: entry["sid"], _token_total)}
