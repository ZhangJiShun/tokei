"""各额度来源共用的部分：开关和配置、数字换算、额度窗口、供应商额度缓存、JSON 请求、用量按范围汇总。

口径见 docs/collector-spec/quota-common.md。
"""

import hashlib
import json
import math
import os
import tempfile
import threading

from ..core import paths
from ..core.models import display_name
from ..core.timeutil import RANGE_KEYS, Ranges, parse_timestamp

# ---------------------------------------------------------------- 状态文件

def state_path(name):
    """额度相关的缓存和状态文件都放在 Tokei 状态目录（~/.tokei），与旧脚本同名同格式。"""
    return os.path.join(paths.user_dir(), name)


def load_json(path, default):
    try:
        with open(path, "r", encoding="utf-8") as handle:
            return json.load(handle)
    except Exception:
        return default


def write_json(path, data):
    """先写临时文件再改名；文件只给本人读写（里面可能有账户标识）。"""
    directory = os.path.dirname(path)
    os.makedirs(directory, exist_ok=True)
    fd, temp = tempfile.mkstemp(prefix=".tmp-", suffix=".json", dir=directory)
    try:
        try:
            os.fchmod(fd, 0o600)
        except OSError:
            pass
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(data, handle, ensure_ascii=False, separators=(",", ":"))
            handle.flush()
            try:
                os.fsync(handle.fileno())
            except OSError:
                pass
        os.replace(temp, path)
    except Exception:
        try:
            os.remove(temp)
        except OSError:
            pass
        raise


def tokei_config():
    config = load_json(state_path("config.json"), {})
    return config if isinstance(config, dict) else {}


# ---------------------------------------------------------------- 开关和配置

# 每个供应商一个环境变量：0 强制关、1 强制开，其余看 config.json 的 <供应商>_quota_enabled
ENABLE_ENV = {
    "cursor": "TOKEI_CURSOR_QUOTA",
    "grok_bot": "TOKEI_GROK_BOT_QUOTA",
    "zed": "TOKEI_ZED_QUOTA",
    "sub2api": "TOKEI_SUB2API_QUOTA",
    "zai": "TOKEI_ZAI_QUOTA",
    "antigravity": "TOKEI_ANTIGRAVITY_QUOTA",
    "devin": "TOKEI_DEVIN_QUOTA",
    "minimax": "TOKEI_MINIMAX_QUOTA",
    "opencode_go": "TOKEI_OPENCODE_GO_QUOTA",
}
_DEFAULT_ON = frozenset({"antigravity", "devin"})
# 这两个必须在设置里明确打开（config 值严格为 true）
_EXPLICIT_ONLY = frozenset({"claude_cli", "opencode_go"})


def provider_enabled(ctx, provider):
    env_name = ENABLE_ENV.get(provider)
    forced = ctx.env.get(env_name) if env_name else None
    if forced == "0":
        return False
    if forced == "1":
        return True
    config = tokei_config()
    if provider in _EXPLICIT_ONLY:
        return config.get(f"{provider}_quota_enabled") is True
    return bool(config.get(f"{provider}_quota_enabled", provider in _DEFAULT_ON))


def config_string(ctx, env_name, config_key):
    """环境变量优先，其次 config.json；去掉首尾空白，空的当没有。"""
    value = ctx.env.get(env_name)
    if not isinstance(value, str) or not value.strip():
        value = tokei_config().get(config_key)
    return value.strip() if isinstance(value, str) and value.strip() else None


# ---------------------------------------------------------------- 数字

def number(value):
    """数字或数字字符串 → 有限浮点；布尔、空、非数字 → None。"""
    if isinstance(value, bool):
        return None
    if isinstance(value, (int, float)):
        result = float(value)
    elif isinstance(value, str):
        try:
            result = float(value.strip())
        except ValueError:
            return None
    else:
        return None
    return result if math.isfinite(result) else None


def integer(value):
    result = number(value)
    return int(result) if result is not None and result.is_integer() else None


def percent(value):
    """限制在 0–100，保留 6 位小数。"""
    result = number(value)
    return round(min(100.0, max(0.0, result)), 6) if result is not None else None


