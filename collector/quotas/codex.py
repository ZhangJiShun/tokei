"""Codex 额度：5 小时 / 每周用量百分比、Reserve 额度、重置卡、登录账号。

读数有两个来源：会话日志里 Codex 自己记下的 rate_limits（由 collector/tools/codex.py 挑出最新的，
放在 ctx.tools["codex"]["_quota_inputs"]），和 ChatGPT 后台的实时额度接口；哪个更新用哪个。
口径见 docs/collector-spec/quota-codex.md。
"""

import base64
import hashlib
import json
import os
import re
from datetime import datetime

from . import common
from ..core import paths
from ..core.timeutil import parse_timestamp

USAGE_URL = "https://chatgpt.com/backend-api/wham/usage"
RESET_CARDS_URL = "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits"
SUBSCRIPTION_URL = "https://chatgpt.com/backend-api/accounts/check/v4-2023-04-27"
MAX_BYTES = 256 * 1024
TIMEOUT = 3

LIVE_TTL = 300                 # 实时额度 5 分钟内不重复问
FAILURE_BACKOFF = 300          # 联网失败后 5 分钟内不再问，用缓存兜底
EXHAUSTED_RECHECK = 3600       # 用满、还没到重置时刻：放慢到每小时问一次
STALE_AFTER = 1800             # 读数超过 30 分钟（用满时 1 小时）标“可能过期”
CARDS_INTERVAL = 6 * 3600      # 重置卡每 6 小时问一次（成功、失败都是）
SUBSCRIPTION_RETRY = 30 * 60   # 订阅到期日查不到时 30 分钟后再问

WEEK_MINUTES = 7 * 24 * 60
LIVE_CACHE = "codex_quota_cache.json"
CARDS_CACHE = "codex_reset_cards_cache.json"
SUBSCRIPTION_CACHE = "codex_subscription_cache.json"
_RESERVE_NAMES = frozenset({"gpt-reserve"})
_RESERVE_IDS = frozenset({"base_model_inference"})
_AUTH_CLAIM = "https://api.openai.com/auth"


class _HTTPFailure(Exception):
    def __init__(self, status):
        super().__init__(f"HTTP {status}")
        self.status = status


# ---------------------------------------------------------------- 本机文件

def _codex_file(name):
    return os.path.join(paths.home(), ".codex", name)


def _load_dict(path):
    data = common.load_json(path, {})
    return data if isinstance(data, dict) else {}


def _remove(path):
    try:
        if os.path.exists(path):
            os.remove(path)
    except OSError:
        pass


def _save(path, data, chmod=False):
    try:
        common.write_json(path, data)
        if chmod:
            os.chmod(path, 0o600)
    except Exception:
        pass


def uses_third_party_provider():
    """config.toml 顶层 model_provider 明确指向 openai 以外的服务（如 cc Switch 中转）时为真。

    只有 [model_providers.x] 段、没把 model_provider 指过去的，仍在用官方额度。"""
    try:
        with open(_codex_file("config.toml"), "rb") as handle:
            text = handle.read(64 * 1024).decode("utf-8", errors="ignore")
    except OSError:
        return False
    try:
        import tomllib
    except ImportError:   # macOS 自带的 Python 3.9 没有 tomllib：只认顶层这一行
        hit = re.search(r'^\s*model_provider\s*=\s*["\']([^"\']+)["\']', text, re.M)
        provider = hit.group(1) if hit else None
    else:
        try:
            provider = (tomllib.loads(text) or {}).get("model_provider")
        except Exception:
            return False
    return isinstance(provider, str) and bool(provider) and provider != "openai"


def jwt_claims(token):
    """JWT 中间段解出的声明（不验签，只读本机令牌里的信息）；不是 JWT 返回空字典。"""
    if not isinstance(token, str) or token.count(".") < 2:
        return {}
    try:
        part = token.split(".")[1]
        claims = json.loads(base64.urlsafe_b64decode(part + "=" * (-len(part) % 4)))
    except Exception:
        return {}
    return claims if isinstance(claims, dict) else {}


