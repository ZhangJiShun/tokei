"""OpenCode Go：订阅的 5 小时、周、月用量。

两条路：本机存了 Go 的 API Key 就用 curl 查官方用量接口；没有 Key 时，若 OpenCode 自己的本机服务
正在跑、且登录了控制台账户，就问这个本机服务（不启动 OpenCode、不读它的登录令牌）。
口径见 docs/collector-spec/quota-opencode_go.md。
"""

import base64
import glob
import json
import os
import re
import sqlite3
import stat
from contextlib import closing
from datetime import datetime
from pathlib import Path
from urllib.parse import urlsplit

from . import common
from ..core import paths

PROVIDER = "opencode_go"
TTL = 300
FALLBACK_TTL = 3600
USAGE_URL = "https://opencode.ai/inference/go/v1/usage"
MAX_BYTES = 64 * 1024
CURL_PATHS = ("/usr/bin/curl", "/bin/curl")
# 只把 curl 文档里的代理和证书设置传给它
_CURL_ENV = frozenset({"https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY", "no_proxy", "NO_PROXY",
                       "CURL_CA_BUNDLE", "SSL_CERT_FILE", "SSL_CERT_DIR"})
_CONSOLE_SERVERS = ("https://opencode.ai/console", "https://console.opencode.ai")
_METERS = (
    ("rolling", "opencode-go-5h", "5 小时", 5 * 60),
    ("weekly", "opencode-go-weekly", "周", 7 * 24 * 60),
    ("monthly", "opencode-go-monthly", "月", None),
)
_UNAVAILABLE = {"available": False, "status": "unavailable"}


# ---------------------------------------------------------------- OpenCode 的数据目录和库

def _data_dir(env):
    xdg = env.get("XDG_DATA_HOME", "")
    root = xdg if os.path.isabs(xdg) else os.path.join(paths.home(), ".local", "share")
    return os.path.expanduser(env.get("OPENCODE_DATA_DIR", os.path.join(root, "opencode")))


def data_dirs(env):
    return paths.candidates("TOKEI_OPENCODE_DATA_DIR", _data_dir(env))


def _first_file(candidates):
    return next((path for path in candidates if os.path.isfile(path)), None)


def _database(env):
    """OpenCode 的库：OPENCODE_DB 指定的，否则 opencode.db，再否则按名字排第一的 opencode-<渠道>.db。"""
    dirs = data_dirs(env)
    override = env.get("OPENCODE_DB")
    if override == ":memory:":
        return None
    if override:
        return _first_file([os.path.join(dirs[0], override)])
    default_db = os.path.join(_data_dir(env), "opencode.db")
    found = _first_file([default_db] + [os.path.join(root, "opencode.db") for root in dirs])
    if found:
        return os.path.realpath(found)
    for parent in [os.path.dirname(default_db)] + dirs:
        for path in sorted(glob.glob(os.path.join(parent, "opencode-*.db"))):
            channel = os.path.basename(path)[len("opencode-"):-len(".db")]
            if channel and all(ch.isalnum() or ch in "._-" for ch in channel):
                return os.path.realpath(path)
    return None


def _connect(path):
    # 凭据库忙时不改用 immutable 打开，那可能读到旧 Key
    return closing(sqlite3.connect(Path(path).resolve().as_uri() + "?mode=ro", uri=True, timeout=0.1))


def _key_of(value, kind):
    if not isinstance(value, dict) or value.get("type") != kind:
        return None
    key = value.get("key")
    return key.strip() if isinstance(key, str) and key.strip() else None


def local_key(env):
    """本机存的 Go Key：没有这一项 → None；有但读不出 → 空字符串。"""
    if env.get("OPENCODE_DB") == ":memory:":
        return None
    db = _database(env)
    if db:
        try:
            with _connect(db) as conn:
                if conn.execute("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'credential'"
                                ).fetchone():
                    # 新版凭据表说了算：表里删掉的 Key 不从旧的 auth.json 里捡回来
                    row = conn.execute(
                        "SELECT value FROM credential WHERE integration_id = ? "
                        "ORDER BY active DESC, time_created DESC, id DESC LIMIT 1", ("opencode-go",)).fetchone()
                    return None if row is None else (_key_of(json.loads(row[0]), "key") or "")
        except (OSError, sqlite3.Error, TypeError, ValueError):
            return ""
    auth_path = _first_file(os.path.join(root, "auth.json") for root in data_dirs(env))
    if not auth_path:
        return None
    auth = common.load_json(auth_path, None)
    if not isinstance(auth, dict):
        return ""
    return (_key_of(auth["opencode-go"], "api") or "") if "opencode-go" in auth else None


