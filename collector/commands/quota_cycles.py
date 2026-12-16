"""额度周期：锚点记录与切周期。一个周期 = 两次「余量 100%」之间，起点取重置时刻往前一周或一个日历月。

重置时刻会不定期重锚（观测到的间隔有 0.75 / 2.1 / 7.0 天），历史边界推不出来，只能观测一次记一次，
记在 ~/.tokei/quota_cycles.json。规格见 docs/collector-spec/commands.md 第 6 节。
"""

import calendar
import json
import math
import os
from datetime import datetime

from ..core import paths
from ..quotas import common

WEEK_SECONDS = 7 * 24 * 3600
CYCLE_HISTORY = 52
JITTER = 120
MIN_USED_PCT = 2
# 有周额度周期的三个工具 → 日表里的短键
QUOTA_TOOLS = (("claude", "c"), ("codex", "x"), ("grok", "g"))
CLAUDE_ACCOUNT_PREFIX = "claude@"
ANTIGRAVITY_WINDOWS = (("gemini-5h", "Gemini 5h", 300), ("gemini-weekly", "Gemini 周", 10080),
                       ("3p-5h", "Claude/GPT 5h", 300), ("3p-weekly", "Claude/GPT 周", 10080))
ANTIGRAVITY_ARGON = ("gemini-argon-weekly", "Gemini 4 Argon 周", 10080)
FALLBACK_TTL = 3600


class AnchorReadError(ValueError):
    """周期历史读不出来：不要覆盖原文件。"""


def anchor_file():
    return os.path.join(paths.user_dir(), "quota_cycles.json")


def history_file():
    return os.path.join(paths.user_dir(), "quota_history.json")


def antigravity_windows():
    """有周窗口的 Antigravity 额度（键带 antigravity- 前缀）。"""
    return [("antigravity-" + key, title, "week")
            for key, title, minutes in (*ANTIGRAVITY_WINDOWS, ANTIGRAVITY_ARGON) if minutes == 10080]


class AnchorLock:
    """主刷新和详情采集会同时更新同一份历史，读改写必须串行（独立进程也一样）。"""

    def __enter__(self):
        self.fd = None
        try:
            import fcntl
            path = anchor_file() + ".lock"
            os.makedirs(os.path.dirname(path), exist_ok=True)
            self.fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
            fcntl.flock(self.fd, fcntl.LOCK_EX)
        except (ImportError, OSError):
            pass   # Windows 或目录不可写：不加锁照常算
        return self

    def __exit__(self, *exc):
        if self.fd is not None:
            try:
                import fcntl
                fcntl.flock(self.fd, fcntl.LOCK_UN)
            finally:
                os.close(self.fd)


def load_anchors():
    try:
        with open(anchor_file(), "r", encoding="utf-8") as handle:
            data = json.load(handle)
    except FileNotFoundError:
        return {}
    except (OSError, ValueError):
        raise AnchorReadError("额度周期历史读不出来，原文件保持不动") from None
    anchors = data.get("anchors") if isinstance(data, dict) else None
    return anchors if isinstance(anchors, dict) else {}


def save_anchors(anchors):
    try:
        common.write_json(anchor_file(), {"anchors": anchors})
    except OSError:
        pass