def credentials(auth):
    """auth.json → {"token", "account_id", "account", "auth"}；没有访问令牌返回空字典。

    account 是账户指纹（ChatGPT 账户 ID，没有就用令牌里的 sub，再没有用令牌本身），
    auth 是令牌指纹：同一账户换了令牌，失败退避要重新开始。"""
    if not isinstance(auth, dict):
        return {}
    tokens = auth.get("tokens") if isinstance(auth.get("tokens"), dict) else {}

    def pick(*names):
        for source in (tokens, auth):
            for name in names:
                value = source.get(name)
                if isinstance(value, str) and value:
                    return value
        return None

    token = pick("access_token", "accessToken")
    if not token:
        return {}
    access = jwt_claims(token)
    identity_token = jwt_claims(pick("id_token", "idToken"))
    account_id = pick("account_id", "accountId")
    for claims in (access, identity_token):
        claim = claims.get(_AUTH_CLAIM)
        if not account_id and isinstance(claim, dict):
            account_id = claim.get("chatgpt_account_id")
    who = account_id or access.get("sub") or identity_token.get("sub") or token
    return {"token": token, "account_id": str(account_id) if account_id else None,
            "account": hashlib.sha256(str(who).encode("utf-8")).hexdigest(),
            "auth": hashlib.sha256(token.encode("utf-8")).hexdigest()}


def _chatgpt_get(ctx, url, cred):
    """带登录令牌问 chatgpt.com，返回解析后的 JSON；非 2xx 抛 _HTTPFailure。"""
    headers = {"Accept": "application/json", "User-Agent": "Tokei",
               "Authorization": f"Bearer {cred['token']}"}
    if cred.get("account_id"):
        headers["ChatGPT-Account-Id"] = cred["account_id"]
    response = ctx.request(url, headers=headers, timeout=TIMEOUT, max_bytes=MAX_BYTES)
    if not 200 <= response.status < 300:
        raise _HTTPFailure(response.status)
    if len(response.body or b"") > MAX_BYTES:
        raise ValueError("response is too large")
    return json.loads(response.body)


# ---------------------------------------------------------------- 读数的形状与判断

def is_reserve(limits):
    if not isinstance(limits, dict):
        return False
    name, limit_id = limits.get("limit_name"), limits.get("limit_id")
    return ((isinstance(name, str) and name.strip().lower() in _RESERVE_NAMES)
            or (isinstance(limit_id, str) and limit_id.strip() in _RESERVE_IDS))


def _live_window(raw, now):
    """接口的一个窗口 → 日志读数的写法 {used_percent, window_minutes, resets_at}。"""
    if not isinstance(raw, dict):
        return None
    reset = raw.get("reset_at")
    if reset is None and raw.get("reset_after_seconds") is not None:
        reset = int(now + float(raw["reset_after_seconds"]))
    slot = {}
    if raw.get("used_percent") is not None:
        slot["used_percent"] = float(raw["used_percent"])
    if raw.get("limit_window_seconds") is not None:
        slot["window_minutes"] = int(round(float(raw["limit_window_seconds"]) / 60))
    if reset is not None:
        slot["resets_at"] = int(reset)
    return slot or None


def live_limits(payload, now):
    """wham/usage 的返回 → 与日志 rate_limits 同形状的读数；认不出返回 None。"""
    if not isinstance(payload, dict):
        raise ValueError("Codex usage response is not an object")
    rate = payload.get("rate_limit") or {}
    if not isinstance(rate, dict):
        raise ValueError("Codex usage rate_limit is not an object")
    primary = _live_window(rate.get("primary_window"), now)
    secondary = _live_window(rate.get("secondary_window"), now)
    if not primary and not secondary:
        return None
    return {"limit_id": "codex", "limit_name": None, "primary": primary, "secondary": secondary,
            "credits": payload.get("credits"), "plan_type": payload.get("plan_type"),
            "rate_limit_reached_type": rate.get("rate_limit_reached_type")}


