"""Z.ai / 智谱 GLM Coding Plan：额度窗口、MCP 次数、账户余额（国内站）和近 30 天模型用量。

口径见 docs/collector-spec/quota-zai.md。
"""

import sys
from datetime import datetime, timedelta
from urllib.parse import parse_qsl, urlencode, urlsplit, urlunsplit

from . import common
from ..core.timeutil import Ranges

PROVIDER = "zai"
TTL = 300
FALLBACK_TTL = 3600
COVERAGE = "近30天"
_BASES = {"global": "https://api.z.ai", "bigmodel-cn": "https://open.bigmodel.cn"}
_BALANCE_URL = "https://www.bigmodel.cn/api/biz/account/query-customer-account-report"
_LIMIT_TYPES = ("TOKENS_LIMIT", "CREDIT_LIMIT", "TIME_LIMIT")
# 接口里 unit 的取值 → 每个单位多少分钟（1 天、3 小时、5 分钟、6 周）
_UNIT_MINUTES = {1: 1440, 3: 60, 5: 1, 6: 10080}
_PLAN_KEYS = ("planName", "plan", "plan_type", "packageName", "level")


def quota_url(base, scope):
    url = base + "/api/monitor/usage/quota/limit"
    if scope != "team":
        return url
    parts = urlsplit(url)
    query = [(k, v) for k, v in parse_qsl(parts.query, keep_blank_values=True) if k != "type"]
    query.append(("type", "2"))
    return urlunsplit((parts.scheme, parts.netloc, parts.path, urlencode(query), parts.fragment))


def model_usage_url(base, scope, now):
    """近 30 天（从 30 天前零点到当前小时末）的逐小时模型用量。now 是带时区的本地时间。"""
    start = (now - timedelta(days=30)).replace(hour=0, minute=0, second=0, microsecond=0)
    end = now.replace(minute=59, second=59, microsecond=0)
    query = {"startTime": start.strftime("%Y-%m-%d %H:%M:%S"), "endTime": end.strftime("%Y-%m-%d %H:%M:%S")}
    if scope == "team":
        query["type"] = "3"
    return base.rstrip("/") + "/api/monitor/usage/model-usage?" + urlencode(query)


def _ok(payload):
    return (isinstance(payload, dict) and payload.get("success") is True
            and common.number(payload.get("code")) == 200)


def model_usage(payload, ranges):
    """逐小时、逐模型的 token 数 → 按本地日期汇总，再算七个范围。"""
    if not _ok(payload):
        return common.usage_from_days({}, ranges, limited_coverage=COVERAGE)
    data = payload["data"] if isinstance(payload.get("data"), dict) else {}
    labels = data.get("x_time") if isinstance(data.get("x_time"), list) else []
    series = data.get("modelDataList") if isinstance(data.get("modelDataList"), list) else []
    moments = []
    for label in labels:
        try:
            moments.append(datetime.fromisoformat(label).astimezone() if isinstance(label, str) else None)
        except ValueError:
            moments.append(None)
    days = {}
    for item in series:
        if not isinstance(item, dict):
            continue
        name = item.get("modelName")
        name = name.strip() if isinstance(name, str) and name.strip() else "unknown"
        values = item.get("tokensUsage") if isinstance(item.get("tokensUsage"), list) else []
        for index, moment in enumerate(moments):
            if moment is None or index >= len(values):
                continue
            tokens = common.usage_int(values[index])
            if tokens <= 0:
                continue
            day = days.setdefault(moment.date().isoformat(), {
                "tokens": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "reason": 0, "cost": 0.0,
                "requests": 0, "models": {}, "hours": [0] * 24})
            day["tokens"] += tokens
            day["hours"][moment.hour] += tokens
            day["models"].setdefault(name, {"tokens": 0})["tokens"] += tokens
    return common.usage_from_days(days, ranges, limited_coverage=COVERAGE)


def _limit(raw):
    """一条限额 → 规整后的字典；类型不认识或缺单位、数量、百分比时返回 None。"""
    if not isinstance(raw, dict) or raw.get("type") not in _LIMIT_TYPES:
        return None
    unit, count = common.integer(raw.get("unit")), common.integer(raw.get("number"))
    pct = common.percent(common.integer(raw.get("percentage")))
    if unit is None or count is None or pct is None:
        return None
    total = common.number(raw.get("usage"))
    current = common.number(raw.get("currentValue"))
    remaining = common.number(raw.get("remaining"))
    # 给了总量时用实际数字重算百分比，比接口取整过的 percentage 准
    if total is not None and total > 0:
        used = None
        if remaining is not None:
            used = max(total - remaining, current if current is not None else total - remaining)
        elif current is not None:
            used = current
        if used is not None:
            pct = common.percent(max(0, min(total, used)) / total * 100)
    minutes = count * _UNIT_MINUTES[unit] if count > 0 and unit in _UNIT_MINUTES else None
    if raw.get("type") == "TIME_LIMIT" and unit == 5 and count == 1:
        minutes = 30 * 24 * 60   # MCP 次数按月算
    return {
        "type": raw.get("type"), "usage": total, "remaining": remaining, "percent": pct,
        "minutes": minutes, "reset": common.epoch(raw.get("nextResetTime")),
        "details": raw.get("usageDetails") if isinstance(raw.get("usageDetails"), list) else [],
    }


def _limit_text(limit):
    parts = []
    if limit["usage"] is not None:
        parts.append(f"{limit['usage']:g} limit")
    if limit["remaining"] is not None:
        parts.append(f"{limit['remaining']:g} remaining")
    return " · ".join(parts) or None


