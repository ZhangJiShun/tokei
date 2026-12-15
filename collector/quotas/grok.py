"""Grok（Grok Build CLI）：额度百分比、重置时刻、套餐、各产品用量。口径见 docs/collector-spec/quota-grok.md。

三个来处，按可信度排：
1. Grok CLI 自己的只读命令 `grok usage --json`（CLI 自己选登录，不经 Tokei 碰令牌）；
2. 账单接口 billing?format=credits（用 auth.json 里还没过期的 access token，只读不代刷）；
3. Grok 本机日志 logs/unified.jsonl 里最近一条“billing: fetched credits config”。
前两个只在设置里开了“实时额度”时才走；日志每次都读。
"""

import hashlib
import json
import math
import os
import subprocess

from . import common
from ..core import paths

BILLING_URL = "https://cli-chat-proxy.grok.com/v1/billing?format=credits"
LOG_MESSAGE = "billing: fetched credits config"
LIVE_TTL = 300                 # 实时读数 5 分钟内直接用
LIVE_FALLBACK_TTL = 300        # 联网不成时，5 分钟内的实时读数兜底
LOCAL_FALLBACK_TTL = 3600      # 什么都拿不到时，1 小时内存下的读数兜底
FAILURE_BACKOFF = 300          # 同一令牌失败后 5 分钟内不再敲接口
EXPIRY_SKEW = 60               # 令牌离过期不足 1 分钟也当过期
BILLING_MAX_BYTES = 1024 * 1024
LOG_TAIL_BYTES = 2 * 1024 * 1024
CLI_TIMEOUT = 7
CLI_MAX_BYTES = 32 * 1024
CLI_PROVIDER = "grok_cli"      # CLI 读数存在供应商额度缓存里的名字
_CLI_ENV_KEYS = ("HOME", "USERPROFILE", "APPDATA", "LOCALAPPDATA", "SYSTEMROOT", "WINDIR",
                 "TMP", "TEMP", "TMPDIR", "LANG")
_OUTPUT_KEYS = (("pct", "pct"), ("reset", "reset"), ("plan", "plan"), ("window", "window"),
                ("source", "source"), ("q_updated", "updated"), ("stale", "stale"))


# ---------------------------------------------------------------- 位置和开关

def _grok_home(ctx):
    return os.path.abspath(os.path.expanduser(ctx.env.get("GROK_HOME", os.path.join(paths.home(), ".grok"))))


def _live_enabled(ctx):
    forced = ctx.env.get("TOKEI_GROK_LIVE_QUOTA")
    if forced == "0":
        return False
    if forced == "1":
        return True
    return bool(common.tokei_config().get("grok_live_quota_enabled"))


def _state_file():
    return common.state_path("grok_quota_cache.json")


# ---------------------------------------------------------------- 账单配置 → 读数

def _clamped_float(value):
    """账单里的百分比按 float() 宽松读（布尔也算数），非有限数当读不出。"""
    try:
        result = float(value)
    except (TypeError, ValueError):
        return None
    return min(100.0, max(0.0, result)) if math.isfinite(result) else None


def reading_from_config(config, now, *, plan=None, source=None, updated=None):
    """账单配置（接口的 config 或日志里的 ctx.config）→ 读数；读不出百分比时返回 None。"""
    if not isinstance(config, dict):
        return None
    period = config.get("currentPeriod") if isinstance(config.get("currentPeriod"), dict) else {}
    end = period.get("end") or config.get("billingPeriodEnd")
    reset = common.iso_epoch(end) if end else None
    if "creditUsagePercent" in config:
        raw = config["creditUsagePercent"]
        if raw is None:
            return None
    else:
        # 接口按 protobuf 输出 JSON，0 值会被省掉；只有统一计费、账期完整时才能当 0%
        if config.get("isUnifiedBillingUser") is not True or not (period.get("start") and reset is not None):
            return None
        raw = 0.0
    try:
        pct = float(raw)
    except (TypeError, ValueError):
        return None
    if not math.isfinite(pct):
        return None
    products = []
    for item in config.get("productUsage") or []:
        if not isinstance(item, dict):
            continue
        name = item.get("product") or item.get("name")
        if name:
            share = item.get("usagePercent")
            products.append({"name": str(name), "pct": None if share is None else _clamped_float(share)})
    now = int(now)
    kind = str(period.get("type") or "").upper()
    return {
        "pct": min(100.0, max(0.0, pct)),
        "reset": reset,
        "plan": plan or config.get("subscriptionTier") or config.get("plan"),
        "products": products,
        "window": "month" if "MONTH" in kind and "WEEKLY" not in kind else "week",
        "source": source,
        "updated": int(updated) if updated is not None else now,
        "stale": reset is not None and reset <= now,
    }


