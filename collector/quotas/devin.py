"""Devin（原 Windsurf 编辑器）：读桌面端启动时存进本机数据库的套餐快照，不联网、不用凭据。

口径见 docs/collector-spec/quota-devin.md。
"""

import json
import os
import sqlite3
from datetime import datetime
from pathlib import Path

from . import common
from ..core import paths

PROVIDER = "devin"
FRESH = 10 * 60                # 启动后 10 分钟内算实时读数，之后标“已过期”
MAX_AGE = 24 * 60 * 60         # 超过一天没重启，这份快照不再展示
_DB = os.path.join("User", "globalStorage", "state.vscdb")
# 新旧两版桌面端存套餐的键；先找到哪一版就用哪一版
_PLAN_KEYS = ("windsurf.reactSettings.cachedPlanInfoData%", "windsurf.settings.cachedPlanInfo%")
_STAMP = "%Y%m%dT%H%M%S"


def support_dirs():
    """改名前装过 Windsurf 的机器留下 Windsurf/，新装的是 Devin/。"""
    library = os.path.join(paths.home(), "Library", "Application Support")
    return paths.candidates("TOKEI_DEVIN_SUPPORT", os.path.join(library, "Devin"),
                            os.path.join(library, "Windsurf"))


def _newest_support_dir():
    best = None
    for root in support_dirs():
        if not os.path.isfile(os.path.join(root, _DB)):
            continue
        try:
            stamp = os.path.getmtime(root)
        except OSError:
            stamp = 0.0
        if best is None or stamp > best[0]:
            best = (stamp, root)
    return best[1] if best else None


def last_launch(support):
    """logs/ 下每次启动建一个以本地启动时刻命名的目录（20260914T092003）；取最新的一个。

    用目录名而不用修改时间：会话中途新建日志文件会把目录修改时间往后推。
    """
    folder = os.path.join(support, "logs")
    try:
        names = os.listdir(folder)
    except OSError:
        return None
    newest = None
    for name in names:
        if len(name) != 15 or not os.path.isdir(os.path.join(folder, name)):
            continue
        try:
            moment = datetime.strptime(name, _STAMP)
        except ValueError:
            continue
        if moment.strftime(_STAMP) != name:
            continue
        moment = moment.astimezone()
        if newest is None or moment > newest:
            newest = moment
    return newest


def _try_open(uri):
    conn = sqlite3.connect(uri, uri=True, timeout=1)
    try:
        conn.execute("SELECT 1")
    except BaseException:
        conn.close()
        raise
    return conn


def _open_readonly(path):
    """只读打开；WAL 库的侧车已被清掉（主库已含全部数据）时改用 immutable 打开。"""
    uri = Path(path).resolve().as_uri() + "?mode=ro"
    try:
        return _try_open(uri)
    except sqlite3.OperationalError:
        try:
            pending = os.path.getsize(str(path) + "-wal") > 0
        except OSError:
            pending = False
        if pending:
            raise
        return _try_open(uri + "&immutable=1")


def read_plan(db_path):
    """(套餐, 本机账号数)。登录过几个账号就有几行，取订阅结束时间最远的一行。"""
    conn = None
    rows = []
    try:
        conn = _open_readonly(db_path)
        conn.execute("PRAGMA query_only=ON")
        for pattern in _PLAN_KEYS:
            rows = list(conn.execute("SELECT key, value FROM ItemTable WHERE key LIKE ?", (pattern,)))
            if rows:
                break
    except Exception:
        return None, 0
    finally:
        if conn is not None:
            conn.close()
    best, count = None, 0
    for _key, value in rows:
        if isinstance(value, (bytes, bytearray)):
            try:
                value = bytes(value).decode("utf-8")
            except UnicodeDecodeError:
                continue
        try:
            plan = json.loads(value)
        except (TypeError, ValueError):
            continue
        if not isinstance(plan, dict):
            continue
        count += 1
        end = common.number(plan.get("endTimestamp")) or 0.0
        if best is None or end > best[0]:
            best = (end, plan)
    return (best[1] if best else None), count


def _num(plan, field):
    """布尔不当数字（hideDailyQuota 之类的 True 不能读成 1）。"""
    value = plan.get(field)
    return None if isinstance(value, bool) else common.number(value)


def normalize(plan, launched_at, now, accounts=1):
    """快照的落款是那次启动的时刻；没有可信落款就不展示。"""
    now = int(now)
    launched = int(launched_at.timestamp()) if launched_at is not None else None
    if launched is None or launched > now:
        return {}
    if now - launched > MAX_AGE:
        return {"status": "cache_expired", "source": "devin-app-cache", "updated": launched}

    windows = []
    for field, reset_field, hide_field, window_id, title, minutes in (
            ("dailyRemainingPercent", "dailyResetAtUnix", "hideDailyQuota", "devin-daily", "日额度", 1440),
            ("weeklyRemainingPercent", "weeklyResetAtUnix", "hideWeeklyQuota", "devin-weekly", "周额度", 10080)):
        if plan.get(hide_field):
            continue
        remaining = _num(plan, field)
        if remaining is None:
            continue   # 套餐不报这个窗口就不画
        reset = common.epoch(plan.get(reset_field))
        if reset is not None and reset <= now:
            continue   # 已经重置过的窗口，数字作废
        windows.append(common.window(window_id, title, 100 - remaining, reset, minutes))

    # 免费套餐给一池消息数；付费套餐写 -1 表示不适用
    total, left = _num(plan, "totalMessages"), _num(plan, "remainingMessages")
    if total is not None and left is not None and total > 0 and left >= 0:
        windows.append(common.window("devin-messages", "消息额度", (total - left) / total * 100, None, None,
                                     f"剩余 {int(left):,} / {int(total):,} 条"))

    details = []
    balance = _num(plan, "overageBalanceMicros")   # 单位是百万分之一美元
    if balance is not None:
        details.append({"label": "超额余额", "value": common.money(balance / 1_000_000)})
    if accounts > 1:
        details.append({"label": "本机账号", "value": f"{accounts} 个", "secondary": "取订阅期最长的一个"})
    if not windows and not details:
        return {}

    name = plan.get("planName")
    name = name.strip() if isinstance(name, str) and name.strip() else None
    account = plan.get("accountIdentityText")
    account = account.strip() if isinstance(account, str) and account.strip() else None
    return {
        "available": True,
        "plan": f"Devin {name}" if name else None,
        "account": account,
        "windows": windows,
        "details": details,
        "source": "devin-app-cache",
        "updated": launched,
        "stale": now - launched > FRESH,
    }


def _read(ctx):
    support = _newest_support_dir()
    if not support:
        return {}
    plan, accounts = read_plan(os.path.join(support, _DB))
    if not plan:
        return {}
    return normalize(plan, last_launch(support), ctx.now(), accounts=accounts)


def fetch(ctx):
    if not common.provider_enabled(ctx, PROVIDER):
        return {}
    return _read(ctx) or {"status": "desktop_cache_missing"}