def _slots(limits):
    for name in ("primary", "secondary"):
        yield name, (limits or {}).get(name) or {}


def has_open_window(limits, now):
    for _name, slot in _slots(limits):
        try:
            if slot.get("resets_at") is not None and float(slot["resets_at"]) > now:
                return True
        except (TypeError, ValueError, OverflowError):
            continue
    return False


def exhausted_until(limits, now):
    """用满且还没到重置时刻 → 最早的重置时刻；否则 None。

    Credits 还有余额不算用满；有窗口已过重置时刻也返回 None（那份读数已经不准，得去刷新）。
    接口说“已触顶”（rate_limit_reached_type）但百分比没到 100 时，以所有未来的重置时刻为准。"""
    if not isinstance(limits, dict):
        return None
    credits = limits.get("credits")
    if isinstance(credits, dict) and credits.get("has_credits"):
        try:
            if float(credits.get("balance") or 0) > 0:
                return None
        except (TypeError, ValueError):
            pass
    found = common.future_resets(
        ((slot.get("used_percent"), slot.get("resets_at")) for _name, slot in _slots(limits)), now)
    if found is None:
        return None
    full, future = found
    if not full and limits.get("rate_limit_reached_type"):
        full = future
    return min(full) if full else None


def used_since(days, since):
    """since 这一刻之后本机又用了多少 token（in 含缓存 + out）；拿不到返回 None。

    起始那天按小时分布从重置所在的整点切起（整点内重置前的也算上，宁多勿少：
    少算会把已经不准的读数当成“还满着”）；没有小时分布的整天算。"""
    if not isinstance(days, dict) or not since:
        return None
    try:
        start = datetime.fromtimestamp(float(since))
    except (TypeError, ValueError, OverflowError, OSError):
        return None
    first_day = start.date().isoformat()
    total = 0
    for day_key, day in days.items():
        if not isinstance(day, dict) or day_key < first_day:
            continue
        whole = int(day.get("in", 0) or 0) + int(day.get("out", 0) or 0)
        hours = day.get("hours") or []
        if day_key > first_day or not hours:
            total += whole
        else:
            total += sum(int(amount or 0) for amount in hours[start.hour:24])
    return total


def windows(limits, now, consumed=None, updated=None):
    """读数 → {p5, pw, r5, rw, p5_stale, pw_stale}（5 小时窗口 / 每周窗口的百分比和重置时刻）。

    哪个是周窗口看时长（10080 分钟），不看 primary / secondary：新套餐可能只有一个周窗口放在 primary。
    窗口已经翻篇：之后本机一点没用 → 归零（确实回满了）；用过 → 标过期（读数不准，宁可承认不知道）。
    没翻篇但读数太旧（30 分钟，用满时 1 小时）也标过期。"""
    out = {"p5": None, "pw": None, "r5": None, "rw": None, "p5_stale": False, "pw_stale": False}
    for name, slot in _slots(limits):
        if not slot:
            continue
        minutes = slot.get("window_minutes")
        week = minutes == WEEK_MINUTES or (minutes is None and name == "secondary")
        pct, reset = ("pw", "rw") if week else ("p5", "r5")
        out[pct], out[reset] = slot.get("used_percent"), slot.get("resets_at")
    try:
        age = (now - float(updated)) if updated else None
    except (TypeError, ValueError, OverflowError):
        age = None
    for pct, reset in (("p5", "r5"), ("pw", "rw")):
        if out[reset] and now > out[reset]:
            if (consumed or {}).get(pct) == 0:
                out[pct], out[reset] = 0.0, None
            elif out[pct] is not None:
                out[f"{pct}_stale"] = True
        elif out[pct] is not None and age is not None:
            try:
                full = float(out[pct]) >= 100.0
            except (TypeError, ValueError, OverflowError):
                full = False
            if age > (EXHAUSTED_RECHECK if full else STALE_AFTER):
                out[f"{pct}_stale"] = True
    return out