def _from_log(home, now):
    """日志尾部 2 MiB 里时间戳最新的一条账单配置。"""
    path = os.path.join(home, "logs", "unified.jsonl")
    try:
        size = os.path.getsize(path)
    except OSError:
        return None
    if size <= 0:
        return None
    start = max(0, size - LOG_TAIL_BYTES)
    needle = LOG_MESSAGE.encode("utf-8")
    best, best_ts = None, None
    try:
        with open(path, "rb") as handle:
            handle.seek(start)
            if start:
                handle.readline()   # 从中间开始读，第一行不完整
            for line in handle:
                if needle not in line:
                    continue
                try:
                    entry = json.loads(line.decode("utf-8", errors="ignore"))
                except Exception:
                    continue
                if entry.get("msg") != LOG_MESSAGE:
                    continue
                info = entry.get("ctx") or {}
                if not isinstance(info, dict) or not isinstance(info.get("config"), dict):
                    continue
                ts = entry.get("ts")
                # 时间戳不是字符串的条目只在还没有可比的时间戳时才会被后来者顶掉
                if best_ts is None or (isinstance(ts, str) and ts >= best_ts):
                    if isinstance(ts, str):
                        best_ts = ts
                    best = (info["config"], info.get("subscriptionTier") or info.get("plan"), ts)
    except OSError:
        return None
    if best is None:
        return None
    config, plan, ts = best
    return reading_from_config(config, now, plan=plan, source="log", updated=common.iso_epoch(ts))


# ---------------------------------------------------------------- 自己存的读数（grok_quota_cache.json）

def _saved(now, max_age, exhausted_max_age=None):
    """存下的读数；超过 max_age 不用。用满且还没重置时（只对实时入口）放宽到 exhausted_max_age。"""
    state = common.load_json(_state_file(), {})
    if not isinstance(state, dict):
        return None
    quota, fetched_at = state.get("quota"), state.get("fetched_at")
    if not isinstance(quota, dict) or fetched_at is None:
        return None
    try:
        fetched_at = float(fetched_at)
    except (TypeError, ValueError):
        return None
    pct, reset = quota.get("pct"), common.epoch(quota.get("reset"))
    try:
        if (exhausted_max_age is not None and pct is not None and float(pct) >= 100.0
                and reset is not None and reset > now):
            max_age = max(max_age, exhausted_max_age)
    except (TypeError, ValueError, OverflowError):
        pass
    if now - fetched_at > max_age:
        return None
    result = dict(quota)
    result.setdefault("source", state.get("source") or "cache")
    if reset is not None and reset <= now:
        result["stale"] = True
    return result


def _save(quota, now):
    if not isinstance(quota, dict) or quota.get("pct") is None:
        return
    try:
        common.write_json(_state_file(), {"fetched_at": float(now), "source": quota.get("source"),
                                          "quota": quota})
    except Exception:
        pass


def _note_failure(identity, now):
    """记下这个令牌刚失败过（已存的读数保留）。"""
    state = common.load_json(_state_file(), {})
    state = dict(state) if isinstance(state, dict) else {}
    state["_identity"] = identity
    state["last_failure_at"] = float(now)
    try:
        common.write_json(_state_file(), state)
    except Exception:
        pass