def record_anchor(anchors, tool, reset, used, now, confirmed_reset=False, window="week"):
    """记下一次额度读数。同一个锚点只留一条，used 取见过的最大值。返回有没有变。

    空闲的窗口 reset 会一直往后漂，那不是真周期：只有消耗达到阈值、或「旧窗口有消耗后回到 0% 并且
    reset 前移到新窗口」才确认这是一次重置。"""
    window = window if window in ("week", "month") else "week"
    used = float(used or 0)
    rows = anchors.setdefault(tool, [])
    pruned = False
    if used >= MIN_USED_PCT and reset > now:
        kept = [row for row in rows
                if not (row.get("window", "week") == window
                        and int(row.get("reset", 0)) > reset + JITTER
                        and row.get("max_used", 0) < MIN_USED_PCT
                        and int(row.get("first_seen", 0)) <= now)]
        if len(kept) != len(rows):
            rows[:] = kept
            pruned = True
    previous = [row for row in rows if int(row.get("reset", 0)) < reset - JITTER]
    latest_previous = max(previous, key=lambda row: int(row.get("reset", 0)), default=None)
    confirmed_reset = bool(confirmed_reset or used >= MIN_USED_PCT
                           or (latest_previous and latest_previous.get("max_used", 0) >= MIN_USED_PCT))
    for row in rows:
        if row.get("window", "week") == window and abs(int(row.get("reset", 0)) - reset) <= JITTER:
            changed = pruned or (row.get("window") != window or used > row.get("max_used", 0)
                                 or now > row.get("last_seen", 0)
                                 or (confirmed_reset and not row.get("confirmed_reset")))
            row["window"] = window
            row["max_used"] = max(row.get("max_used", 0), used)
            row["last_seen"] = max(row.get("last_seen", 0), now)
            if confirmed_reset:
                row["confirmed_reset"] = True
            return changed
    row = {"reset": reset, "first_seen": now, "last_seen": now, "max_used": used, "window": window}
    if confirmed_reset:
        row["confirmed_reset"] = True
    rows.append(row)
    return True


def merge_anchors(anchors, incoming):
    """把对端快照里的锚点并进内存表——只为渲染，不回写自己的账。"""
    known = {tool for tool, _key in QUOTA_TOOLS}
    for tool, rows in (incoming or {}).items():
        if tool not in known or not isinstance(rows, list):
            continue
        for row in rows:
            if not isinstance(row, dict):
                continue
            reset, used, seen = row.get("reset"), row.get("max_used"), row.get("last_seen")
            if not isinstance(reset, (int, float)) or reset <= 0:
                continue
            record_anchor(anchors, tool, int(reset), used if isinstance(used, (int, float)) else 0,
                          int(seen) if isinstance(seen, (int, float)) else 0,
                          confirmed_reset=row.get("confirmed_reset") is True,
                          window=row.get("window", "week") if row.get("window") in ("week", "month") else "week")
    return anchors


def cycle_start(reset, window="week"):
    """按窗口回推起点：月窗口保留本地时刻，超出上个月的日子取月末。"""
    if window != "month":
        return reset - WEEK_SECONDS
    local = datetime.fromtimestamp(reset)
    year, month = (local.year, local.month - 1) if local.month > 1 else (local.year - 1, 12)
    day = min(local.day, calendar.monthrange(year, month)[1])
    return int(local.replace(year=year, month=month, day=day).timestamp())


def antigravity_cycle_rows(rows, active_reset, now):
    """挑出 Antigravity 要展示的周边界；原始观测留在磁盘上。"""
    result = []
    previous_used = None
    for row in rows:
        reset = int(row["reset"])
        if active_reset is not None:
            if abs(reset - active_reset) <= JITTER:
                result.append(dict(row, confirmed_reset=True, reset=reset if reset > now else active_reset))
                break
            if reset > active_reset:
                break
        if row.get("max_used", 0) > 0:
            previous_used = row
        elif (previous_used and 0 < previous_used.get("first_seen", 0) <= row.get("first_seen", 0)
              <= row.get("last_seen", 0) < previous_used.get("last_seen", 0)):
            continue   # 同一个有消耗的周两侧都观测到过，中间这个空窗口切不开那一周
        result.append(row)
    return result