# ---------------------------------------------------------------- 实时额度（wham/usage）

def _cached_live(path, max_age, now, account, auth=None, keep_open_window=False):
    """缓存里的实时读数 → (读数, 套餐, 抓取时刻) 或 None。"""
    cached = _load_dict(path)
    fetched_at, limits = cached.get("fetched_at"), cached.get("limits")
    if not fetched_at or not limits:
        return None
    if account and cached.get("account_key") != account:
        return None
    if auth and cached.get("auth_key") and cached.get("auth_key") != auth:
        return None
    try:
        fetched_at = float(fetched_at)
    except (TypeError, ValueError, OverflowError):
        return None
    if exhausted_until(limits, now) is not None:
        max_age = max(max_age, EXHAUSTED_RECHECK)
    if now - fetched_at > max_age and not (keep_open_window and has_open_window(limits, now)):
        return None
    return limits, cached.get("plan"), fetched_at


def fetch_live(ctx, cred, now):
    """实时额度 → (读数, 套餐, 抓取时刻) 或 None。5 分钟缓存；失败后 5 分钟退避，期间用缓存兜底。"""
    path = common.state_path(LIVE_CACHE)
    account, auth = cred["account"], cred["auth"]
    cached = _cached_live(path, LIVE_TTL, now, account, auth)
    if cached:
        return cached
    state = _load_dict(path)
    last_failure = state.get("last_failure_at", 0)
    # 换了账户或令牌：之前的失败不算
    if state.get("account_key") != account or state.get("auth_key") not in (None, auth):
        last_failure = 0
    try:
        backing_off = bool(last_failure) and now - float(last_failure) < FAILURE_BACKOFF
    except (TypeError, ValueError, OverflowError):
        backing_off = False
    if backing_off:
        return _cached_live(path, LIVE_TTL, now, account, keep_open_window=True)
    try:
        payload = _chatgpt_get(ctx, USAGE_URL, cred)
        limits = live_limits(payload, now)
        if not limits:
            raise ValueError("invalid Codex usage response")
        plan = payload.get("plan_type")
        common.write_json(path, {"fetched_at": now, "limits": limits, "plan": plan,
                                 "account_key": account, "auth_key": auth, "source": "live"})
        return limits, plan, now
    except Exception as error:
        try:
            state = _load_dict(path)
            if state.get("account_key") != account:
                state = {}
            state.update({"last_failure_at": now, "account_key": account, "auth_key": auth})
            if getattr(error, "status", None) in (401, 403):
                state["auth_expired"] = True   # 登录过期：界面提示重新登录 Codex
            else:
                state.pop("auth_expired", None)
            common.write_json(path, state)
        except Exception:
            pass
        return _cached_live(path, LIVE_TTL, now, account, keep_open_window=True)


def login_expired(cred):
    """上次问实时额度被拒（401/403），且令牌还是那一份。"""
    if not cred.get("account") or not cred.get("auth"):
        return False
    state = _load_dict(common.state_path(LIVE_CACHE))
    return (state.get("auth_expired") is True and state.get("account_key") == cred["account"]
            and state.get("auth_key") == cred["auth"])


# ---------------------------------------------------------------- 重置卡

def _future(values, now):
    result = []
    for value in values or []:
        try:
            moment = int(value)
        except (TypeError, ValueError, OverflowError):
            continue
        if moment > now:
            result.append(moment)
    return result


