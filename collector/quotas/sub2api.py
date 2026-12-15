"""Sub2API：自建中转站的订阅额度、限速窗口、余额和用量。口径见 docs/collector-spec/quota-sub2api.md。"""

import ipaddress
import os
import re
from urllib.parse import urlencode, urlsplit, urlunsplit

from . import common

PROVIDER = "sub2api"
TTL = 300
FALLBACK_TTL = 3600
_RATE_MINUTES = {"5h": 300, "1d": 1440, "7d": 10080}
_RATE_TITLES = {"5h": "5h 额度", "1d": "日限额", "7d": "周限额"}
_SUBSCRIPTION_ROWS = (
    ("sub2api-daily", "日额度", "daily", 1440),
    ("sub2api-weekly", "周额度", "weekly", 10080),
    ("sub2api-monthly", "月额度", "monthly", 43200),
)


def timezone_name(ctx):
    """查询用的时区名（IANA）：TZ 环境变量优先，其次 /etc/localtime 指向的时区文件。"""
    configured = ctx.env.get("TZ")
    if configured and configured.strip():
        return configured.strip()
    try:
        target = os.path.realpath("/etc/localtime")
        if "/zoneinfo/" in target:
            return target.split("/zoneinfo/", 1)[1]
    except OSError:
        pass
    zone = ctx.now_datetime().astimezone().tzinfo
    return getattr(zone, "key", None) or ctx.now_datetime().astimezone().tzname() or "UTC"


def usage_url(base_url, zone):
    """站点地址 → 用量接口地址；只收 https，或本机回环地址上的 http。地址不合规矩返回 None。"""
    if not isinstance(base_url, str) or not base_url.strip():
        return None
    parts = urlsplit(base_url.strip())
    if (parts.scheme not in ("https", "http") or not parts.hostname or parts.username
            or parts.password or parts.query or parts.fragment):
        return None
    if parts.scheme == "http":
        try:
            local = ipaddress.ip_address(parts.hostname).is_loopback
        except ValueError:
            local = parts.hostname.lower() == "localhost"
        if not local:
            return None
    path = parts.path.rstrip("/")
    if not re.search(r"/v1(?:/usage)?$", path):
        path += "/v1"
    if not path.endswith("/usage"):
        path += "/usage"
    return urlunsplit((parts.scheme, parts.netloc, path, urlencode({"days": 30, "timezone": zone}), ""))


def _dict(value):
    return value if isinstance(value, dict) else None


def _limit_rows(data, unit):
    """接口里每一种“已用 / 上限”的额度 → (窗口 ID, 标题, 已用, 上限, 分钟数, 重置时刻, 金额单位)。

    订阅制看 subscription 的日 / 周 / 月；没有订阅才看按量额度 quota；速率限制 rate_limits 都列。
    """
    subscription, plain_quota = _dict(data.get("subscription")), _dict(data.get("quota"))
    if subscription:
        for window_id, title, period, minutes in _SUBSCRIPTION_ROWS:
            yield (window_id, title, subscription.get(f"{period}_usage_usd"),
                   subscription.get(f"{period}_limit_usd"), minutes, None, unit)
    elif plain_quota:
        quota_unit = plain_quota["unit"] if isinstance(plain_quota.get("unit"), str) else unit
        yield "sub2api-quota", "额度", plain_quota.get("used"), plain_quota.get("limit"), None, None, quota_unit
    rates = data.get("rate_limits") if isinstance(data.get("rate_limits"), list) else []
    for position, rate in enumerate(rates):
        if isinstance(rate, dict):
            name = str(rate.get("window") or f"rate-{position}")
            key = name.lower()
            yield (f"sub2api-{name}", _RATE_TITLES.get(key, f"{name} 限额"), rate.get("used"),
                   rate.get("limit"), _RATE_MINUTES.get(key), rate.get("reset_at"), unit)


def _windows(data, unit):
    result = []
    for window_id, title, used, limit, minutes, reset, money_unit in _limit_rows(data, unit):
        used, limit = common.number(used), common.number(limit)
        if used is not None and limit is not None and limit > 0:
            detail = f"{common.money(used, money_unit)} / {common.money(limit, money_unit)}"
            result.append(common.window(window_id, title, used / limit * 100, reset, minutes, detail))
    return result


def _count(row, field, period):
    """请求数、token 数：缺失算 0，有值就必须是整数（否则整次结果不可信，按出错处理）。"""
    if row.get(field) is None:
        return 0
    value = common.integer(row.get(field))
    if value is None:
        raise ValueError(f"sub2api {period} usage counts must be integers")
    return value


def _usage_details(usage):
    rows = []
    for period, label in (("today", "今日"), ("total", "累计")):
        row = _dict(usage.get(period))
        if not row:
            continue
        requests, tokens = _count(row, "requests", period), _count(row, "total_tokens", period)
        cost = common.number(row.get("actual_cost")) or 0
        tokens_row = {"label": f"{label} Token", "value": f"{tokens:,}"}
        if cost:
            tokens_row["secondary"] = common.money(cost)
        rows += [{"label": f"{label}请求", "value": f"{requests:,}"}, tokens_row]
    return rows


def normalize(data, now):
    if not isinstance(data, dict) or data.get("isValid") is False:
        return {}
    unit = data["unit"] if isinstance(data.get("unit"), str) else "USD"
    windows = _windows(data, unit)
    details = []
    balance = common.number(data.get("balance"))
    if balance is not None:
        details.append({"label": "余额", "value": common.money(balance, unit)})
    details += _usage_details(data.get("usage") if isinstance(data.get("usage"), dict) else {})
    expires = common.epoch((_dict(data.get("subscription")) or {}).get("expires_at") or data.get("expires_at"))
    if expires:
        details.append({"label": "套餐到期", "value": str(expires)})
    plan = data["planName"] if isinstance(data.get("planName"), str) else None
    return {
        "available": bool(windows or details or plan),
        "plan": plan,
        "account": None,
        "windows": windows,
        "details": details,
        "source": "sub2api",
        "updated": int(now),
        "stale": False,
    }


def fetch(ctx):
    if not common.provider_enabled(ctx, PROVIDER):
        return {}
    api_key = common.config_string(ctx, "SUB2API_API_KEY", "sub2api_api_key")
    base_url = common.config_string(ctx, "SUB2API_BASE_URL", "sub2api_base_url")
    url = usage_url(base_url, timezone_name(ctx)) if base_url else None
    if not api_key or not url:
        return {}
    marker = common.marker(PROVIDER, api_key, url)
    now = ctx.now()
    cached = common.cached_quota(PROVIDER, marker, TTL, now)
    if cached:
        return cached
    try:
        payload = common.json_request(ctx, url, headers={"Authorization": f"Bearer {api_key}"}, timeout=15)
        if isinstance(payload, dict) and payload.get("isValid") is False:
            raise PermissionError("sub2api rejected the API key")
        quota = normalize(payload, now)
        common.save_quota(PROVIDER, marker, quota, now)
        return quota
    except Exception:
        fallback = common.cached_quota(PROVIDER, marker, FALLBACK_TTL, now, stale=True)
        if fallback:
            return fallback
        raise