def _failed_recently(identity, now):
    state = common.load_json(_state_file(), {})
    if not isinstance(state, dict):
        return False
    owner = state.get("_identity") or (state.get("quota") or {}).get("_identity")
    last = state.get("last_failure_at", 0)
    try:
        return owner == identity and bool(last) and 0 <= now - float(last) < FAILURE_BACKOFF
    except (TypeError, ValueError, OverflowError):
        return False


# ---------------------------------------------------------------- Grok CLI

def _stamp(path):
    """文件的“版本”：路径 + 修改时间 + 大小；文件不在时为空串。"""
    try:
        info = os.stat(path)
    except OSError:
        return ""
    return f"{path}:{info.st_mtime_ns}:{info.st_size}"


def _cli_marker(executable, auth_stamp):
    return common.marker("grok-cli-quota-v1", executable, auth_stamp)


def _from_cli(ctx, home, now):
    """跑 `grok usage --json`；5 分钟内问过就不再跑，没跑成时用 1 小时内、还没过重置时刻的读数。"""
    candidates = (os.path.join(home, "bin", "grok"), os.path.join(paths.home(), ".grok", "bin", "grok"))
    executable = next((path for path in candidates if os.path.isfile(path) and os.access(path, os.X_OK)), None)
    auth_path = os.path.join(home, "auth.json")
    auth_stamp = _stamp(auth_path)
    if not executable or not auth_stamp:
        return None
    marker = _cli_marker(executable, auth_stamp)
    fresh = common.cached_quota(CLI_PROVIDER, marker, LIVE_TTL, now)
    if fresh and (common.epoch(fresh.get("reset")) or 0) > now:
        return fresh
    kept = common.cached_quota(CLI_PROVIDER, marker, LOCAL_FALLBACK_TTL, now, stale=True)
    if kept and (common.epoch(kept.get("reset")) or 0) <= now:
        kept = None
    if common.recent_attempt(CLI_PROVIDER, marker, LIVE_TTL, now):
        return kept
    common.save_attempt(CLI_PROVIDER, marker, now)
    env = {key: ctx.env[key] for key in _CLI_ENV_KEYS if key in ctx.env}
    env.update(PATH=os.defpath, GROK_HOME=home, NO_COLOR="1")
    try:
        done = ctx.run([executable, "usage", "--json"], timeout=CLI_TIMEOUT, env=env, cwd=home,
                       max_output=CLI_MAX_BYTES)
        if done.returncode != 0 or len(done.stdout or b"") > CLI_MAX_BYTES:
            return kept
        data = json.loads(done.stdout or b"")
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return kept
    if not isinstance(data, dict) or data.get("status") != "ok":
        return kept
    used = common.number(data.get("usedPercent"))
    reset = common.epoch(data.get("resetsAt"))
    window = {"weekly": "week", "monthly": "month"}.get(str(data.get("period")))
    if used is None or not 0 <= used <= 100 or not reset or reset <= now or not window:
        return kept
    plan = data.get("plan")
    quota = {"available": True, "pct": used, "reset": reset, "window": window,
             "plan": plan if isinstance(plan, str) and 0 < len(plan) <= 80 and plan.isprintable() else None,
             "products": [], "source": "cli", "updated": now, "stale": False}
    # 跑命令期间 CLI 续了令牌或换了账号，读数就不存（下次按新凭据重新问）
    if auth_stamp == _stamp(auth_path):
        common.save_quota(CLI_PROVIDER, marker, quota, now)
    return quota


# ---------------------------------------------------------------- 账单接口

def _token(home, now):
    """auth.json 里 xAI 登录的 access token 和它是否已过期。只读，不代刷（refresh_token 会轮换）。"""
    auth = common.load_json(os.path.join(home, "auth.json"), {})
    if not isinstance(auth, dict):
        return None, False
    for key, entry in auth.items():
        # 企业 SSO 的登录属于别的签发方，账单接口不认
        if key.split("::", 1)[0].rstrip("/") != "https://auth.x.ai" or not isinstance(entry, dict):
            continue
        token = entry.get("key") or entry.get("access_token")
        if isinstance(token, str) and token.strip():
            expires = entry.get("expires_at")
            expires = common.iso_epoch(expires) if isinstance(expires, str) else None
            return token.strip(), bool(expires and expires - now <= EXPIRY_SKEW)
    return None, False