def cards_from_payload(payload, now):
    """可用、本套餐能用、还没过期的重置卡 → {count, expires, updated}；认不出返回 None。"""
    if not isinstance(payload, dict) or not isinstance(payload.get("credits"), list):
        return None
    expires = []
    for card in payload["credits"]:
        if not isinstance(card, dict) or card.get("status") != "available":
            continue
        if card.get("is_supported_by_plan") is False:
            continue
        moment = parse_timestamp(card.get("expires_at") or "")
        if moment is not None and int(moment.timestamp()) > now:
            expires.append(int(moment.timestamp()))
    expires.sort()
    return {"count": len(expires), "expires": expires, "updated": int(now)}


def fetch_reset_cards(ctx, cred, now):
    """重置卡（OpenAI 账号级，不随当前 provider 变）。每 6 小时问一次，最早到期的卡过期后一分钟也问一次。"""
    if not cred.get("token") or not cred.get("account") or not cred.get("auth"):
        return {}
    path = common.state_path(CARDS_CACHE)
    account, auth = cred["account"], cred["auth"]
    state = common.load_json(path, {})
    if not isinstance(state, dict) or state.get("account_key") != account:
        state = {"account_key": account, "auth_key": auth}
    elif state.get("auth_key") and state.get("auth_key") != auth:
        # 令牌换过（多半是登录过期后重新登录了）：马上重试
        state["next_attempt_at"] = 0
        state.pop("last_error", None)
    state["auth_key"] = auth
    saved = state.get("cards") if isinstance(state.get("cards"), dict) else None
    cached = {}
    if saved is not None:
        still_valid = sorted(_future(saved.get("expires"), now))
        cached = {"count": len(still_valid), "expires": still_valid, "updated": saved.get("updated")}

    def as_int(value):
        try:
            return int(value or 0)
        except (TypeError, ValueError, OverflowError):
            return 0

    next_attempt = as_int(state.get("next_attempt_at"))
    last_success = as_int(state.get("fetched_at") or cached.get("updated"))
    last_attempt = as_int(state.get("last_attempt_at"))
    # 老版本成功后会等 24 小时：压到成功后 6 小时，新发的卡升级后能尽快看到
    if next_attempt and last_success and not state.get("last_error") and last_attempt <= last_success:
        next_attempt = min(next_attempt, last_success + CARDS_INTERVAL)
    if now < next_attempt:
        return cached
    try:
        cards = cards_from_payload(_chatgpt_get(ctx, RESET_CARDS_URL, cred), now)
        if cards is None:
            raise ValueError("invalid Codex reset-card response")
        upcoming = _future(cards["expires"], now)
        retry = now + CARDS_INTERVAL
        _save(path, {"account_key": account, "auth_key": auth, "fetched_at": now,
                     "last_attempt_at": now,
                     "next_attempt_at": min(retry, min(upcoming) + 60) if upcoming else retry,
                     "cards": cards}, chmod=True)
        return cards
    except Exception as error:
        status = getattr(error, "status", None)
        state["last_error"] = ("auth" if status in (401, 403)
                               else "unsupported" if status in (404, 410) else "request")
        state["last_attempt_at"] = now
        state["next_attempt_at"] = now + CARDS_INTERVAL
        _save(path, state, chmod=True)
        return cached


# ---------------------------------------------------------------- 账号（邮箱、订阅到期日）

def subscription_from_payload(payload, account_id=None):
    accounts = payload.get("accounts") if isinstance(payload, dict) else None
    if not isinstance(accounts, dict):
        return None
    record = accounts.get(account_id) if account_id else None
    if not isinstance(record, dict):
        record = accounts.get("default")
    if not isinstance(record, dict):
        record = next((value for value in accounts.values() if isinstance(value, dict)), None)
    entitlement = record.get("entitlement") if isinstance(record, dict) else None
    expires = entitlement.get("expires_at") if isinstance(entitlement, dict) else None
    return common.iso_epoch(expires) if isinstance(expires, str) else None


