"""Kimi Code：5 小时窗口和订阅周期两格额度。口径见 docs/collector-spec/quota-kimi.md。

令牌由 Kimi Code CLI 自己写进 credentials/kimi-code.json 并自己续期；Tokei 只读 access token、绝不代刷
（refresh_token 会轮换，抢刷会把 CLI 的登录顶掉）。令牌过期时不发请求，用缓存里还在当前窗口内的读数。
默认就查（有凭据即可），TOKEI_KIMI_LIVE_QUOTA=0 关掉。
"""

import hashlib
import json
import math
import os
from urllib.parse import urlparse, urlunparse

from . import common
from ..core import paths

DEFAULT_BASE_URL = "https://api.kimi.com/coding/v1"
TTL = 300
FALLBACK_TTL = 300
FAILURE_BACKOFF = 300
STALE_AFTER = 1800             # 读数超过 30 分钟没更新就标过期
MAX_RESPONSE_BYTES = 256 * 1024
FIVE_HOUR_MINUTES = 300
_UNIT_MINUTES = {"TIME_UNIT_MINUTE": 1, "TIME_UNIT_HOUR": 60, "TIME_UNIT_DAY": 60 * 24,
                 "TIME_UNIT_WEEK": 60 * 24 * 7}
_SLOTS = (("five_hour", "p5", "r5"), ("subscription", "pw", "rw"))
_EMPTY = {"p5": None, "pw": None, "r5": None, "rw": None, "q_updated": None,
          "p5_stale": False, "pw_stale": False, "plan": None}


# ---------------------------------------------------------------- 位置、凭据、地址

def _roots(ctx):
    configured = ctx.env.get("TOKEI_KIMI_DIR") or ctx.env.get("KIMI_CODE_HOME") or ctx.env.get("KIMI_SHARE_DIR")
    home = paths.home()
    candidates = [configured] if configured else [os.path.join(home, ".kimi-code"), os.path.join(home, ".kimi")]
    roots, seen = [], set()
    for candidate in candidates:
        root = os.path.abspath(os.path.expanduser(candidate))
        key = os.path.normcase(os.path.realpath(root))
        if key not in seen:
            seen.add(key)
            roots.append(root)
    return roots


def _amount(value):
    """接口把数字写成字符串（"100"）；布尔和空当没有。"""
    if isinstance(value, bool) or value is None:
        return None
    try:
        return float(value)
    except (TypeError, ValueError):
        return None


def _expiry_seconds(value):
    """expires_at 可能是秒也可能是毫秒。"""
    seconds = _amount(value)
    if seconds is None or seconds <= 0:
        return None
    return seconds / 1000.0 if seconds > 1e11 else seconds


def _credentials(ctx, now):
    """第一个有 access_token 的凭据文件 → {"token", "expired", "auth_key"}；没有返回 None。"""
    for root in _roots(ctx):
        creds = common.load_json(os.path.join(root, "credentials", "kimi-code.json"), {})
        token = creds.get("access_token") if isinstance(creds, dict) else None
        if not isinstance(token, str) or not token:
            continue
        expires = _expiry_seconds(creds.get("expires_at"))
        return {"token": token, "expired": expires is not None and now >= expires,
                "auth_key": hashlib.sha256(token.encode("utf-8")).hexdigest()}
    return None


def usage_target(base_url):
    """KIMI_CODE_BASE_URL → (用量接口地址, 主机名, 端口)；不是干净的 https 地址时返回 None。"""
    parsed = urlparse(base_url.strip())
    if (parsed.scheme != "https" or not parsed.hostname or parsed.username or parsed.password
            or parsed.query or parsed.fragment):
        return None
    path = parsed.path.rstrip("/")
    for suffix, extra in (("/usages", ""), ("/coding/v1", "/usages"), ("/coding", "/v1/usages")):
        if path.endswith(suffix):
            path += extra
            break
    else:
        path += "/coding/v1/usages"
    try:
        port = parsed.port
    except ValueError:
        return None
    return urlunparse(("https", parsed.netloc, path, "", "", "")), parsed.hostname.lower(), port


# ---------------------------------------------------------------- 接口回答 → 两格额度

def _window_minutes(window):
    if not isinstance(window, dict):
        return None
    duration, unit = _amount(window.get("duration")), _UNIT_MINUTES.get(window.get("timeUnit"))
    if duration is None or unit is None:
        return None
    return int(round(duration * unit))


