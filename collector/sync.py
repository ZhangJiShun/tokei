"""同步快照：把本机用量去掉账号信息后写进同步目录，别的设备（含旧版 App）读它合并。

规格见 docs/collector-spec/shell-sync-pricing.md 第 2 节；文件位置、格式与旧脚本一致。
账本、统计页数据、周期锚点由别的模块提供，这里只定义取数接口 Sources。
"""

import json
import os
import tempfile
import time
from datetime import timedelta

from .core import paths
from .core.timeutil import Ranges

# 同步快照里不带的顶层键：账号级额度（可能含邮箱、登录名）
ACCOUNT_TOOLS = ("cursor", "zed", "sub2api", "zai", "antigravity")
LOCAL_QUOTA_ERRORS = ("antigravity_quota", "opencode_go_quota")
QUOTA_INSIDE_TOOL = ("devin", "minimax", "opencode")
CLAUDE_ACCOUNT_KEYS = ("accounts", "email", "account", "org")
KIMI_QUOTA_KEYS = ("p5", "pw", "r5", "rw", "q_updated", "p5_stale", "pw_stale", "plan")
CLAUDE_ANCHOR_PREFIX = "claude@"


class LedgerUnreadable(Exception):
    """账本存在但读不出来：本轮数据不完整，不往同步仓写快照。"""


class Sources:
    """快照里要附带的数据来源：账本、周期锚点读本机文件，统计页数据现算。测试里换成假的。"""

    def ledger(self):
        """账本全文 {"tools": {...}, ...}；没有账本返回 {}；读不出来抛 LedgerUnreadable。"""
        path = os.path.join(paths.user_dir(), "ledger.json")
        try:
            with open(path, encoding="utf-8") as handle:
                data = json.load(handle)
        except FileNotFoundError:
            return {}
        except (OSError, ValueError):
            raise LedgerUnreadable("ledger unreadable; original preserved") from None
        if not isinstance(data, dict):
            raise LedgerUnreadable("ledger is not an object")
        return data

    def anchors(self):
        """周期锚点 {键: [...]}；没有、读不出来返回 None（不发布）。"""
        path = os.path.join(paths.user_dir(), "quota_anchors.json")
        try:
            with open(path, encoding="utf-8") as handle:
                data = json.load(handle)
        except (OSError, ValueError):
            return None
        anchors = data.get("anchors") if isinstance(data, dict) else None
        return anchors if isinstance(anchors, dict) and anchors else None

    def dashboard(self):
        """统计页数据 {"daily": [...], "wrapped": {"all","1d","7d","30d","365d"}}（见 collector/dashboard.py）。"""
        from .dashboard import sync_dashboard
        return sync_dashboard()


# ---------------------------------------------------------------- 去账号信息

def safe_payload(payload):
    """同步快照用的拷贝：去掉账号信息。不改传入的数据。"""
    snapshot = dict(payload)
    snapshot.pop("quota_identity", None)   # 账号绑定只留在本机
    for key in ACCOUNT_TOOLS:
        snapshot.pop(key, None)
    errors = snapshot.get("_errors")
    if isinstance(errors, dict) and any(key in errors for key in LOCAL_QUOTA_ERRORS):
        snapshot["_errors"] = {k: v for k, v in errors.items() if k not in LOCAL_QUOTA_ERRORS}
    for key in QUOTA_INSIDE_TOOL:   # token 同步，额度（Devin 那行带登录邮箱）只留本机
        tool = snapshot.get(key)
        if isinstance(tool, dict) and "quota" in tool:
            snapshot[key] = {k: v for k, v in tool.items() if k != "quota"}
    codex = snapshot.get("codex")
    if isinstance(codex, dict) and "account" in codex:
        snapshot["codex"] = {k: v for k, v in codex.items() if k != "account"}
    claude = snapshot.get("claude")
    if isinstance(claude, dict) and any(key in claude for key in CLAUDE_ACCOUNT_KEYS):
        snapshot["claude"] = {k: v for k, v in claude.items() if k not in CLAUDE_ACCOUNT_KEYS}
    kimi = snapshot.get("kimicode")
    if isinstance(kimi, dict):
        snapshot["kimicode"] = {k: v for k, v in kimi.items() if k not in KIMI_QUOTA_KEYS}
    anchors = snapshot.get("_quota_anchors")
    if isinstance(anchors, dict):
        kept = {k: v for k, v in anchors.items()
                if not (isinstance(k, str) and (k.startswith(CLAUDE_ANCHOR_PREFIX) or "@" in k))}
        if kept:
            snapshot["_quota_anchors"] = kept
        else:
            snapshot.pop("_quota_anchors", None)
    return snapshot