def epoch(value):
    """秒或毫秒时间戳（大于 1e11 视为毫秒）、或 ISO 时间字符串 → 整数秒；非正数 → None。"""
    result = number(value)
    if result is not None:
        if result > 100_000_000_000:
            result /= 1000.0
        return int(result) if result > 0 else None
    parsed = parse_timestamp(value) if isinstance(value, str) else None
    return int(parsed.timestamp()) if parsed else None


def iso_epoch(text):
    parsed = parse_timestamp(text) if text else None
    return int(parsed.timestamp()) if parsed else None


def money(value, unit="USD"):
    result = number(value)
    if result is None:
        return None
    if str(unit or "USD").upper() == "USD":
        return f"${result:,.2f}"
    return f"{result:,.2f} {unit}"


def window(window_id, title, used_pct=None, reset=None, window_minutes=None, detail=None, usage_known=True):
    """一个额度窗口（界面上的一行）。"""
    minutes = (int(window_minutes) if isinstance(window_minutes, (int, float)) and window_minutes > 0
               else None)
    return {
        "id": str(window_id),
        "title": str(title),
        "used_pct": percent(used_pct),
        "reset": epoch(reset),
        "window_minutes": minutes,
        "detail": str(detail) if detail else None,
        "usage_known": bool(usage_known),
    }


def marker(provider, *parts):
    """凭据指纹：缓存只认同一份凭据查到的结果，换了账号或密钥就不用旧结果。不存凭据本身。"""
    material = "\0".join(str(part or "") for part in (provider,) + parts)
    return hashlib.sha256(material.encode("utf-8")).hexdigest()


def exhausted_reset_at(quota, now):
    """所有窗口都还没到重置时间、且有窗口已用满时，返回用满窗口里最早的重置时刻；否则 None。

    只限某个模型的窗口（scope == "model"）不算：它满了别的模型照样能用。
    """
    if not isinstance(quota, dict):
        return None
    resets = []
    for row in quota.get("windows") or []:
        if not isinstance(row, dict) or row.get("scope") == "model":
            continue
        used = number(row.get("used_pct"))
        reset = number(row.get("reset"))
        if reset is not None and reset <= now:
            return None
        if used is not None and used >= 100.0 and reset is not None:
            resets.append(reset)
    return min(resets) if resets else None


def future_resets(pairs, now):
    """[(已用百分比, 重置时刻)] → (用满窗口的重置时刻, 全部未来重置时刻)；有窗口已过重置时刻返回 None。

    已过重置时刻说明这份读数已经不准，调用方应当去刷新，而不是当成“用满在等”。
    没有重置时刻、或值不是数字的窗口跳过（值按 float() 换算）。
    """
    full, future = [], []
    for used, reset in pairs:
        try:
            if reset is None:
                continue
            moment = float(reset)
            if moment <= now:
                return None
            future.append(moment)
            if used is not None and float(used) >= 100.0:
                full.append(moment)
        except (TypeError, ValueError, OverflowError):
            continue
    return full, future


# ---------------------------------------------------------------- 供应商额度缓存（provider_quota_cache.json）

_CACHE_LOCK = threading.Lock()
CACHE_FILE = "provider_quota_cache.json"
EXHAUSTED_RECHECK = 3600      # 用满时缓存放宽到 1 小时，但至少每小时问一次，限额可能变了
FUTURE_SKEW = 300             # 抓取时间比现在晚 5 分钟以上的缓存不可信


def _cache_root():
    root = load_json(state_path(CACHE_FILE), {})
    return root if isinstance(root, dict) else {}


def cache_entry(provider):
    """缓存文件里这个供应商的整条记录（含各来源自己加的字段）；没有返回 None。"""
    with _CACHE_LOCK:
        root = _cache_root()
    providers = root.get("providers")
    entry = providers.get(provider) if isinstance(providers, dict) else None
    return entry if isinstance(entry, dict) else None


def _write_cache(provider, entry):
    with _CACHE_LOCK:
        root = _cache_root()
        providers = root.get("providers")
        providers = providers if isinstance(providers, dict) else {}
        providers[provider] = entry
        path = state_path(CACHE_FILE)
        try:
            write_json(path, {"version": 1, "providers": providers})
            os.chmod(path, 0o600)
        except OSError:
            pass


