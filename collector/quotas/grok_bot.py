"""Grok Bot：本周期额度和今年的用量（来自 Tokei App 自带的原生助手）。

macOS 上只用 Tokei App 里授权过的 Grok Bot 账号（App 在设置里授权后留下标记文件，助手凭它读钥匙串）；
没授权或助手不可用时只给历史缓存，后台不试探钥匙串、也不借用 Cursor 的登录。
Cursor 查询时顺手存下的 Grok Bot 额度（同一个缓存位置）会被这里当作兜底读到，所以两者在同一轮里
先 Cursor 后 Grok Bot 一起跑（见 cursor.bundle）。口径见 docs/collector-spec/quota-grok-bot.md。
"""

import json
import os

from . import common, cursor
from . import grok_bot_helper as helper
from ..core import paths

PROVIDER = "grok_bot"
TTL = 300
FALLBACK_TTL = 3600
_SECRETS_MAX_BYTES = common.MAX_RESPONSE_BYTES


def _secrets_path(ctx):
    configured = ctx.env.get("TOKEI_GROK_BOT_SECRETS", "")
    candidates = configured.split(os.pathsep) if configured else []
    candidates.append(os.path.join(paths.home(), "Library", "Application Support", "Grok Bot",
                                   "sand-secrets.json"))
    for candidate in candidates:
        path = paths.expand(candidate)
        if path and os.path.isfile(path):
            return path
    return None


def active_account(ctx):
    """Grok Bot 应用当前登录账号的 ID（64 位十六进制）；只读文件里的账号目录，不读令牌。"""
    path = _secrets_path(ctx)
    if not path:
        return None
    try:
        if os.path.getsize(path) > _SECRETS_MAX_BYTES:
            return None
        outer = common.load_json(path, {})
        encoded = outer.get("cursor-accounts") if isinstance(outer, dict) else None
        if not isinstance(encoded, str) or len(encoded) > _SECRETS_MAX_BYTES:
            return None
        container = json.loads(encoded)
    except (OSError, ValueError, TypeError):
        return None
    if not isinstance(container, dict):
        return None
    active, accounts = container.get("active"), container.get("accounts")
    if not isinstance(active, str) or len(active) != 64 or any(c not in "0123456789abcdef" for c in active):
        return None
    return active if isinstance(accounts, dict) and isinstance(accounts.get(active), dict) else None


# ---------------------------------------------------------------- 换算

def normalize_sand(sand, now, source="cursor-sand-api"):
    """get-sand-usage-status（Cursor 接口或助手结果里的 sandUsage）→ 额度；没有包含额度时返回 {}。"""
    if not isinstance(sand, dict):
        return {}
    used = common.percent(sand.get("usagePercent"))
    if used is None or sand.get("hasNonZeroIncludedLimit") is False:
        return {}
    start, reset = common.epoch(sand.get("currentPeriodStart")), common.epoch(sand.get("nextResetTimestampUtc"))
    minutes = int((reset - start) / 60) if start and reset and reset > start else None
    plan = sand.get("grokPlanLabel") or sand.get("planLabel") or sand.get("plan")
    return {
        "available": True,
        "plan": plan.strip() if isinstance(plan, str) and plan.strip() else None,
        "account": None,
        "windows": [common.window("grok-bot-period", "本周期额度", used, reset, minutes)],
        "details": [],
        "source": source,
        "updated": int(now),
        "stale": False,
    }


def _has_usage(usage, *, requests=True):
    ranges = usage.get("ranges") if isinstance(usage, dict) else None
    return isinstance(ranges, dict) and any(
        isinstance(row, dict) and (common.usage_int(row.get("tokens")) > 0
                                   or (requests and common.usage_int(row.get("requests")) > 0))
        for row in ranges.values())


def _usage_only(updated, source, stale):
    return {"available": False, "plan": None, "account": None, "windows": [], "details": [],
            "source": source, "updated": updated, "stale": stale}


