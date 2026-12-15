"""千问办公：向官方桌面端在本机开的 MCP 适配器要只读的 qwenwork.usage 资源。口径见 docs/collector-spec/quota-qwenwork.md。

登录、令牌续期和向服务端要额度都由千问办公自己做；Tokei 不读它的登录文件、不碰浏览器 Cookie，
只用适配器配置里的本机地址和调用口令，而且只信当前用户私有（0600 一类权限）的配置文件。
"""

import json
import math
import os
import re
import stat

from . import common
from ..core import paths

TTL = 300
FALLBACK_TTL = 3600
RPC_TIMEOUT = 3
MAX_CONFIG_BYTES = 16 * 1024
MAX_RESPONSE_BYTES = 1024 * 1024
MAX_SEGMENTS = 8
_NAME = re.compile(r"^[A-Za-z0-9._-]{1,64}$")
_TOKEN = re.compile(r"[0-9a-fA-F]{64}")
_LAST_EPOCH = 253_402_300_800          # 9999-12-31 之后的时刻当无效
_RPC_BODY = {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
             "params": {"name": "qw_query", "arguments": {"key": "qwenwork.usage"}}}


def _enabled(ctx):
    forced = ctx.env.get("TOKEI_QWENWORK_QUOTA")
    if forced == "0":
        return False
    if forced == "1":
        return True
    return bool(common.tokei_config().get("qwenwork_quota_enabled"))


def _home(ctx):
    return os.path.abspath(os.path.expanduser(
        ctx.env.get("TOKEI_QWENWORK_HOME", os.path.join(paths.home(), ".qwenworkcn"))))


def _state_file():
    return common.state_path("qwenwork_quota_cache.json")


# ---------------------------------------------------------------- 适配器配置

def _inode(info):
    """文件身份（设备号:inode）；与修改时间一起拼进缓存标记。"""
    return f"{info.st_dev}:{info.st_ino}"


def _private(info):
    """当前用户自己的、组和其他人都没有任何权限的文件。"""
    return info.st_uid == os.getuid() and not stat.S_IMODE(info.st_mode) & 0o077


def _status_generation(path):
    """登录状态文件（.status.json）只看元数据不读内容：登录、退出、换号后它会变，缓存就不沿用旧额度。"""
    try:
        info = os.lstat(path)
    except OSError:
        return "missing"
    if not stat.S_ISREG(info.st_mode) or not _private(info):
        return "untrusted"
    return f"{_inode(info)}:{info.st_mtime_ns}:{info.st_size}"


def read_config(home):
    """mcp-adaptor.config → {"port", "token", "marker"}；不是私有普通文件、地址不是本机、口令格式不对都返回 None。"""
    path = os.path.join(home, "mcp-adaptor.config")
    fd = None
    try:
        # 不跟随软链接；打开前后核对是同一个文件
        before = os.lstat(path)
        if not stat.S_ISREG(before.st_mode):
            return None
        fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
        info = os.fstat(fd)
        if ((info.st_dev, info.st_ino) != (before.st_dev, before.st_ino) or not stat.S_ISREG(info.st_mode)
                or not 0 < info.st_size <= MAX_CONFIG_BYTES or not _private(info)):
            return None
        with os.fdopen(fd, "r", encoding="utf-8") as handle:
            fd = None
            config = json.load(handle)
    except Exception:
        return None
    finally:
        if fd is not None:
            try:
                os.close(fd)
            except OSError:
                pass
    if not isinstance(config, dict) or not isinstance(config.get("url"), str) \
            or not isinstance(config.get("token"), str):
        return None
    from urllib.parse import urlsplit
    try:
        url = urlsplit(config["url"].strip())
        port = url.port
    except ValueError:
        return None
    if (url.scheme != "http" or url.hostname != "127.0.0.1" or url.username is not None
            or url.password is not None or port is None or not 1 <= port <= 65535
            or url.path not in ("", "/") or url.query or url.fragment):
        return None
    token = config["token"].strip()
    if not _TOKEN.fullmatch(token):
        return None
    status = _status_generation(os.path.join(home, ".status.json"))
    return {"port": port, "token": token,
            "marker": f"{_inode(info)}:{info.st_mtime_ns}:{port}:{status}"}


# ---------------------------------------------------------------- 调用适配器

