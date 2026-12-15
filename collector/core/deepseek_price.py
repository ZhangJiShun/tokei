"""DeepSeek 官方直连的人民币价（每百万 token），按调用时刻分新旧价、峰谷时段。

来源：https://api-docs.deepseek.com/zh-cn/quick_start/pricing/
- 2026-08-16 16:00 UTC 之前是旧价，不分时段；
- 之后工作日 UTC 1–4 点、6–10 点（北京时间 9–12 点、14–18 点）是高峰价，其余是低谷价；
- Flash 在 2026-09-10 04:00 UTC 起降价，Pro 不变。
"""

from datetime import datetime, timezone

NEW_PRICING_START = datetime(2026, 8, 16, 16, tzinfo=timezone.utc)
FLASH_CUT_START = datetime(2026, 9, 10, 4, tzinfo=timezone.utc)

LEGACY = {
    "deepseek-v4-pro": {"in": 3.0, "out": 6.0, "cache_read": 0.025, "cache_write": 0.0},
    "deepseek-v4-flash": {"in": 1.0, "out": 2.0, "cache_read": 0.02, "cache_write": 0.0},
}
CURRENT = {
    "deepseek-v4-pro": {
        "off_peak": {"in": 4.5, "out": 13.5, "cache_read": 0.15, "cache_write": 0.0},
        "peak": {"in": 9.0, "out": 27.0, "cache_read": 0.30, "cache_write": 0.0},
    },
    "deepseek-v4-flash": {
        "off_peak": {"in": 1.5, "out": 4.5, "cache_read": 0.05, "cache_write": 0.0},
        "peak": {"in": 3.0, "out": 9.0, "cache_read": 0.10, "cache_write": 0.0},
    },
}
FLASH_CUT = {
    "off_peak": {"in": 1.0, "out": 4.0, "cache_read": 0.02, "cache_write": 0.0},
    "peak": {"in": 2.0, "out": 8.0, "cache_read": 0.04, "cache_write": 0.0},
}
_PRO = ("deepseek-v4-pro", "deepseek-v4-pro-0813")
_FLASH = ("deepseek-v4-flash", "deepseek-v4-flash-0731", "deepseek-v4-flash-vision-exp", "deepseek-flash",
          "deepseek-v4.1-flash")


def official_model(model, book):
    """日志里的模型名 → 官方价表里的型号；不是官方价表里的型号返回 None。"""
    bare = (book.normalize(model) or "").rsplit("/", 1)[-1]
    if bare in _PRO:
        return "deepseek-v4-pro"
    if bare in _FLASH:
        return "deepseek-v4-flash"
    return None


def official_price(model, at, book):
    """调用时刻 at（带时区的 datetime，或秒 / 毫秒时间戳）的人民币单价；不适用返回 None。"""
    model_id = official_model(model, book)
    if model_id is None:
        return None
    if isinstance(at, datetime):
        when = at.replace(tzinfo=timezone.utc) if at.tzinfo is None else at.astimezone(timezone.utc)
    elif isinstance(at, (int, float)) and not isinstance(at, bool):
        seconds = float(at) / 1000 if abs(float(at)) >= 100_000_000_000 else float(at)
        try:
            when = datetime.fromtimestamp(seconds, tz=timezone.utc)
        except (OSError, OverflowError, ValueError):
            return None
    else:
        return None
    if when < NEW_PRICING_START:
        price = LEGACY.get(model_id)
        return dict(price) if price else None
    peak = when.weekday() < 5 and (1 <= when.hour < 4 or 6 <= when.hour < 10)
    schedule = FLASH_CUT if model_id == "deepseek-v4-flash" and when >= FLASH_CUT_START else CURRENT[model_id]
    return dict(schedule["peak" if peak else "off_peak"])
