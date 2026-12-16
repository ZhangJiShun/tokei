"""账号额度的逐日用量表：Cursor、z.ai、Grok Bot 三家的"每天用了多少"，供统计页和回顾页使用。

存在 ~/.tokei/provider-days.json：{"cursor"|"zai"|"grok_bot": {日期: 当天}, "_cursor_account": 账号标识}。
旧脚本把它们记在旧扫描缓存里（_cursor_provider_days 等三个键）；新采集器第一次运行、文件还不存在时，
从旧缓存把这三份历史原样接过来（只读），之后不再碰旧缓存。口径见 docs/collector-spec/ledger.md 第 6 节。
"""

import json
import os
import tempfile

from . import paths
from .timeutil import Ranges

FILE = "provider-days.json"
DAY_SOURCES = ("cursor", "zai", "grok_bot")
_LEGACY_KEYS = {"cursor": "_cursor_provider_days", "zai": "_zai_provider_days",
                "grok_bot": "_grok_bot_provider_days"}
_LEGACY_ACCOUNT_KEY = "_cursor_provider_days_account"


def file_path():
    return os.path.join(paths.user_dir(), FILE)


def _read_json(path):
    try:
        with open(path, "r", encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, ValueError):
        return None


class Unreadable(Exception):
    """文件在但读不出来：不能当成"还没有"，更不能用旧缓存覆盖。"""


def _legacy():
    """旧扫描缓存里的三份逐日表（和 Cursor 的账号标识）；读不到的就是空。"""
    folder = os.path.join(paths.user_dir(), "cache", "scan_cache.d")
    manifest = _read_json(os.path.join(folder, "manifest.json"))
    shards = manifest.get("shards") if isinstance(manifest, dict) else None
    meta = manifest.get("meta") if isinstance(manifest, dict) else None
    found = {}
    if not isinstance(shards, dict):
        return found
    for name, key in _LEGACY_KEYS.items():
        shard = shards.get(key)
        value = _read_json(os.path.join(folder, shard)) if isinstance(shard, str) else None
        if isinstance(value, dict) and value:
            found[name] = value
    account = None
    if isinstance(meta, dict):
        account = meta.get(_LEGACY_ACCOUNT_KEY)
    if account is None and isinstance(shards.get(_LEGACY_ACCOUNT_KEY), str):
        account = _read_json(os.path.join(folder, shards[_LEGACY_ACCOUNT_KEY]))
    if isinstance(account, str):
        found["_cursor_account"] = account
    return found


def load():
    """→ (表, 文件里原来就有吗)。文件不存在就用旧缓存里的历史起头。"""
    path = file_path()
    if not os.path.exists(path):
        return _legacy(), False
    data = _read_json(path)
    if not isinstance(data, dict):
        raise Unreadable()
    return data, True


def _save(data):
    path = file_path()
    os.makedirs(os.path.dirname(path), exist_ok=True)
    handle, temporary = tempfile.mkstemp(prefix=".provider-days-", dir=os.path.dirname(path))
    try:
        with os.fdopen(handle, "w", encoding="utf-8") as stream:
            json.dump(data, stream, ensure_ascii=False, separators=(",", ":"))
        os.chmod(temporary, 0o600)
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def _usage_int(value):
    from ..quotas import common
    return common.usage_int(value)


def _has_more_usage(saved, incoming):
    """旧采集器换掉过事件文件后，缓存里可能还留着更完整的当天合计：不让一次较少的结果盖掉它。"""
    return isinstance(saved, dict) and isinstance(incoming, dict) and any(
        _usage_int(saved.get(field)) > _usage_int(incoming.get(field)) for field in ("tokens", "requests"))