def _call(ctx, config):
    """POST 一次 tools/call；回答可能是普通 JSON，也可能是事件流（取第一条 data:）。出任何错都返回 None。"""
    body = json.dumps(_RPC_BODY, separators=(",", ":")).encode("utf-8")
    try:
        response = ctx.request(f"http://127.0.0.1:{config['port']}/", method="POST", body=body,
                               timeout=RPC_TIMEOUT, max_bytes=MAX_RESPONSE_BYTES, headers={
                                   "Accept": "application/json, text/event-stream",
                                   "Content-Type": "application/json",
                                   "User-Agent": "Tokei",
                                   "x-api-key": config["token"]})
        data = response.body or b""
        if response.status != 200 or len(data) > MAX_RESPONSE_BYTES:
            return None
        text = data.decode("utf-8")
        content_type = next((str(value) for name, value in (response.headers or {}).items()
                             if str(name).lower() == "content-type"), "").lower()
        if "text/event-stream" not in content_type:
            return json.loads(text)
        for line in text.splitlines():
            if line.startswith("data:") and line[5:].strip():
                return json.loads(line[5:].strip())
        return None
    except Exception:
        return None


def resource(payload):
    """JSON-RPC 回答 → qwenwork.usage 资源本体（字典）；认不出时返回 None。"""
    result = payload.get("result") if isinstance(payload, dict) else None
    if not isinstance(result, dict):
        return None
    envelope = result.get("structuredContent")
    if not isinstance(envelope, dict):
        # 老一些的写法把同样的 JSON 放在 content[].text 里
        envelope = None
        for item in result.get("content") or []:
            if not isinstance(item, dict) or not isinstance(item.get("text"), str):
                continue
            try:
                candidate = json.loads(item["text"])
            except ValueError:
                continue
            if isinstance(candidate, dict):
                envelope = candidate
                break
    if not isinstance(envelope, dict) or envelope.get("ok") is False \
            or envelope.get("key") not in (None, "qwenwork.usage"):
        return None
    if isinstance(envelope.get("data"), dict):
        return envelope["data"]
    # 以后的版本也许直接给资源本体
    if any(key in envelope for key in ("available", "segments", "planCredits")):
        return envelope
    return None


# ---------------------------------------------------------------- 资源 → 额度

def _amount(value, *, percent=False):
    """非负有限数；百分比上限 100，其他上限 1e18。布尔和空当没有。"""
    if isinstance(value, bool) or value is None:
        return None
    try:
        result = float(value)
    except (TypeError, ValueError):
        return None
    if not math.isfinite(result):
        return None
    return min(100.0 if percent else 1e18, max(0.0, result))


def _moment(value):
    """秒或毫秒（大于 1e12）时间戳、数字字符串或 ISO 时间 → 整数秒；超出 0 到 9999 年的当没有。"""
    if isinstance(value, bool) or value is None:
        return None
    if isinstance(value, (int, float)):
        if not math.isfinite(float(value)):
            return None
        seconds = float(value)
        if seconds > 1_000_000_000_000:
            seconds /= 1000
        return int(seconds) if 0 < seconds < _LAST_EPOCH else None
    if isinstance(value, str):
        text = value.strip()
        try:
            return _moment(float(text))
        except ValueError:
            return common.iso_epoch(text)
    return None


def _name(value, default):
    text = str(value or "").strip()
    return text if _NAME.fullmatch(text) else default


def _unit(item):
    unit = item.get("unit")
    return (_name(unit, "") or None) if unit is not None else None


def _pct_if_total(item, total):
    # total 为 0 表示分母未知：保留余量，但不能把“已用 0%”当成剩 100%
    pct = _amount(item.get("percentageUsed", item.get("percentage")), percent=True)
    return pct if total is not None and total > 0 else None


def _segment(item, index, default_id=None, default_kind=None):
    if not isinstance(item, dict):
        return None
    segment_id = _name(item.get("id"), default_id or f"segment_{index + 1}")
    total = _amount(item.get("total"))
    row = {
        "id": segment_id,
        "kind": _name(item.get("kind"), default_kind or segment_id),
        "total": total,
        "used": _amount(item.get("used")),
        "remaining": _amount(item.get("remaining")),
        "percentage_used": _pct_if_total(item, total),
        "unit": _unit(item),
        "renews_at": _moment(item.get("renewsAt", item.get("renews_at"))),
        "expires_at": _moment(item.get("expiresAt", item.get("planExpiration", item.get("expires_at")))),
    }
    if all(row[key] is None for key in ("total", "used", "remaining", "percentage_used")):
        return None
    return row