def _window(window_id, title, limit):
    return common.window(window_id, title, limit["percent"], limit["reset"], limit["minutes"], _limit_text(limit))


def _balance_row(balance):
    if not isinstance(balance, dict) or balance.get("success") is not True:
        return None
    data = balance["data"] if isinstance(balance.get("data"), dict) else {}
    available = common.number(data.get("availableBalance"))
    amount = available if available is not None else common.number(data.get("balance"))
    if amount is None:
        return None
    notes = []
    for key, label in (("rechargeAmount", "recharged"), ("giveAmount", "granted"),
                       ("totalSpendAmount", "spent")):
        value = common.number(data.get(key))
        if value is not None and (key != "giveAmount" or value > 0):
            notes.append(f"{label} ¥{value:.2f}")
    row = {"label": "Account balance", "value": f"¥{amount:.2f}"}
    if notes:
        row["secondary"] = " · ".join(notes)
    return row


def normalize(payload, now, *, region="global", balance=None):
    if not _ok(payload):
        return {}
    data = payload["data"] if isinstance(payload.get("data"), dict) else {}
    limits = [item for item in map(_limit, data.get("limits", [])) if item]
    # token / 积分类限额按窗口从短到长：最短的是会话额度，最长的是周期额度
    token_limits = sorted((item for item in limits if item["type"] != "TIME_LIMIT"),
                          key=lambda item: item["minutes"] or sys.maxsize)
    time_limits = [item for item in limits if item["type"] == "TIME_LIMIT"]
    period = token_limits[-1] if token_limits else None
    session = token_limits[0] if len(token_limits) >= 2 else None
    mcp = time_limits[-1] if time_limits else None

    windows = []
    primary = session or period or mcp
    if primary:
        windows.append(_window("zai-primary", "会话额度" if session else "额度", primary))
    if session and period:
        windows.append(_window("zai-secondary", "周期额度", period))
    if mcp and (period or session):
        windows.append(_window("zai-mcp", "MCP", mcp))

    details = []
    if period:
        label = "Credit quota" if period["type"] == "CREDIT_LIMIT" else "Token quota"
        details.append({"label": label, "value": f"{period['percent']:g}% used", "secondary": _limit_text(period)})
    if session:
        label = "Session credit quota" if session["type"] == "CREDIT_LIMIT" else "Session token quota"
        details.append({"label": label, "value": f"{session['percent']:g}% used",
                        "secondary": _limit_text(session)})
    if mcp:
        details.append({"label": "MCP quota", "value": f"{mcp['percent']:g}% used", "secondary": _limit_text(mcp)})
        for item in mcp["details"][:20]:
            if isinstance(item, dict) and isinstance(item.get("modelCode"), str):
                value = common.number(item.get("usage"))
                if value is not None and value >= 0:
                    details.append({"label": item["modelCode"], "value": f"{int(value):,}"})
    if region == "bigmodel-cn":
        row = _balance_row(balance)
        if row:
            details.append(row)

    plan = next((data[key].strip() for key in _PLAN_KEYS
                 if isinstance(data.get(key), str) and data[key].strip()), None)
    return {
        "available": bool(windows or details or plan),
        "plan": plan,
        "account": None,
        "windows": windows,
        "details": details,
        "source": "zai-api",
        "updated": int(now),
        "stale": False,
    }


def fetch(ctx):
    if not common.provider_enabled(ctx, PROVIDER):
        return {}
    region = (common.config_string(ctx, "Z_AI_REGION", "zai_region") or "global").lower()
    scope = (common.config_string(ctx, "Z_AI_USAGE_SCOPE", "zai_usage_scope") or "personal").lower()
    if region not in _BASES or scope not in ("personal", "team"):
        return {}
    api_key = common.config_string(ctx, "Z_AI_API_KEY", "zai_api_key")
    if not api_key and region == "bigmodel-cn":
        api_key = common.config_string(ctx, "BIGMODEL_API_KEY", "zai_api_key")
    organization = common.config_string(ctx, "Z_AI_ORGANIZATION", "zai_organization")
    project = common.config_string(ctx, "Z_AI_PROJECT", "zai_project")
    if not api_key or (scope == "team" and (not organization or not project)):
        return {}
    base = _BASES[region]
    limits_url = quota_url(base, scope)
    marker = common.marker("zai-usage-v1", api_key, region, scope, organization, project, limits_url)
    now = ctx.now()
    cached = common.cached_quota(PROVIDER, marker, TTL, now)
    if cached:
        return cached
    headers = {"Authorization": f"Bearer {api_key}"}
    if scope == "team":
        headers["Bigmodel-Organization"] = organization
        headers["Bigmodel-Project"] = project
    local_now = ctx.now_datetime()
    ranges = Ranges(local_now)
    try:
        payload = common.json_request(ctx, limits_url, headers=headers)
        balance = None
        if region == "bigmodel-cn":
            try:
                balance = common.json_request(ctx, _BALANCE_URL, headers=headers, timeout=5)
            except Exception:
                pass   # 余额只是附加信息
        quota = normalize(payload, now, region=region, balance=balance)
        try:
            usage_payload = common.json_request(ctx, model_usage_url(base, scope, local_now.astimezone()),
                                                headers=headers, timeout=15, max_bytes=8 * 1024 * 1024)
            quota["usage"] = model_usage(usage_payload, ranges)
        except Exception:
            quota["usage"] = common.usage_from_days({}, ranges, limited_coverage=COVERAGE)
        common.save_quota(PROVIDER, marker, quota, now)
        return quota
    except Exception:
        fallback = common.cached_quota(PROVIDER, marker, FALLBACK_TTL, now, stale=True)
        if fallback:
            return fallback
        raise