# ---------------------------------------------------------------- 配置、文件

_CONFIG_OVERRIDE = {}


def override_config(device_id=None, sync_dir=None):
    """App 生成快照时直接给设备名和同步目录（`--device-id`、`--sync-dir`），盖过 config.json 里的。"""
    _CONFIG_OVERRIDE.clear()
    if device_id is not None:
        _CONFIG_OVERRIDE["device_id"] = device_id
    if sync_dir is not None:
        _CONFIG_OVERRIDE["sync_dir"] = sync_dir


def load_config():
    try:
        with open(os.path.join(paths.user_dir(), "config.json"), encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError):
        data = None
    data = data if isinstance(data, dict) else {}
    data = {**data, **_CONFIG_OVERRIDE}
    return data or None


def snapshot_filename(device_id):
    if not isinstance(device_id, str):
        return None
    name = device_id.strip()
    if (not name or name in (".", "..") or len(name) > 128
            or any(ch in "/\\\0" or ord(ch) < 32 for ch in name)):
        return None
    return name + ".json"


def write_file(sync_dir, device_id, payload):
    """原子写 <sync_dir>/<设备名>.json；设备名不合法、目录不存在、写失败返回 False。"""
    filename = snapshot_filename(device_id)
    if not filename or not os.path.isdir(sync_dir):
        return False
    root = os.path.realpath(sync_dir)
    try:
        for existing in os.listdir(root):   # 文件系统不分大小写：沿用已有文件的写法
            if existing.casefold() == filename.casefold():
                filename = existing
                break
    except OSError:
        return False
    destination = os.path.abspath(os.path.join(root, filename))
    try:
        if os.path.commonpath((root, destination)) != root:
            return False
    except ValueError:
        return False
    temp = None
    try:
        fd, temp = tempfile.mkstemp(prefix=".tokei-sync-", suffix=".json", dir=root)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(payload, handle, ensure_ascii=False)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temp, destination)
        return True
    except Exception:   # 序列化失败（编码、类型）也要清掉临时文件，免得半份快照留在同步目录
        if temp:
            try:
                os.unlink(temp)
            except OSError:
                pass
        return False


def range_bounds(ranges=None):
    """各统计区间的日期边界（end 为开区间）；对端用它判断两台设备的“今天”是否对得上。"""
    r = ranges or Ranges()
    next_month = (r.month.replace(day=28) + timedelta(days=4)).replace(day=1)
    next_year = r.year.replace(year=r.year.year + 1)

    def span(start, end):
        return {"start": start.isoformat(), "end": end.isoformat()}

    return {"today": span(r.today, r.today + timedelta(days=1)),
            "yesterday": span(r.yesterday, r.today),
            "week": span(r.week, r.week + timedelta(days=7)),
            "last_week": span(r.last_week, r.week),
            "month": span(r.month, next_month),
            "year": span(r.year, next_year),
            "all": {"start": None, "end": None}}


def write_configured(usage, sources=None, now=None):
    """按 ~/.tokei/config.json 的设置写本机快照；没配置、设备名不合法、目录不存在返回 False。"""
    config = load_config()
    if not config:
        return False
    configured = config.get("sync_dir", "")
    sync_dir = os.path.expanduser(configured if isinstance(configured, str) else "") or os.path.join(paths.user_dir(), "sync")
    device_id = config.get("device_id", "")
    if not snapshot_filename(device_id) or not os.path.isdir(sync_dir):
        return False
    snapshot = safe_payload(usage)
    snapshot["_device"] = device_id
    snapshot["_ts"] = int(time.time() if now is None else now)
    snapshot["_range_bounds"] = range_bounds()
    try:
        dashboard = (sources or Sources()).dashboard()
    except Exception:   # 统计页数据是附带的：算不出来就不带，用量主体照样同步
        dashboard = None
    if dashboard:
        snapshot["_dashboard"] = dashboard
    return write_file(sync_dir, device_id, snapshot)


def write_sync(usage, sources=None):
    """`--write-sync`：附上账本和周期锚点再写；账本读不出来返回 1，写成功 0，否则 1。"""
    sources = sources or Sources()
    try:
        ledger = sources.ledger()
    except LedgerUnreadable:
        return 1
    payload = dict(usage)
    if ledger.get("tools"):
        payload["_ledger"] = ledger   # 账本随快照异地备份，本地账本丢失时可恢复
    anchors = sources.anchors()
    if anchors:
        payload["_quota_anchors"] = anchors
    return 0 if write_configured(payload, sources) else 1