def anchor_cycles(anchors, tool, limit, now, *, active_reset=None):
    """→ [(起, 止, 最大已用%, 是否进行中, 窗口)]，最新的排最前。按 reset 排序而不是按观测顺序。"""
    rows = sorted(anchors.get(tool) or [], key=lambda r: int(r.get("reset", 0)))
    if tool.startswith("antigravity-"):
        rows = antigravity_cycle_rows(rows, active_reset, now)
    rows = [row for row in rows
            if row.get("max_used", 0) >= MIN_USED_PCT or row.get("confirmed_reset") is True] or rows[-1:]
    starts = []
    for index, row in enumerate(rows):
        start = cycle_start(int(row["reset"]), row.get("window", "week"))
        if index > 0 and row.get("window") == "month":
            previous = rows[index - 1]
            previous_reset = int(previous["reset"])
            if previous.get("window") == "month" and abs(previous_reset - start) <= 3 * 86400:
                start = previous_reset
        starts.append(start)
    cycles = []
    for index, row in enumerate(rows):
        reset = int(row["reset"])
        window = "month" if row.get("window") == "month" else "week"
        start = starts[index]
        end = min(reset, starts[index + 1]) if index + 1 < len(rows) else reset
        if end > start:
            current = index + 1 == len(rows) and reset > now
            cycles.append((start, end, row.get("max_used", 0), current, window))
    return cycles[-limit:][::-1]


def adopt_legacy_claude_anchors(anchors, accounts):
    """分账号之前记下的混合 claude 周期，按「每周几点重置」认领给对应账号（只在内存里并入）。"""
    phases = {}
    for account in accounts:
        reset = account.get("q7_reset")
        if isinstance(reset, (int, float)) and reset > 0:
            phases[CLAUDE_ACCOUNT_PREFIX + account["org"]] = int(reset)
    for row in anchors.get("claude") or []:
        reset = int(row.get("reset", 0))
        owners = [tool for tool, base in phases.items()
                  if min((reset - base) % WEEK_SECONDS, (base - reset) % WEEK_SECONDS) <= JITTER]
        if len(owners) != 1:
            continue
        mine = anchors.setdefault(owners[0], [])
        if not any(abs(int(r.get("reset", 0)) - reset) <= JITTER for r in mine):
            mine.append(dict(row))


def load_history_points():
    try:
        with open(history_file(), "r", encoding="utf-8") as handle:
            data = json.load(handle)
        if isinstance(data, dict) and data.get("version") == 1 and isinstance(data.get("points"), list):
            return data["points"]
    except (OSError, ValueError):
        pass
    return []


def reconcile_peaks(anchors, boundaries, now):
    """用已有的分钟快照补齐漏采的历史峰值，只抬高已知周期，不推测缺失读数。"""
    points = load_history_points()
    if not points:
        return False
    tool_samples = {}
    for point in points:
        if not isinstance(point, dict):
            continue
        timestamp = point.get("timestamp")
        if type(timestamp) not in (int, float) or not math.isfinite(timestamp):
            continue
        for base_tool, field in (("claude", "claudeWeekRemaining"), ("codex", "codexWeekRemaining")):
            remaining = point.get(field)
            if (type(remaining) not in (int, float) or not math.isfinite(remaining)
                    or not 0 <= remaining <= 100):
                continue
            target = base_tool
            if base_tool == "claude":
                org = point.get("claudeOrg")
                if isinstance(org, str) and org:
                    target = CLAUDE_ACCOUNT_PREFIX + org
            tool_samples.setdefault(target, []).append((timestamp, 100 - remaining))
    dirty = False
    for tool, samples in tool_samples.items():
        for start, end, _used, _current, window in anchor_cycles(boundaries, tool, CYCLE_HISTORY, now):
            if window != "week":
                continue
            reset = start + WEEK_SECONDS
            own = next((row for row in anchors.get(tool, []) if abs(int(row["reset"]) - reset) <= JITTER), None)
            if own is None:
                continue
            first_seen = own.get("first_seen")
            observed_start = (max(start, first_seen)
                              if type(first_seen) in (int, float) and math.isfinite(first_seen) else start)
            observed = [(t, used) for t, used in samples if observed_start <= t < min(end, now + 1)]
            if not observed:
                continue
            peak = max(used for _t, used in observed)
            if peak > own.get("max_used", 0):
                own["max_used"] = peak
                own["last_seen"] = max(own.get("last_seen", 0), max(t for t, _u in observed))
                dirty = True
    return dirty