def cached_quota(provider, marker_value, max_age, now, *, stale=False, match_marker=True,
                 stretch_when_exhausted=True):
    """缓存里的额度（深拷贝）；凭据对不上、太旧、时间不合理都返回 None。

    max_age 为 None 表示不限年龄。stale=True 时给结果标上 stale 和 source = "cache"（联网失败时的兜底）。
    """
    entry = cache_entry(provider)
    if entry is None or (match_marker and entry.get("marker") != marker_value):
        return None
    fetched_at = number(entry.get("fetched_at"))
    quota = entry.get("quota")
    if fetched_at is None or not isinstance(quota, dict):
        return None
    now = int(now)
    age = now - int(fetched_at)
    if age < -FUTURE_SKEW:
        return None
    if (stretch_when_exhausted and max_age is not None and age < EXHAUSTED_RECHECK
            and exhausted_reset_at(quota, now) is not None):
        max_age = max(max_age, EXHAUSTED_RECHECK)
    if max_age is not None and age > max_age:
        return None
    result = json.loads(json.dumps(quota))
    if stale:
        result["stale"] = True
        result["source"] = "cache"
    return result


def latest_cached_quota(provider, max_age, now, *, stale=False):
    """不管凭据是谁，最近一次存下的额度。"""
    return cached_quota(provider, None, max_age, now, stale=stale, match_marker=False)


def _usage_rows_nonzero(quota):
    usage = quota.get("usage")
    ranges = usage.get("ranges") if isinstance(usage, dict) else None
    return isinstance(ranges, dict) and any(
        isinstance(row, dict) and (usage_int(row.get("tokens")) > 0 or usage_int(row.get("requests")) > 0)
        for row in ranges.values())


def save_quota(provider, marker_value, quota, now, *, cache_unavailable=False, extra_entry=None):
    """存下这次查到的额度。不可用、也没有用量的结果默认不存（除非 cache_unavailable）。"""
    if not isinstance(quota, dict) or not (quota.get("available") or _usage_rows_nonzero(quota)
                                           or cache_unavailable):
        return
    entry = {"marker": marker_value, "fetched_at": int(now), "quota": quota}
    if isinstance(extra_entry, dict):
        for key, value in extra_entry.items():
            if key not in ("marker", "fetched_at", "quota") and value is not None:
                entry[key] = value
    _write_cache(provider, entry)


def recent_attempt(provider, marker_value, max_age, now):
    """同一凭据在 max_age 秒内问过且没拿到结果 → "empty" 或 "failed"；否则 None。"""
    entry = cache_entry(provider)
    if entry is None or entry.get("marker") != marker_value:
        return None
    attempted_at = number(entry.get("attempted_at"))
    if attempted_at is None:
        return None
    age = int(now) - int(attempted_at)
    if not -FUTURE_SKEW <= age <= max_age:
        return None
    result = entry.get("attempt_result")
    return result if result in ("empty", "failed") else "failed"


def save_attempt(provider, marker_value, now, result="failed"):
    """记下一次没拿到结果的查询；同一凭据的已存额度保留。"""
    with _CACHE_LOCK:
        root = _cache_root()
        providers = root.get("providers")
        providers = providers if isinstance(providers, dict) else {}
        previous = providers.get(provider)
    entry = (dict(previous) if isinstance(previous, dict) and previous.get("marker") == marker_value
             else {"marker": marker_value})
    entry["attempted_at"] = int(now)
    entry["attempt_result"] = result if result in ("empty", "failed") else "failed"
    _write_cache(provider, entry)


# ---------------------------------------------------------------- JSON 请求

MAX_RESPONSE_BYTES = 2 * 1024 * 1024


