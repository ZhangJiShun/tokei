"""时间：解析日志时间戳、换成本地日期，以及“今天 / 本周 / 本月……”这些统计范围。"""

from datetime import date, datetime, timedelta

RANGE_KEYS = ("today", "yesterday", "week", "last_week", "month", "year", "all")


def parse_timestamp(text):
    """ISO 时间字符串 → 带时区的 datetime；`Z` 结尾按 UTC。解析不了返回 None。"""
    try:
        return datetime.fromisoformat(text.replace("Z", "+00:00"))
    except Exception:
        return None


def epoch(text):
    parsed = parse_timestamp(text)
    return parsed.timestamp() if parsed is not None else None


def local_day(text):
    """时间字符串 → 本地日期 'YYYY-MM-DD'；解析不了返回 None。"""
    parsed = parse_timestamp(text) if isinstance(text, str) else None
    if parsed is None:
        return None
    try:
        return parsed.astimezone().date().isoformat()
    except (ValueError, OverflowError, OSError):
        return None


class Ranges:
    """一次采集的统计范围（本地时区）。今天也属于本周、本月、今年。"""

    def __init__(self, now=None):
        now = (now or datetime.now()).astimezone()
        self.today = now.date()
        self.yesterday = self.today - timedelta(days=1)
        self.week = self.today - timedelta(days=self.today.weekday())   # 周一
        self.last_week = self.week - timedelta(days=7)
        self.month = self.today.replace(day=1)
        self.year = self.today.replace(month=1, day=1)

    def keys_for(self, day_key):
        """'YYYY-MM-DD' 属于哪些范围；不是合法日期返回空列表。"""
        try:
            d = date.fromisoformat(day_key)
        except (TypeError, ValueError):
            return []
        keys = ["all"]
        if d == self.today:
            keys.append("today")
        if d == self.yesterday:
            keys.append("yesterday")
        if d >= self.week:
            keys.append("week")
        if self.last_week <= d < self.week:
            keys.append("last_week")
        if d >= self.month:
            keys.append("month")
        if d >= self.year:
            keys.append("year")
        return keys