def _shared(item):
    """团队共享资源包。"""
    if not isinstance(item, dict):
        return None
    total = _amount(item.get("total", item.get("cap", item.get("allowance"))))
    row = {
        "total": total,
        "used": _amount(item.get("used")),
        "remaining": _amount(item.get("remaining")),
        "percentage_used": _pct_if_total(item, total),
        "unit": _unit(item),
        "expires_at": _moment(item.get("expiresAt", item.get("expires_at"))),
    }
    if all(row[key] is None for key in ("total", "used", "remaining", "percentage_used", "expires_at")):
        return None
    return row


def normalize(data, now):
    if not isinstance(data, dict) or data.get("available") is False:
        return None
    segments = []
    if isinstance(data.get("segments"), list):
        for index, item in enumerate(data["segments"][:MAX_SEGMENTS]):
            row = _segment(item, index)
            if row:
                segments.append(row)
    if not segments:
        # planCredits / addOnCredits 是 segments 的另一种写法，两种不叠加
        for key, segment_id, kind in (("planCredits", "plan", "plan_credits"),
                                      ("addOnCredits", "add_on", "add_on_credits")):
            row = _segment(data.get(key), len(segments), segment_id, kind)
            if row:
                segments.append(row)
    # 剩余点数 = 单位是点数（或没写单位而种类名里带 credit）的段的余量之和
    credits = []
    for row in segments:
        unit = (row["unit"] or "").lower()
        is_credit = unit in ("credit", "credits") if unit else "credit" in (row["kind"] or "").lower()
        if is_credit and row["remaining"] is not None:
            credits.append(row["remaining"])
    remaining = sum(credits) if credits else _amount(data.get("remaining", data.get("balance")))
    remaining_pct = _amount(data.get("aggregateRemainingPercent"), percent=True)
    shared_raw = data.get("sharedResourcePackage")
    shared = _shared(shared_raw if isinstance(shared_raw, dict) else data.get("sharedAddOnCredits"))
    if remaining is None and remaining_pct is None and not segments and shared is None:
        return None
    return {
        "available": True,
        "remaining": remaining,
        "remaining_pct": remaining_pct,
        "exceeded": data.get("isQuotaExceeded") is True,
        "is_team": data.get("isTeamPlan") is True,
        "expires_at": _moment(data.get("expiresAt")),
        "plan_expiration": _moment(data.get("planExpiration")),
        "segments": segments,
        "shared": shared,
        "source": "mcp",
        "updated": int(now),
        "stale": False,
    }


# ---------------------------------------------------------------- 缓存（qwenwork_quota_cache.json）

def _saved(marker, max_age, now, *, stale=False):
    state = common.load_json(_state_file(), {})
    if not isinstance(state, dict) or state.get("config_marker") != marker:
        return None
    quota, fetched_at = state.get("quota"), state.get("fetched_at")
    if not isinstance(quota, dict) or fetched_at is None:
        return None
    try:
        age = now - float(fetched_at)
    except (TypeError, ValueError):
        return None
    if age < -60 or age > max_age:
        return None
    result = dict(quota)
    if stale:
        result.update(source="cache", stale=True)
    return result


def _save(quota, marker, now):
    if not isinstance(quota, dict) or not quota.get("available"):
        return
    try:
        common.write_json(_state_file(), {"fetched_at": float(now), "config_marker": marker, "quota": quota})
    except Exception:
        pass


def _forget():
    try:
        os.remove(_state_file())
    except OSError:
        pass


# ---------------------------------------------------------------- 对外

def fetch(ctx):
    """不自动启动千问办公；它没开、没登录或答不上来时安静地给空结果（或 1 小时内的旧读数）。"""
    if not _enabled(ctx):
        return {}
    home = _home(ctx)
    config = read_config(home)
    if not config:
        return {}
    now = ctx.now()
    cached = _saved(config["marker"], TTL, now)
    if cached:
        return cached
    # 适配器重启会换端口和口令：第一次没答上来就重读配置再问一次
    for attempt in range(2):
        if attempt:
            config = read_config(home)
            if not config:
                break
        data = resource(_call(ctx, config))
        if isinstance(data, dict) and data.get("available") is False:
            _forget()          # 千问办公明确说没有额度信息（如已退出登录）
            return {}
        quota = normalize(data, now)
        if quota:
            _save(quota, config["marker"], now)
            return quota
    return _saved(config["marker"], FALLBACK_TTL, now, stale=True) or {}