def _live(ctx, home):
    now = ctx.now()
    cli = _from_cli(ctx, home, int(now))
    if cli and not cli.get("stale"):
        return cli
    token, expired = _token(home, now)
    identity = hashlib.sha256(token.encode("utf-8")).hexdigest() if token else None

    def saved_for_token(max_age, exhausted_max_age=None):
        value = _saved(now, max_age, exhausted_max_age) if identity else None
        return value if value and value.get("_identity") == identity else None

    current = saved_for_token(LIVE_TTL, common.EXHAUSTED_RECHECK)
    if current and current.get("source") == "live" and not current.get("stale"):
        return current
    backup = cli or saved_for_token(LIVE_FALLBACK_TTL)
    fallback = dict(backup, stale=True) if backup else None
    if not token:
        return fallback
    if expired:
        # 过期令牌只会换来 401，不白敲接口
        return fallback or {"auth_expired": True}
    if _failed_recently(identity, now):
        return fallback
    try:
        # 令牌只给这一个地址；不跟随跳转，跳转按失败算
        response = ctx.request(BILLING_URL, headers={"Accept": "application/json", "User-Agent": "Tokei",
                                                     "Authorization": f"Bearer {token}"},
                               timeout=3, max_bytes=BILLING_MAX_BYTES)
        if response.status == 401:
            return fallback or {"auth_expired": True}
        body = response.body or b""
        if not 200 <= response.status < 300 or len(body) > BILLING_MAX_BYTES:
            _note_failure(identity, now)
            return fallback
        payload = json.loads(body)
    except (OSError, ValueError):
        _note_failure(identity, now)
        return fallback
    config, plan = None, None
    if isinstance(payload, dict):
        config, plan = payload.get("config"), payload.get("subscriptionTier") or payload.get("plan")
    quota = reading_from_config(config, now, plan=plan, source="live")
    if not quota:
        _note_failure(identity, now)
        return fallback
    quota["_identity"] = identity
    _save(quota, now)
    return quota


# ---------------------------------------------------------------- 对外

def fetch(ctx):
    home = _grok_home(ctx)
    now = ctx.now()
    from_log = _from_log(home, now)
    auth_expired = False
    if _live_enabled(ctx):
        live = _live(ctx, home)
        if live and live.get("pct") is not None and (
                not live.get("stale") or not from_log or from_log.get("stale")):
            return live
        auth_expired = bool(live and live.get("auth_expired"))

    if from_log and not from_log.get("stale"):
        _save(from_log, now)

    def finish(quota):
        # 拿日志或旧读数顶上时，去掉令牌绑定；原本是实时读数的标成过期。实时开着却拿不到时带上原因
        quota = dict(quota)
        bound = "_identity" in quota
        quota.pop("_identity", None)
        if quota.get("source") == "live" or bound:
            quota["stale"] = True
        return dict(quota, auth_expired=True) if auth_expired else quota

    if from_log:
        return finish(from_log)
    saved = _saved(now, LOCAL_FALLBACK_TTL)
    if saved and saved.get("pct") is not None:
        return finish(dict(saved, source="cache", stale=True))
    return {"auth_expired": True} if auth_expired else {}


def place(result, quota):
    """照旧脚本放进 result["grok"]（ranges、model 归用量部分），账户指纹放 quota_identity["grok"]。"""
    quota = quota if isinstance(quota, dict) else {}
    target = result.get("grok")
    if not isinstance(target, dict):
        target = result["grok"] = {}
    for out_key, key in _OUTPUT_KEYS:
        target[out_key] = quota.get(key)
    target["products"] = quota.get("products") or []
    target["auth_expired"] = bool(quota.get("auth_expired"))
    identity = quota.get("_identity")
    if isinstance(identity, str) and len(identity) == 64:
        result.setdefault("quota_identity", {})["grok"] = identity