def _cursor_days(data, quota, errors, state, enabled):
    """Cursor：结果可信（查询前后是同一个账号）才用这次的逐日；账号对不上或没开就清空。"""
    def set_account(key):
        if key is None:
            data.pop("_cursor_account", None)
        else:
            data["_cursor_account"] = key

    if not enabled:
        data["cursor"] = {}
        set_account(None)
        return
    state = state if isinstance(state, dict) else {}
    request, current = state.get("request_info"), state.get("current_info")
    if not request or not current or not state.get("consistent"):
        data["cursor"] = {}
        conflict = isinstance(current, dict) and current.get("conflict")
        set_account(current.get("acct_key") if isinstance(current, dict) and not conflict else None)
        return
    account = request.get("acct_key")
    quota = quota if isinstance(quota, dict) else {}
    incoming = (quota.get("usage") or {}).get("days") or {}
    failed = bool((errors or {}).get("cursor_quota")) or not quota or bool(quota.get("stale"))
    if request.get("usage_ok") is False or "usage" not in quota:
        failed = True
    if incoming:
        data["cursor"] = incoming
        set_account(account)
    elif not failed:
        data["cursor"] = {}
        set_account(account)
    elif account is not None and data.get("_cursor_account") == account:
        return   # 这次没取到、账号没变：保留上次的
    else:
        data["cursor"] = {}
        set_account(account)


def _grok_bot_days(data, result, ranges, ctx):
    """Grok Bot：把这次拿到的逐日并进历史（不删旧的），再用合并后的天重算输出里的用量。"""
    holder = result.get("grok_bot")
    quota = dict((holder or {}).get("quota") or {}) if isinstance(holder, dict) else {}
    incoming = (quota.get("usage") or {}).get("days", {})
    saved = data.get("grok_bot")
    complete_from = (quota.get("usage_fetch") or {}).get("complete_from_day")
    if isinstance(saved, dict) and isinstance(incoming, dict):
        incoming = {day: row for day, row in incoming.items()
                    if (complete_from and not quota.get("stale") and day >= complete_from)
                    or not _has_more_usage(saved.get(day), row)}
    if isinstance(incoming, dict) and incoming:
        merged = dict(saved) if isinstance(saved, dict) else {}
        merged.update(incoming)
        data["grok_bot"] = merged
    from .. import grok_bot_import
    from ..quotas import common

    # 手动导入的账单只在读出时并进来，不写进逐日表（日志拉到更多时以日志为准）
    days = grok_bot_import.days_with_exports(ctx, data.get("grok_bot"))
    if not days:
        return

    if not quota:
        quota = {"available": False, "plan": None, "account": None, "windows": [], "details": [],
                 "source": "cache", "updated": None, "stale": True}
    quota["usage"] = common.usage_from_days(days, ranges)
    usage_fetch = quota.get("usage_fetch") or {"status": "unavailable"}
    latest = max(days)
    latest_usage = common.usage_from_days({latest: days[latest]}, ranges)["ranges"]["all"]
    quota["usage_fetch"] = dict(usage_fetch, latest_day=latest, latest_usage=latest_usage)
    result["grok_bot"] = dict(holder, quota=quota) if isinstance(holder, dict) else {"quota": quota}


def update(result, ctx, names, ranges=None):
    """本轮额度查完后调用：把 Cursor、z.ai、Grok Bot 的逐日表更新到文件里，并按合并后的历史改写 Grok Bot 的用量。

    names：本轮查过的额度来源；没查的那家不动。返回错误信息（写不了盘）或 None。"""
    if not any(name in names for name in DAY_SOURCES):
        return None
    ranges = ranges or Ranges()
    try:
        data, existed = load()
    except Unreadable:
        return "逐日用量表读不出来，本轮没有更新（原文件未动）"
    before = json.dumps(data, sort_keys=True)
    if "cursor" in names:
        from ..quotas import common, cursor
        try:
            state = cursor.bundle(ctx).get("state") or {}
        except Exception:
            state = None     # 这次认不出账号：保留上次的，不清空
        if state is not None:
            _cursor_days(data, result.get("cursor"), result.get("errors"), state,
                         common.provider_enabled(ctx, "cursor"))
    if "zai" in names:
        data["zai"] = ((result.get("zai") or {}).get("usage") or {}).get("days", {}) or {}
    if "grok_bot" in names:
        _grok_bot_days(data, result, ranges, ctx)
    if existed and json.dumps(data, sort_keys=True) == before:
        return None
    try:
        _save(data)
    except OSError as error:
        return f"逐日用量表写入失败: {error}"
    return None