def lookup_subscription(ctx, auth, local_only):
    """向 ChatGPT 账户接口问订阅真实到期日（令牌里的日期缺失或已过时才调用）。

    查到的日期没过期就一直用缓存；查不到或仍是过去的日期，30 分钟内不再问。"""
    if ctx.env.get("TOKEI_CODEX_SUBSCRIPTION_LOOKUP") == "0":
        return None
    cred = credentials(auth)
    if not cred.get("token") or not cred.get("account"):
        return None
    now = ctx.now()
    path = common.state_path(SUBSCRIPTION_CACHE)
    state = common.load_json(path, {})
    if not isinstance(state, dict) or state.get("account_key") != cred["account"]:
        state = {}
    cached = state.get("until") if isinstance(state.get("until"), (int, float)) else None
    if cached and cached > now:
        return int(cached)
    if local_only:
        return int(cached) if cached else None
    try:
        last_attempt = float(state.get("last_attempt_at") or 0)
    except (TypeError, ValueError):
        last_attempt = 0
    if last_attempt and now - last_attempt < SUBSCRIPTION_RETRY:
        return int(cached) if cached else None
    state.update({"account_key": cred["account"], "last_attempt_at": now})
    try:
        until = subscription_from_payload(
            _chatgpt_get(ctx, SUBSCRIPTION_URL + "?timezone_offset_min=0", dict(cred, account_id=None)),
            cred.get("account_id"))
    except Exception:
        until = None
    if until:
        state["until"] = int(until)
    _save(path, state)
    result = state.get("until")
    return int(result) if isinstance(result, (int, float)) else None


def account_info(ctx, third_party, local_only):
    """登录令牌里的邮箱和订阅到期日（账号页用）；第三方 provider 或读不到时 None。"""
    if third_party:
        return None
    auth = common.load_json(_codex_file("auth.json"), {})
    if not isinstance(auth, dict):
        return None
    tokens = auth.get("tokens") if isinstance(auth.get("tokens"), dict) else {}
    claims = jwt_claims(tokens.get("id_token") or auth.get("id_token"))
    if not claims:
        return None
    email = claims.get("email")
    claim = claims.get(_AUTH_CLAIM)
    until = claim.get("chatgpt_subscription_active_until") if isinstance(claim, dict) else None
    until = common.iso_epoch(until) if isinstance(until, str) else None
    # 令牌里的到期日是登录那一刻的快照，续费后不变：缺失或已过时问一次账户接口
    if until is None or until <= ctx.now():
        looked_up = lookup_subscription(ctx, auth, local_only)
        if looked_up:
            until = looked_up
    info = {"email": email if isinstance(email, str) and "@" in email else None,
            "subscription_until": until}
    return info if info["email"] or info["subscription_until"] else None


# ---------------------------------------------------------------- 组装

def _log_inputs(ctx):
    tool = ctx.tools.get("codex") if isinstance(ctx.tools, dict) else None
    inputs = tool.get("_quota_inputs") if isinstance(tool, dict) else None
    inputs = inputs if isinstance(inputs, dict) else {}
    limits = inputs.get("limits") if isinstance(inputs.get("limits"), dict) else {}
    days = inputs.get("days") if isinstance(inputs.get("days"), dict) else {}

    def slot(name):
        kept = limits.get(name)
        return (kept[0], kept[1]) if isinstance(kept, (list, tuple)) and len(kept) == 2 else (None, None)

    return slot, days.get("main") or {}, days.get("reserve") or {}