def json_request(ctx, url, *, headers=None, method="GET", body=None, timeout=5,
                 max_bytes=MAX_RESPONSE_BYTES, insecure_loopback_tls=False, with_status=False):
    """发请求、读 JSON。不跟随跳转。

    非 2xx：with_status=False 时抛 RuntimeError("HTTP <码>")；True 时照样解析响应体，返回 (状态码, 内容)。
    响应超过 max_bytes 抛 ValueError("provider response too large")，不是 JSON 抛
    ValueError("provider response was not valid JSON")。
    """
    request_headers = dict(headers or {})
    raw = None
    if body is not None:
        raw = json.dumps(body, separators=(",", ":")).encode("utf-8")
        request_headers.setdefault("Content-Type", "application/json")
    request_headers.setdefault("Accept", "application/json")
    response = ctx.request(url, method=method, headers=request_headers, body=raw, timeout=timeout,
                           max_bytes=max_bytes, insecure_loopback_tls=insecure_loopback_tls)
    if not 200 <= response.status < 300 and not with_status:
        raise RuntimeError(f"HTTP {response.status}")
    data = response.body or b""
    if len(data) > max_bytes:
        raise ValueError("provider response too large")
    try:
        payload = json.loads(data.decode("utf-8"))
    except (UnicodeDecodeError, ValueError) as error:
        raise ValueError("provider response was not valid JSON") from error
    return (response.status, payload) if with_status else payload


# ---------------------------------------------------------------- 供应商后台给的逐日用量 → 各范围

USAGE_FIELDS = ("in", "out", "cr", "cw", "reason")


def usage_int(value):
    result = integer(value)
    return result if result is not None and result >= 0 else 0


def _empty_usage():
    return {"tokens": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "reason": 0, "cost": 0.0}


def usage_from_days(days, ranges, *, limited_coverage=None):
    """{日期: {tokens, in, out, cr, cw, reason, cost, requests, models}} → 七个范围的合计。

    tokens 缺失或为 0 时用五项之和；负数、非整数按 0；模型按显示名合并，按 token 从多到少。
    limited_coverage 给了时，今年和全部两个范围标上 coverage（后台只给得出最近一段）。
    """
    if not isinstance(ranges, Ranges):
        raise TypeError("ranges must be Ranges")
    buckets = {key: dict(_empty_usage(), requests=0, models={}) for key in RANGE_KEYS}
    clean = days if isinstance(days, dict) else {}
    for day_key, day in clean.items():
        if not isinstance(day, dict):
            continue
        keys = ranges.keys_for(str(day_key)[:10])
        if not keys:
            continue
        parts = {field: usage_int(day.get(field)) for field in USAGE_FIELDS}
        total = usage_int(day.get("tokens")) or sum(parts.values())
        cost = number(day.get("cost")) or 0.0
        cost = cost if cost >= 0 else 0.0
        requests = usage_int(day.get("requests"))
        models = day.get("models") if isinstance(day.get("models"), dict) else {}
        for key in keys:
            bucket = buckets[key]
            bucket["tokens"] += total
            bucket["cost"] += cost
            bucket["requests"] += requests
            for field, value in parts.items():
                bucket[field] += value
            for name, usage in models.items():
                if not isinstance(usage, dict):
                    continue
                row = bucket["models"].setdefault(str(name or "unknown"), _empty_usage())
                row_parts = {field: usage_int(usage.get(field)) for field in USAGE_FIELDS}
                row["tokens"] += usage_int(usage.get("tokens")) or sum(row_parts.values())
                for field, value in row_parts.items():
                    row[field] += value
                row_cost = number(usage.get("cost")) or 0.0
                if row_cost >= 0:
                    row["cost"] += row_cost
    result = {}
    for key, bucket in buckets.items():
        merged = {}
        for name, usage in bucket.pop("models").items():
            label = display_name(name)
            row = merged.setdefault(label, {"name": label, **_empty_usage()})
            for field in ("tokens",) + USAGE_FIELDS:
                row[field] += usage[field]
            row["cost"] += usage["cost"]
        out = dict(bucket)
        input_total = out["in"] + out["cr"] + out["cw"]
        out["hit"] = out["cr"] / input_total * 100 if input_total else 0.0
        out["cost"] = round(out["cost"], 6)
        out["models"] = sorted(merged.values(), key=lambda row: (-row["tokens"], row["name"]))
        for row in out["models"]:
            row["cost"] = round(row["cost"], 6)
        if limited_coverage and key in ("year", "all"):
            out["coverage"] = limited_coverage
        result[key] = out
    return {"ranges": result, "days": clean}