def _count_slot(detail):
    """老写法 {limit, used, remaining, resetTime} → {used_percent, resets_at?}。"""
    if not isinstance(detail, dict):
        return None
    limit, used, remaining = (_amount(detail.get(key)) for key in ("limit", "used", "remaining"))
    if used is None and limit is not None and remaining is not None:
        used = limit - remaining
    if limit is None or limit <= 0 or used is None:
        return None
    slot = {"used_percent": max(0.0, min(100.0, 100.0 * used / limit))}
    reset = common.iso_epoch(detail.get("resetTime") or detail.get("reset_time")
                             or detail.get("resetAt") or detail.get("reset_at"))
    if reset is not None:
        slot["resets_at"] = reset
    return slot


def _ratio_slot(detail):
    """新写法 {used_ratio: 0–1, reset_time}。"""
    if not isinstance(detail, dict):
        return None
    ratio = _amount(detail.get("used_ratio"))
    if ratio is None or not math.isfinite(ratio) or ratio < 0:
        return None
    slot = {"used_percent": min(1.0, ratio) * 100.0}
    reset = common.iso_epoch(detail.get("reset_time") or detail.get("resetTime"))
    if reset is not None:
        slot["resets_at"] = reset
    return slot


def limits_from_response(data):
    """优先新写法的 usages 资源池；缺哪格再用老写法 limits[]（窗口 300 分钟那条）和 usage 补。"""
    if not isinstance(data, dict):
        return None
    pools = data.get("usages") if isinstance(data.get("usages"), dict) else {}
    five_hour = _ratio_slot(pools.get("limit_5h"))
    subscription = (_ratio_slot(pools.get("limit_month_total")) or _ratio_slot(pools.get("limit_month"))
                    or _ratio_slot(pools.get("limit_7d")))
    if not five_hour:
        for item in data.get("limits") or []:
            if isinstance(item, dict) and _window_minutes(item.get("window")) == FIVE_HOUR_MINUTES:
                five_hour = _count_slot(item.get("detail"))
                break
    if not subscription:
        subscription = _count_slot(data.get("usage"))
    if not five_hour and not subscription:
        return None
    user = data.get("user") if isinstance(data.get("user"), dict) else {}
    membership = user.get("membership") if isinstance(user.get("membership"), dict) else {}
    return {"limit_id": "kimicode", "five_hour": five_hour, "subscription": subscription,
            "plan": membership.get("level"), "user_id": user.get("userId")}


# ---------------------------------------------------------------- 缓存（kimi_quota_cache.json）

def _state_file():
    return common.state_path("kimi_quota_cache.json")


def _resets(limits):
    for key in ("five_hour", "subscription"):
        slot = (limits or {}).get(key) or {}
        yield slot.get("used_percent"), slot.get("resets_at")


def _exhausted_until(limits, now):
    """有一格用满且还没到重置时刻 → 最早的重置时刻；任一格已过重置时刻（读数失真）→ None。"""
    if not isinstance(limits, dict):
        return None
    found = common.future_resets(_resets(limits), now)
    return min(found[0]) if found and found[0] else None


def _has_open_window(limits, now):
    for _used, reset in _resets(limits):
        try:
            if reset is not None and float(reset) > now:
                return True
        except (TypeError, ValueError, OverflowError):
            continue
    return False


def _saved(auth_key, max_age, now, *, keep_open_window=False):
    """同一令牌存下的读数 → (limits, plan, fetched_at)。

    用满时放宽到 1 小时；keep_open_window=True 时，只要还有一格没到重置时刻就不论年龄照用。
    """
    state = common.load_json(_state_file(), {})
    if not auth_key or state.get("auth_key") != auth_key:
        return None
    fetched_at, limits = state.get("fetched_at"), state.get("limits")
    if not fetched_at or not limits:
        return None
    try:
        fetched_at = float(fetched_at)
    except (TypeError, ValueError, OverflowError):
        return None
    if _exhausted_until(limits, now) is not None:
        max_age = max(max_age, common.EXHAUSTED_RECHECK)
    if now - fetched_at > max_age and not (keep_open_window and _has_open_window(limits, now)):
        return None
    return limits, state.get("plan"), fetched_at


def _note_failure(auth_key, now):
    try:
        state = common.load_json(_state_file(), {})
        if state.get("auth_key") != auth_key:
            state = {"auth_key": auth_key}
        state["last_failure_at"] = now
        common.write_json(_state_file(), state)
    except Exception:
        pass