def fetch(ctx):
    now = ctx.now()
    slot, main_days, reserve_days = _log_inputs(ctx)
    third_party = uses_third_party_provider()
    live_enabled = ctx.env.get("TOKEI_CODEX_LIVE_QUOTA") != "0"
    cred = credentials(common.load_json(_codex_file("auth.json"), {}))

    # 日志里的读数：优先主额度那条；没有时用最新的任意一条（Reserve 的除外）
    limits_ts, limits = slot("codex")
    plan = limits.get("plan_type") if isinstance(limits, dict) else None
    any_ts, any_limits = slot("any")
    if limits is None and any_limits is not None and not is_reserve(any_limits):
        limits, plan, limits_ts = any_limits, any_limits.get("plan_type"), any_ts
    updated = common.iso_epoch(limits_ts)

    identity = None
    live = None
    if not ctx.local_only and live_enabled:
        if third_party:
            _remove(common.state_path(LIVE_CACHE))   # 官方额度对第三方 provider 没意义，旧读数清掉
        elif cred.get("token") and cred.get("account"):
            live = fetch_live(ctx, cred, now)
    if live:
        live_limits_, live_plan, fetched_at = live
        log_epoch = common.iso_epoch(limits_ts) if limits_ts else None
        if log_epoch is None or float(fetched_at) >= log_epoch:   # 实时读数不比日志旧才用
            limits = live_limits_
            plan = live_plan or (live_limits_ or {}).get("plan_type") or plan
            updated = int(fetched_at)
            bound = _load_dict(common.state_path(LIVE_CACHE))
            if bound.get("limits") == live_limits_ and bound.get("fetched_at") == fetched_at:
                identity = bound.get("account_key")

    # 窗口翻篇后本机又用了多少：分清“确实回满了”和“读数已经不准”
    resets = windows(limits, 0)
    consumed = {"p5": used_since(main_days, resets["r5"]), "pw": used_since(main_days, resets["rw"])}

    reserve_ts, reserve_limits = slot("reserve")
    if third_party:
        limits = reserve_limits = plan = None

    reserve_quota = None
    if reserve_limits:
        primary = reserve_limits.get("primary") or {}
        pct, reset = ("pw", "rw") if primary.get("window_minutes") == WEEK_MINUTES else ("p5", "r5")
        used = used_since(reserve_days, windows(reserve_limits, 0)[reset])
        shown = windows(reserve_limits, int(now), consumed={pct: used})
        reserve_quota = {"used_percent": shown[pct], "resets_at": shown[reset],
                         "window_minutes": primary.get("window_minutes"),
                         "plan": reserve_limits.get("plan_type"),
                         "updated": common.iso_epoch(reserve_ts), "stale": shown[f"{pct}_stale"]}

    expired = (not ctx.local_only and live_enabled and not third_party and login_expired(cred))
    shown = windows(limits, int(now), consumed=consumed, updated=updated)

    errors = {}
    cards = {}
    if not ctx.local_only and live_enabled:
        try:
            cards = fetch_reset_cards(ctx, cred, int(now)) or {}
        except Exception as error:
            errors["codex_reset_cards"] = f"{type(error).__name__}: {error}"

    value = {
        "reserve_quota": reserve_quota,
        "p5": shown["p5"], "pw": shown["pw"], "r5": shown["r5"], "rw": shown["rw"],
        "q_updated": updated,
        "p5_stale": shown["p5_stale"], "pw_stale": shown["pw_stale"],
        "plan": plan,
        "account": account_info(ctx, third_party, ctx.local_only),
        "reset_cards": cards if cards.get("count", 0) > 0 else None,
        "identity": identity if limits is not None else None,
    }
    if expired:
        value["auth_expired"] = True
    if errors:
        value["_errors"] = errors
    return value


_EMPTY = {"reserve_quota": None, "p5": None, "pw": None, "r5": None, "rw": None, "q_updated": None,
          "p5_stale": False, "pw_stale": False, "plan": None, "account": None, "reset_cards": None}


def place(result, value):
    """额度字段放进 result["codex"]，账户指纹放 result["quota_identity"]["codex"]。"""
    value = dict(value) if value else dict(_EMPTY)
    identity = value.pop("identity", None)
    errors = value.pop("_errors", None)
    target = result.get("codex")
    if not isinstance(target, dict):
        target = result["codex"] = {}
    target.update(value)
    if isinstance(identity, str) and len(identity) == 64:
        result.setdefault("quota_identity", {})["codex"] = identity
    if errors:
        result.setdefault("errors", {}).update(errors)