def api_key(env):
    key = local_key(env)
    if key is not None:
        return key
    # OpenCode 的供应商目录里 opencode-go 也认 OPENCODE_API_KEY
    return env.get("OPENCODE_GO_API_KEY", "").strip() or env.get("OPENCODE_API_KEY", "").strip() or None


# ---------------------------------------------------------------- 没有 Key：问正在跑的 OpenCode 本机服务

def console_account(env):
    """当前控制台账户 (账户 ID, 工作区 ID)；只读选账户用的元数据，不碰登录令牌。"""
    db = _database(env)
    if not db:
        return None
    try:
        with _connect(db) as conn:
            row = conn.execute(
                "SELECT id, json_extract(value, '$.type'), json_extract(value, '$.metadata.server'),"
                " json_extract(value, '$.metadata.orgID') FROM credential"
                " WHERE integration_id = 'opencode' AND active = 1"
                " ORDER BY time_updated DESC, id DESC LIMIT 1").fetchone()
    except (OSError, sqlite3.Error):
        return None
    if row is None:
        return None
    account, kind, server, workspace = row
    if (not isinstance(account, str) or not account or kind not in ("oauth", "key")
            or not isinstance(workspace, str) or not workspace):
        return None
    if server is not None and (not isinstance(server, str) or server.rstrip("/") not in _CONSOLE_SERVERS):
        return None
    return account, workspace