def _failed_recently(auth_key, now):
    state = common.load_json(_state_file(), {})
    last = state.get("last_failure_at", 0) if state.get("auth_key") == auth_key else 0
    try:
        return bool(last) and now - float(last) < FAILURE_BACKOFF
    except (TypeError, ValueError, OverflowError):
        return False


# ---------------------------------------------------------------- 查询

def _limits(ctx, now):
    """→ (limits, plan, fetched_at) 或 None。"""
    target = usage_target(ctx.env.get("KIMI_CODE_BASE_URL", DEFAULT_BASE_URL))
    if not target:
        return None
    auth = _credentials(ctx, now)
    if not auth:
        return None
    key = auth["auth_key"]
    fresh = _saved(key, TTL, now)
    if fresh:
        return fresh
    if auth["expired"] or _failed_recently(key, now):
        return _saved(key, FALLBACK_TTL, now, keep_open_window=True)
    try:
        # 令牌只发给这个地址，不跟随跳转（跳转按失败算）
        response = ctx.request(target[0], timeout=3, max_bytes=MAX_RESPONSE_BYTES, headers={
            "Accept": "application/json", "User-Agent": "Tokei", "Authorization": "Bearer " + auth["token"]})
        body = response.body or b""
        if not 200 <= response.status < 300:
            raise RuntimeError(f"HTTP {response.status}")
        if len(body) > MAX_RESPONSE_BYTES:
            raise ValueError("Kimi usage response is too large")
        limits = limits_from_response(json.loads(body))
        if not limits:
            raise ValueError("invalid Kimi usage response")
        common.write_json(_state_file(), {"fetched_at": now, "limits": limits, "plan": limits.get("plan"),
                                          "user_id": limits.get("user_id"), "auth_key": key, "source": "live"})
        return limits, limits.get("plan"), now
    except Exception:
        _note_failure(key, now)
    return _saved(key, FALLBACK_TTL, now, keep_open_window=True)


def quota_values(limits, updated_at, now):
    """两格的已用百分比、重置时刻和是否过期（字段含义与 Codex 卡片一致）。

    过期有两种：窗口已经翻篇（读数必然失真），或读数本身太旧（CLI 久未续期令牌）。
    Kimi 按调用次数计，没法像 Codex 那样用本机用量证明“已经回满”，所以翻篇一律标过期。
    """
    values = {"p5": None, "pw": None, "r5": None, "rw": None, "p5_stale": False, "pw_stale": False}
    for slot_key, pct_key, reset_key in _SLOTS:
        slot = (limits or {}).get(slot_key) or {}
        if slot:
            values[pct_key], values[reset_key] = slot.get("used_percent"), slot.get("resets_at")
    try:
        age = now - float(updated_at) if updated_at else None
    except (TypeError, ValueError, OverflowError):
        age = None
    for _slot, pct_key, reset_key in _SLOTS:
        if values[pct_key] is None:
            continue
        reset = values[reset_key]
        if (reset and now > float(reset)) or (age is not None and age > STALE_AFTER):
            values[pct_key + "_stale"] = True
    return values


def fetch(ctx):
    """→ {p5, pw, r5, rw, p5_stale, pw_stale, q_updated, plan, _identity}；没有读数时为空字典。"""
    if ctx.env.get("TOKEI_KIMI_LIVE_QUOTA") == "0":
        return {}
    now = ctx.now()
    live = _limits(ctx, now)
    if not live:
        return {}
    limits, plan, updated = live
    # 账户指纹：缓存里记的就是这份读数时，才把它的令牌指纹交出去
    state = common.load_json(_state_file(), {})
    bound = state.get("limits") == limits and state.get("fetched_at") == updated
    result = quota_values(limits, updated, int(now))
    result.update(q_updated=int(updated) if updated else None, plan=plan,
                  _identity=state.get("auth_key") if bound else None)
    return result


def place(result, quota):
    """照旧脚本放进 result["kimicode"]（ranges 归用量部分），账户指纹放 quota_identity["kimicode"]。"""
    quota = quota if isinstance(quota, dict) else {}
    target = result.get("kimicode")
    if not isinstance(target, dict):
        target = result["kimicode"] = {}
    for key, default in _EMPTY.items():
        target[key] = quota.get(key, default)
    identity = quota.get("_identity")
    if isinstance(identity, str) and len(identity) == 64:
        result.setdefault("quota_identity", {})["kimicode"] = identity
