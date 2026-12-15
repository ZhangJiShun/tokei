"""Zed：编辑预测次数、订阅周期、账单状态。口径见 docs/collector-spec/quota-zed.md。"""

import os
from urllib.parse import urlsplit

from . import common

PROVIDER = "zed"
TTL = 300
FALLBACK_TTL = 3600
_OFFICIAL = ("https://zed.dev", "https://staging.zed.dev")
_PLAN_NAMES = {
    "zed_free": "Zed Free", "zed_pro": "Zed Pro", "zed_pro_trial": "Zed Pro Trial",
    "zed_student": "Zed Student", "zed_business": "Zed Business", "student": "Student",
    "vip": "VIP", "zed_vip": "Zed VIP",
}


def connection(settings):
    """Zed 设置里的服务器 → {"service", "api_url"}；自建服务器的地址不合规矩时返回 None。"""
    settings = settings if isinstance(settings, dict) else {}
    credentials = settings.get("credentials_url")
    credentials = credentials.strip() if isinstance(credentials, str) and credentials.strip() else None
    server = settings.get("server_url")
    server = server.strip().rstrip("/") if isinstance(server, str) and server.strip() else "https://zed.dev"
    official = server in _OFFICIAL
    # 自建服务器：凭据地址只能就是这台服务器，否则不把凭据发过去
    if not official and credentials and credentials.rstrip("/") != server:
        return None
    parts = urlsplit(server)
    if (parts.scheme != "https" or not parts.hostname or parts.username or parts.password
            or parts.query or parts.fragment):
        return None
    base = "https://cloud.zed.dev" if official else server
    return {"service": credentials or server, "api_url": base + "/client/users/me"}


def _settings_path(ctx):
    return (common.config_string(ctx, "TOKEI_ZED_SETTINGS", "zed_settings_path")
            or os.path.join(os.path.expanduser("~"), ".config", "zed", "settings.json"))


def plan_name(raw):
    if not isinstance(raw, str) or not raw.strip():
        return None
    value = raw.strip()
    return _PLAN_NAMES.get(value.lower(), " ".join(word.capitalize() for word in value.split("_")))


def _id_text(value):
    return str(value) if isinstance(value, (str, int)) and not isinstance(value, bool) else None


def _dict(value):
    return value if isinstance(value, dict) else {}


def normalize(payload, now):
    if not isinstance(payload, dict):
        return {}
    user, plan = _dict(payload.get("user")), _dict(payload.get("plan"))
    predictions = _dict(_dict(plan.get("usage")).get("edit_predictions"))
    windows = []

    used = max(0.0, common.number(predictions.get("used")) or 0.0)
    limit = predictions.get("limit")
    if isinstance(limit, dict):
        limit = limit.get("limited")
    if isinstance(limit, str) and limit.lower() == "unlimited":
        windows.append(common.window("zed-predictions", "Edit Predictions", 0, detail="Unlimited"))
    else:
        limit = common.number(limit)
        if limit is not None and limit > 0:
            shown = min(used, limit)
            windows.append(common.window("zed-predictions", "Edit Predictions", shown / limit * 100,
                                         detail=f"{int(shown)} / {int(limit)} predictions"))

    now = int(now)
    period = _dict(plan.get("subscription_period"))
    start, end = common.epoch(period.get("started_at")), common.epoch(period.get("ended_at"))
    if start and end and end > start:
        # 订阅周期过了多少，当作“已用”
        windows.append(common.window("zed-cycle", "订阅周期", (now - start) / (end - start) * 100, end,
                                     int((end - start) / 60)))
    if plan.get("has_overdue_invoices") is True:
        windows.append(common.window("zed-overdue", "账单", None, detail="Overdue invoices",
                                     usage_known=False))

    details = []
    name = user.get("name")
    if isinstance(name, str) and name.strip():
        details.append({"label": "账号", "value": name.strip()})
    org_plans = _dict(payload.get("plans_by_organization"))
    default_org = _id_text(payload.get("default_organization_id"))
    plan_names = []
    for org in payload.get("organizations", []):
        if not isinstance(org, dict):
            continue
        org_id = _id_text(org.get("id"))
        org_name = org.get("name")
        org_name = org_name.strip() if isinstance(org_name, str) and org_name.strip() else None
        org_plan = plan_name(org_plans.get(org_id)) if org_id and org_name else None
        if not org_plan:
            continue
        if org_plan not in plan_names:
            plan_names.append(org_plan)
        row = {"label": org_name, "value": org_plan}
        if org_id == default_org:
            row["secondary"] = "当前组织"
        details.append(row)

    return {
        "available": bool(windows or plan or plan_names),
        "plan": " + ".join(plan_names) if plan_names else plan_name(plan.get("plan_v3")),
        "account": user.get("github_login"),
        "windows": windows,
        "details": details,
        "source": "zed-cloud",
        "updated": now,
        "stale": False,
    }


def fetch(ctx):
    if not common.provider_enabled(ctx, PROVIDER):
        return {}
    user_id = common.config_string(ctx, "TOKEI_ZED_USER_ID", "zed_user_id")
    token = common.config_string(ctx, "TOKEI_ZED_ACCESS_TOKEN", "zed_access_token")
    path = _settings_path(ctx)
    server = connection(common.load_json(path, {}) if os.path.isfile(path) else {})
    if not user_id or not token or not server:
        return {}
    marker = common.marker(PROVIDER, user_id, token, server["service"], server["api_url"])
    now = ctx.now()
    cached = common.cached_quota(PROVIDER, marker, TTL, now)
    if cached:
        return cached
    try:
        # Zed Cloud 不收 urllib 默认的 User-Agent
        payload = common.json_request(ctx, server["api_url"], headers={
            "Authorization": f"{user_id} {token}", "User-Agent": "Tokei/1.0"})
        quota = normalize(payload, now)
        common.save_quota(PROVIDER, marker, quota, now)
        return quota
    except Exception:
        fallback = common.cached_quota(PROVIDER, marker, FALLBACK_TTL, now, stale=True)
        if fallback:
            return fallback
        raise