def _usage_from_payload(ctx, payload):
    """助手给的今年用量事件（按事件键去重）→ 逐日用量；“全部”范围其实只到年初。"""
    events = payload.get("usageEventsDisplay")
    if payload.get("usageFetched") is not True or not isinstance(events, list):
        return None
    unique, seen = [], set()
    for event in events:
        if not isinstance(event, dict):
            continue
        try:
            key = helper.event_key(event)
        except (TypeError, ValueError):
            continue
        if key not in seen:
            seen.add(key)
            unique.append(event)
    usage = cursor.usage_from_events(ctx, unique)
    usage["ranges"]["all"]["coverage"] = "本年"
    return usage


def from_payload(ctx, payload, updated=None):
    """助手结果（或单独的 sandUsage）→ 额度 + 用量 + 本次拉取状态。"""
    if not isinstance(payload, dict):
        return {}
    from_helper = "quotaFetched" in payload or "usageFetched" in payload
    updated = updated if updated is not None else ctx.now()
    quota = normalize_sand(payload.get("sandUsage") if from_helper else payload, updated, "grok-bot-api")
    usage = _usage_from_payload(ctx, payload) if from_helper else None
    if _has_usage(usage):
        quota = quota or _usage_only(int(updated), "grok-bot-api", False)
        quota["usage"] = usage
    if quota and from_helper and isinstance(payload.get("usageFetch"), dict):
        quota["usage_fetch"] = payload["usageFetch"]
    return quota


# ---------------------------------------------------------------- 查询

def _usage_only_fallback(now):
    """没有可用额度时，最近一次存下的用量（不论多久以前）也比空着好。"""
    cached = common.latest_cached_quota(PROVIDER, None, now, stale=True)
    usage = cached.get("usage") if isinstance(cached, dict) else None
    if not _has_usage(usage, requests=False):
        return {}
    return dict(_usage_only(cached.get("updated"), "cache", True), usage=usage)


def _use_result(ctx, payload, marker):
    quota = from_payload(ctx, helper.merge_events(ctx, payload), payload.get("updated"))
    if not quota:
        return {}
    if not quota.get("available") and payload.get("quotaFetched") is False:
        # 只有用量事件拉成功：额度沿用上一次的（保留它的抓取时间和过期时刻），换上新用量
        previous = common.cached_quota(PROVIDER, marker, FALLBACK_TTL, ctx.now(), stale=True)
        if previous and previous.get("available"):
            previous["usage"] = quota["usage"]
            if "usage_fetch" in quota:
                previous["usage_fetch"] = quota["usage_fetch"]
            return previous
    common.save_quota(PROVIDER, marker, quota, ctx.now())
    return quota


def native_quota(ctx):
    now = ctx.now()
    fallback = (common.latest_cached_quota(PROVIDER, FALLBACK_TTL, now, stale=True)
                or _usage_only_fallback(now))
    if ctx.env.get("TOKEI_GROK_BOT_HELPER_BLOCKED") == "1":
        return fallback
    account = active_account(ctx)
    generation = helper.authorization_generation(ctx)
    if not account or generation is None:
        # 没授权：只给历史缓存，等用户在设置里主动授权
        return fallback
    marker = common.marker("grok-bot-account-v1", account, generation)
    cached = common.cached_quota(PROVIDER, marker, TTL, now)
    if cached:
        finished = helper.take_result(ctx, marker)
        fresh = _use_result(ctx, finished, marker) if finished is not None else None
        if fresh:
            return fresh
        # 过了一半有效期就在后台先续上，到期时已经有新结果
        if common.cached_quota(PROVIDER, marker, TTL // 2, now) is None:
            helper.start(ctx, marker)
        return cached
    fallback = common.cached_quota(PROVIDER, marker, FALLBACK_TTL, now, stale=True) or fallback
    attempt = common.recent_attempt(PROVIDER, marker, TTL, now)
    if attempt == "empty":
        return {}
    if attempt is None:
        payload = helper.poll(ctx, marker)
        if payload is helper.PENDING:
            return fallback
        if payload is not None:
            quota = _use_result(ctx, payload, marker)
            if quota:
                return quota
            if payload.get("quotaFetched") is True or "quotaFetched" not in payload:
                common.save_attempt(PROVIDER, marker, now, "empty")
                return {}
        common.save_attempt(PROVIDER, marker, now)
    return fallback


def fetch(ctx):
    outcome = cursor._shared(ctx)
    if "grok_bot_quota" in outcome["errors"]:
        raise outcome["errors"]["grok_bot_quota"]
    return outcome["grok_bot"]
