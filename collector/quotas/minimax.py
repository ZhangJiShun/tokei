"""MiniMax Token Plan：用用户填写的 Subscription Key 查 5 小时、周、视频额度。

口径见 docs/collector-spec/quota-minimax.md。
"""

from . import common

PROVIDER = "minimax"
TTL = 300
FALLBACK_TTL = 3600
# 每个区域新旧两个入口；中国区和国际区的 Key 不通用
ENDPOINTS = {
    "cn": ("https://www.minimaxi.com/v1/api/openplatform/coding_plan/remains",
           "https://www.minimax.cn/v1/token_plan/remains"),
    "global": ("https://api.minimax.io/v1/api/openplatform/coding_plan/remains",
               "https://www.minimax.io/v1/token_plan/remains"),
}
WRONG_REGION = 1004        # Key 属于另一个区域
UNLIMITED = 3              # *_status == 3：不限量


def _pct_number(value):
    """百分比字段可能是带 % 的字符串。"""
    if isinstance(value, str):
        value = value.strip().rstrip("%").strip()
    return common.number(value)


def window_usage(entry, prefix):
    """(已用百分比, 说明)。同一窗口有几种写法并存，按顺序认：不限量、剩余百分比、已用/总额、次数。"""
    if common.number(entry.get(f"{prefix}_status")) == UNLIMITED:
        return 0.0, "不限量"
    remaining = _pct_number(entry.get(f"{prefix}_remaining_percent"))
    if remaining is not None:
        return 100.0 - remaining, None
    used = _pct_number(entry.get(f"{prefix}_used_percent"))
    if used is not None:
        total = _pct_number(entry.get(f"{prefix}_total_percent"))   # 有加赠时总额大于 100
        return (used / total * 100.0 if total and total > 0 else used), None
    total = common.number(entry.get(f"{prefix}_total_count"))
    left = common.number(entry.get(f"{prefix}_usage_count"))      # 名字叫 usage，实际是剩余次数
    if total and total > 0 and left is not None:
        used = max(0.0, total - left)
        return used / total * 100.0, f"{int(used):,}/{int(total):,} 次"
    return None, None


def _reset(entry, end_key, remains_key, now):
    reset = common.epoch(entry.get(end_key))
    if reset:
        return reset
    remains = common.number(entry.get(remains_key))   # 毫秒
    return int(now + remains / 1000.0) if remains and remains > 0 else None


def status_code(payload):
    base = payload.get("base_resp") if isinstance(payload, dict) else None
    code = common.number(base.get("status_code")) if isinstance(base, dict) else None
    return int(code) if code is not None else None


def _is_video(entry):
    return "video" in str(entry.get("model_name") or "").lower()


def _text_entry(entries):
    """文本额度那一条：名为 general 的，没有就第一条非视频的。"""
    named = [item for item in entries if item.get("model_name") == "general"]
    others = [item for item in entries if not _is_video(item)]
    return (named or others or [None])[0]


def _video_entry(entries):
    """视频额度那一条：第一条本周期总次数大于 0 的视频模型。"""
    return next((item for item in entries if _is_video(item)
                 and (common.number(item.get("current_interval_total_count")) or 0) > 0), None)


# 界面上的每一行：(窗口 ID, 标题, 窗口分钟数, 从哪一条读, 字段前缀, 重置时刻字段, 剩余毫秒字段)
_WINDOWS = (
    ("minimax-5h", "5小时额度", 300, _text_entry, "current_interval", "end_time", "remains_time"),
    ("minimax-weekly", "周额度", 10080, _text_entry, "current_weekly", "weekly_end_time", "weekly_remains_time"),
    ("minimax-video", "视频额度", None, _video_entry, "current_interval", "end_time", "remains_time"),
)


def normalize(payload, now, region):
    now = int(now)
    raw = payload.get("model_remains") if isinstance(payload, dict) else None
    entries = [item for item in raw or [] if isinstance(item, dict)]
    windows = []
    for window_id, title, minutes, pick, prefix, end_key, remains_key in _WINDOWS:
        entry = pick(entries)
        used, detail = window_usage(entry, prefix) if entry else (None, None)
        if used is not None:
            windows.append(common.window(window_id, title, used, _reset(entry, end_key, remains_key, now),
                                         minutes, detail))
    return {
        "available": bool(windows),
        "plan": "Token Plan" if windows else None,
        "account": None,
        "windows": windows,
        "details": [],
        "source": "minimax-api",
        "region": region,
        "updated": now,
        "stale": False,
    }


def _regions(ctx, now):
    configured = (common.config_string(ctx, "TOKEI_MINIMAX_REGION", "minimax_region") or "").lower()
    if configured in ENDPOINTS:
        return (configured,)
    # 上次查通的区域先试，省掉一次注定换区的请求
    last = common.latest_cached_quota(PROVIDER, None, now) or {}
    return ("global", "cn") if last.get("region") == "global" else ("cn", "global")


def _request(ctx, api_key, region):
    """新旧入口依次试：HTTP 错误码或不是 JSON 换下一个，网络不通直接抛出。"""
    last_error = None
    for url in ENDPOINTS[region]:
        try:
            return common.json_request(ctx, url, headers={"Authorization": f"Bearer {api_key}"}, timeout=8)
        except (RuntimeError, ValueError) as error:
            last_error = error
    raise last_error or RuntimeError("MiniMax quota endpoint unavailable")


def fetch(ctx):
    if not common.provider_enabled(ctx, PROVIDER):
        return {}
    api_key = common.config_string(ctx, "TOKEI_MINIMAX_API_KEY", "minimax_api_key")
    if not api_key:
        return {}
    marker = common.marker("minimax-remains-v1", api_key)
    now = ctx.now()
    cached = common.cached_quota(PROVIDER, marker, TTL, now)
    if cached:
        return cached
    fallback = common.cached_quota(PROVIDER, marker, FALLBACK_TTL, now, stale=True)
    # 失败或查空后也按 TTL 节流：Key 填错时不每轮都去敲接口
    if common.recent_attempt(PROVIDER, marker, TTL, now):
        return fallback or {}
    try:
        for region in _regions(ctx, now):
            payload = _request(ctx, api_key, region)
            code = status_code(payload)
            if code == WRONG_REGION:
                continue
            if code not in (None, 0):
                raise RuntimeError(f"MiniMax quota error {code}")
            quota = normalize(payload, now, region)
            if not quota["available"]:
                common.save_attempt(PROVIDER, marker, now, result="empty")
                return fallback or {}
            common.save_quota(PROVIDER, marker, quota, now)
            return quota
        raise PermissionError("MiniMax rejected the Token Plan key")
    except Exception:
        common.save_attempt(PROVIDER, marker, now)
        if fallback:
            return fallback
        raise