def local_service(env):
    """OpenCode 登记的本机服务（service.json）。文件必须是本人所有、别人不可读写，地址必须是本机回环。"""
    state = env.get("XDG_STATE_HOME", "")
    if not os.path.isabs(state):
        state = os.path.join(paths.home(), ".local", "state")
    path = os.path.join(state, "opencode", "service.json")
    try:
        flags = os.O_RDONLY | getattr(os, "O_NONBLOCK", 0) | getattr(os, "O_NOFOLLOW", 0)
        with os.fdopen(os.open(path, flags), "rb") as handle:
            info = os.fstat(handle.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
                return None
            data = handle.read(16 * 1024 + 1)
        if len(data) > 16 * 1024:
            return None
        service = json.loads(data)
        if not isinstance(service, dict) or not isinstance(service.get("url"), str):
            return None
        address = urlsplit(service["url"])
        port = address.port
    except (OSError, ValueError, RecursionError):
        return None
    if (address.scheme != "http" or address.hostname not in ("127.0.0.1", "::1", "localhost") or not port
            or address.path not in ("", "/") or address.username is not None or address.query
            or address.fragment):
        return None
    if type(service.get("pid")) is not int or service["pid"] <= 0:
        return None
    if not all(isinstance(service.get(name), str) and service[name] for name in ("id", "version", "password")):
        return None
    host = "[::1]" if address.hostname == "::1" else "127.0.0.1"
    service["url"] = f"http://{host}:{port}"
    return service


def console_windows(payload, workspace):
    """本机服务的用量（重置时刻是毫秒）；只认当前工作区的。"""
    data = payload.get("data") if isinstance(payload, dict) else None
    active = data.get("workspace") if isinstance(data, dict) else None
    if not isinstance(active, dict) or active.get("id") != workspace:
        return []
    meters = data.get("go")
    windows = []
    if isinstance(meters, dict):
        for name, window_id, title, minutes in _METERS:
            meter = meters.get(name)
            if not isinstance(meter, dict):
                continue
            pct, reset = meter.get("percent"), meter.get("resetsAt")
            if (type(pct) in (int, float) and 0 <= pct <= 100
                    and type(reset) in (int, float) and 1e12 <= reset < 253_402_300_800_000):
                windows.append(common.window(window_id, title, pct, reset, minutes))
    return windows


def _all_unexpired(quota, now):
    return all(row["reset"] > now for row in quota.get("windows", []))


def _from_console(ctx, now):
    service = local_service(ctx.env)
    if service is None:
        return None
    account = console_account(ctx.env)
    if account is None:
        return None
    account_id, workspace = account
    marker = common.marker(PROVIDER, "console", service["id"], account_id, workspace)
    cached = common.cached_quota(PROVIDER, marker, TTL, now)
    if cached and _all_unexpired(cached, now):
        return cached
    if not common.recent_attempt(PROVIDER, marker, TTL, now):
        try:
            secret = base64.b64encode(f"opencode:{service['password']}".encode("utf-8")).decode("ascii")
            headers = {"Authorization": "Basic " + secret}
            info = common.json_request(ctx, service["url"] + "/api/info", headers=headers, timeout=0.5,
                                       max_bytes=16 * 1024)
            # 先确认答话的就是登记的那个进程，再要账户数据
            if (isinstance(info, dict) and info.get("pid") == service["pid"]
                    and info.get("version") == service["version"]):
                payload = common.json_request(ctx, service["url"] + "/api/experimental/usage/limits",
                                              headers=headers, timeout=4, max_bytes=MAX_BYTES)
                windows = console_windows(payload, workspace)
                if windows:
                    quota = {"available": True, "windows": windows, "source": PROVIDER, "updated": now}
                    common.save_quota(PROVIDER, marker, quota, now)
                    return quota
        except Exception:
            pass
        common.save_attempt(PROVIDER, marker, now)
    return common.cached_quota(PROVIDER, marker, FALLBACK_TTL, now, stale=True) or dict(_UNAVAILABLE)


# ---------------------------------------------------------------- 有 Key：curl 查官方接口

def _curl():
    return _first_file(CURL_PATHS)


def request_usage(ctx, key):
    """→ (HTTP 状态码, 响应内容)。

    官方文档给的是 curl 写法，而 Cloudflare 可能在鉴权前就拦下 urllib，所以有 curl 就用 curl：
    -q 不读 curlrc，Key 经标准输入传给它（不出现在命令行），不跟随跳转，限速限时限大小。
    """
    authorization = f"Bearer {key}"
    curl = _curl()
    if curl is None:
        return common.json_request(ctx, USAGE_URL, headers={"Authorization": authorization},
                                   max_bytes=MAX_BYTES, with_status=True)
    limit = str(MAX_BYTES)
    result = ctx.run(
        [curl, "-q", "--silent", "--proto", "=https", "--max-time", "5", "--max-filesize", limit,
         "--limit-rate", limit, "--header", "@-", "--header", "Accept: application/json",
         "--write-out", r"\n%{http_code}", "--url", USAGE_URL],
        timeout=6, input=f"Authorization: {authorization}\n".encode("ascii"),
        env={name: value for name, value in ctx.env.items() if name in _CURL_ENV})
    body, _, status = (result.stdout or b"").rpartition(b"\n")
    if result.returncode or not re.fullmatch(rb"[1-5][0-9]{2}", status) or len(body) > MAX_BYTES:
        raise ValueError("OpenCode Go request failed")
    return int(status), json.loads(body.decode("utf-8"))


def _reset_moment(value):
    try:
        moment = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except Exception:
        return None
    return moment if moment.tzinfo else None


def normalize(payload, now):
    meters = payload.get("usage") if isinstance(payload, dict) else None
    windows = []
    if isinstance(meters, dict):
        for name, window_id, title, minutes in _METERS:
            meter = meters.get(name)
            if not isinstance(meter, dict):
                continue
            pct, reset = meter.get("percent"), _reset_moment(meter.get("resetsAt"))
            if type(pct) is int and 0 <= pct <= 100 and reset:
                reset_epoch = int(reset.timestamp())
                if reset_epoch > 0:
                    windows.append(common.window(window_id, title, pct, reset_epoch, minutes))
    return {"available": bool(windows), "windows": windows, "source": PROVIDER, "updated": now}


def _rejection(http_status, payload):
    """401 → Key 无效；403 且是 EntitlementError → 没订阅 Go。"""
    if http_status == 401:
        return "invalid_key"
    if http_status == 403 and isinstance(payload, dict) and payload.get("type") == "error":
        error = payload.get("error")
        if isinstance(error, dict) and error.get("type") == "EntitlementError":
            return "no_subscription"
    return None


def fetch(ctx):
    if not common.provider_enabled(ctx, PROVIDER):
        return {}
    now = int(ctx.now())
    key = api_key(ctx.env)
    if key is None:
        return _from_console(ctx, now) or {"available": False, "status": "missing_key"}
    if key == "":
        return dict(_UNAVAILABLE)
    if not re.fullmatch(r"[\x21-\x7e]+", key):
        return {"available": False, "status": "invalid_key"}

    # 指纹带 usage-v2：早期版本把所有 403 都记成没订阅，换指纹让那些旧记录失效
    marker = common.marker(PROVIDER, key, "usage-v2")
    cached = common.cached_quota(PROVIDER, marker, TTL, now)
    if cached and _all_unexpired(cached, now):
        return cached
    if not common.recent_attempt(PROVIDER, marker, TTL, now):
        try:
            http_status, payload = request_usage(ctx, key)
        except Exception:
            pass
        else:
            status = _rejection(http_status, payload)
            if status is None and http_status == 200:
                quota = normalize(payload, now)
                if quota["available"]:
                    common.save_quota(PROVIDER, marker, quota, now)
                    return quota
            if status:
                quota = {"available": False, "status": status}
                common.save_quota(PROVIDER, marker, quota, now, cache_unavailable=True)
                return quota
        common.save_attempt(PROVIDER, marker, now)
    fallback = common.cached_quota(PROVIDER, marker, FALLBACK_TTL, now, stale=True)
    if fallback and fallback.get("available"):
        return fallback
    return dict(_UNAVAILABLE)
