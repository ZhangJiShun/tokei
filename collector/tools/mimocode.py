"""MiMoCode 的用量：它沿用 OpenCode 的数据库结构（mimocode.db），消息解析直接用 opencode 模块。

口径见 docs/collector-spec/mimocode.md。与 OpenCode 的区别：数据目录规则不同、多个渠道库取最近修改的、
不读老版 JSON 文件；范围里的模型行按本次价格表重算成本（含缓存写）。
"""

import glob
import os
import sys

from ..core import paths
from ..core.cache import ToolCache
from ..core.timeutil import RANGE_KEYS
from . import _shared, opencode

TOOL = "mimocode"
RULES_VERSION = 1


def data_dirs():
    """$MIMOCODE_HOME/data；否则 $XDG_DATA_HOME/mimocode；否则 macOS 先 Application Support、再 ~/.local/share。"""
    configured = os.environ.get("MIMOCODE_HOME")
    if configured:
        return [os.path.abspath(os.path.expanduser(os.path.join(configured, "data")))]
    xdg = os.environ.get("XDG_DATA_HOME")
    if xdg:
        return [os.path.abspath(os.path.expanduser(os.path.join(xdg, "mimocode")))]
    home = paths.home()
    mac = os.path.join(home, "Library", "Application Support", "mimocode")
    linux = os.path.join(home, ".local", "share", "mimocode")
    ordered = [mac, linux] if sys.platform == "darwin" else [linux, mac]
    return list(dict.fromkeys(os.path.abspath(path) for path in ordered))


def _is_channel_db(path):
    channel = os.path.basename(path)[len("mimocode-"):-len(".db")]
    return bool(channel) and all(ch.isalnum() or ch in "._-" for ch in channel)


def database():
    """$TOKEI_MIMOCODE_DB 指定了就只看它；否则按目录顺序找 mimocode.db，没有就取最近修改的 mimocode-<渠道>.db。"""
    configured = os.environ.get("TOKEI_MIMOCODE_DB")
    if configured:
        path = os.path.abspath(os.path.expanduser(configured))
        return os.path.realpath(path) if os.path.isfile(path) else None
    for folder in data_dirs():
        default = os.path.join(folder, "mimocode.db")
        if os.path.isfile(default):
            return os.path.realpath(default)
        channels = [p for p in glob.glob(os.path.join(folder, "mimocode-*.db")) if _is_channel_db(p)]
        if channels:
            return os.path.realpath(max(channels, key=os.path.getmtime))
    return None


def valid_entry(entry):
    return isinstance(entry.get("sig"), str) and _shared.valid_token_days(entry.get("days"))


def row_cost(row, price):
    return (row["in"] / 1e6 * price["in"] + (row["out"] + row["reason"]) / 1e6 * price["out"]
            + row["cr"] / 1e6 * price["cache_read"] + row["cw"] / 1e6 * price["cache_write"])


def scan(book, ranges, cache_dir=None):
    cache = ToolCache(TOOL, RULES_VERSION, cache_dir, valid_entry=valid_entry).load()
    path = database()
    days = {}
    if path:
        # 缓存里存的是按价格估算后的成本
        signature = f"{_shared.sqlite_signature(path)}|{_shared.price_fingerprint(book)}"
        entry = cache.files.get(path)
        if not entry or entry.get("sig") != signature:
            db_days, _ids = opencode.read_database(path, book)
            entry = {"sig": signature, "days": db_days}
            cache.put(path, entry)
        cache.keep_only({path})
        days = {day_key: day for day_key, day in entry["days"].items() if ranges.keys_for(day_key)}
    else:
        cache.keep_only(set())
    cache.save()

    buckets = {key: _shared.new_bucket() for key in RANGE_KEYS}
    for day_key, day in days.items():
        for key in ranges.keys_for(day_key):
            _shared.merge_day(buckets[key], day)
            buckets[key]["sessions"].update(day.get("sessions", []))
    return {"ranges": {key: _shared.reprice_rows(_shared.token_range(bucket, book), book, row_cost)
                       for key, bucket in buckets.items()},
            "days": days}
