"""Cursor：套餐里 Cursor 自家模型和第三方模型两个池子的用量、按量预算，以及今年的逐日用量。

Cursor 和 Grok Bot 在同一轮里按固定先后一起查（见 bundle）：Cursor 查询会顺手把 Grok Bot 的
周期额度写进缓存，Grok Bot 读缓存时要看到它。口径见 docs/collector-spec/quota-cursor.md。
"""

import base64
import json
import os
import re
import sqlite3
import threading
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import quote, unquote

from . import common
from ..core import paths
from ..core.timeutil import Ranges

PROVIDER = "cursor"
TTL = 300
FALLBACK_TTL = 3600
BASE = "https://cursor.com"
PAGE_SIZE = 1000
MAX_PAGES = 200
_PLAN_NAMES = {
    "enterprise": "Enterprise", "express": "Start", "free": "Free", "free_trial": "Pro Trial",
    "hobby": "Hobby", "pro": "Pro", "pro_student": "Pro", "pro_plus": "Pro+", "team": "Team",
    "ultra": "Ultra",
}


# ---------------------------------------------------------------- 登录凭据

def _jwt_claims(token):
    if not isinstance(token, str) or token.count(".") < 2:
        return {}
    try:
        part = token.split(".")[1]
        decoded = json.loads(base64.urlsafe_b64decode(part + "=" * (-len(part) % 4)))
    except Exception:
        return {}
    return decoded if isinstance(decoded, dict) else {}


def _auth_db(ctx):
    """Cursor 应用把登录令牌存在 globalStorage/state.vscdb；TOKEI_CURSOR_AUTH_DB 可指定（多个用冒号隔开）。"""
    configured = ctx.env.get("TOKEI_CURSOR_AUTH_DB", "")
    candidates = configured.split(os.pathsep) if configured else []
    candidates.append(os.path.join(paths.home(), "Library", "Application Support", "Cursor", "User",
                                   "globalStorage", "state.vscdb"))
    for candidate in candidates:
        path = paths.expand(candidate)
        if path and os.path.isfile(path):
            return path
    return None


def _read_app_token(path):
    """只读打开数据库取令牌。库是 WAL 模式、侧车文件已被清掉时只读连接打不开，改用 immutable 方式。"""
    uri = Path(path).resolve().as_uri() + "?mode=ro"
    query = ("SELECT value FROM ItemTable WHERE key = ? LIMIT 1", ("cursorAuth/accessToken",))
    try:
        try:
            row = _query_one(uri, query)
        except sqlite3.OperationalError:
            try:
                pending_wal = os.path.getsize(path + "-wal") > 0
            except OSError:
                pending_wal = False
            if pending_wal:
                raise
            row = _query_one(uri + "&immutable=1", query)
    except sqlite3.Error:
        return None
    return row[0] if row else None


def _query_one(uri, query):
    connection = sqlite3.connect(uri, uri=True, timeout=0.25)
    try:
        return connection.execute(*query).fetchone()
    finally:
        connection.close()


def _app_session(ctx):
    path = _auth_db(ctx)
    token = _read_app_token(path) if path else None
    if isinstance(token, bytes):
        token = token.decode("utf-8", "ignore")
    if not isinstance(token, str) or not token.strip():
        return None
    token = token.strip()
    claims = _jwt_claims(token)
    subject = claims.get("sub") if isinstance(claims.get("sub"), str) else None
    user_id = subject.rsplit("|", 1)[-1] if subject else None
    if not user_id or not re.fullmatch(r"[A-Za-z0-9._-]+", user_id):
        return None
    expires = common.number(claims.get("exp"))
    if expires is None or expires <= int(ctx.now()) + 60:   # 快过期的令牌不用
        return None
    email = claims.get("email") if isinstance(claims.get("email"), str) else None
    return {
        "cookie": f"WorkosCursorSessionToken={user_id}%3A%3A{token}",
        "account": email.strip() if email and email.strip() else subject,
        "subject": subject,
        "user_id": user_id,
        "marker": common.marker("cursor", subject, token),
    }


def _cookie_session(cookie):
    """手动填的 Cookie：从 WorkosCursorSessionToken 里的令牌认出账号（认不出也照样用）。"""
    account = subject = user_id = None
    for part in cookie.split(";"):
        name, separator, value = part.strip().partition("=")
        if separator and name == "WorkosCursorSessionToken":
            claims = _jwt_claims(unquote(value).split("::")[-1])
            subject = claims.get("sub") if isinstance(claims.get("sub"), str) else None
            user_id = subject.rsplit("|", 1)[-1] if subject else None
            email = claims.get("email")
            account = email.strip() if isinstance(email, str) and email.strip() else subject
            break
    return {"cookie": cookie.strip(), "account": account, "subject": subject, "user_id": user_id,
            "marker": common.marker("cursor", cookie.strip())}


def session(ctx):
    """手动 Cookie 优先，其次 Cursor 应用里的登录令牌；都没有返回 None。"""
    manual = common.config_string(ctx, "TOKEI_CURSOR_COOKIE", "cursor_cookie")
    return _cookie_session(manual) if manual else _app_session(ctx)


# ---------------------------------------------------------------- 账号一致性
# 查询要几秒，期间用户可能在 Cursor 里换了号。缓存和逐日用量都要确认属于同一个账号才用：
# 优先比账号 sub 的指纹，没有 sub 时比凭据指纹；邮箱对得上（或一边是邮箱、一边是 sub 且 sub 相同）才算同一个。

def _lower(value):
    return value.strip().lower() if isinstance(value, str) and value.strip() else None


def _accounts_match(same_sub, first, second):
    first, second = _lower(first), _lower(second)
    if not first or not second or first == second:
        return True
    return bool(same_sub and (("@" in first) != ("@" in second)))


def _identity(sess, user_info=None):
    sess = sess if isinstance(sess, dict) else {}
    user_info = user_info if isinstance(user_info, dict) else {}
    sub = user_info.get("sub")
    sub = sub.strip() if isinstance(sub, str) and sub.strip() else None
    sess_sub = sess.get("subject")
    sess_sub = sess_sub.strip() if isinstance(sess_sub, str) and sess_sub.strip() else None
    conflict = {"conflict": True, "sub_marker": None, "account": None}
    if sub and sess_sub and sub != sess_sub:
        return conflict
    sub = sub or sess_sub
    email, sess_account = _lower(user_info.get("email")), _lower(sess.get("account"))
    if not _accounts_match(bool(sub), email, sess_account):
        return conflict
    return {"conflict": False,
            "sub_marker": common.marker("cursor-acct-sub-v1", sub) if sub else None,
            "account": email or sess_account}


def _same_account(entry, marker, identity):
    if not isinstance(entry, dict) or identity.get("conflict"):
        return False
    saved_sub, current_sub = entry.get("sub_marker"), identity.get("sub_marker")
    same_sub = bool(saved_sub and current_sub and saved_sub == current_sub)
    if saved_sub and current_sub:
        if not same_sub:
            return False
    elif not marker or entry.get("marker") != marker:
        return False
    quota = entry.get("quota")
    return _accounts_match(same_sub, quota.get("account") if isinstance(quota, dict) else None,
                           identity.get("account"))


def request_identity(sess, quota=None, *, use_cache=True):
    """这次查询（或此刻）的账号身份：凭据指纹、sub 指纹、账号、逐日用量归属键、上次逐日用量是否拉成功。"""
    if not isinstance(sess, dict) or not sess:
        return None
    marker = common.marker("cursor-usage-v1", sess["marker"]) if sess.get("marker") else None
    conflict = {"conflict": True, "marker": marker, "sub_marker": None, "account": None,
                "acct_key": None, "usage_ok": None}
    identity = _identity(sess)
    if identity["conflict"]:
        return conflict
    sub_marker, account, usage_ok = identity["sub_marker"], identity["account"], None
    if use_cache and marker:
        entry = common.cache_entry(PROVIDER)
        if entry is not None and entry.get("marker") == marker:
            if not _same_account(entry, marker, identity):
                return conflict
            sub_marker = sub_marker or entry.get("sub_marker")
            saved_account = _lower((entry.get("quota") or {}).get("account"))
            if saved_account:
                if not _accounts_match(bool(sub_marker), saved_account, account):
                    return conflict
                if "@" in saved_account or not account:
                    account = saved_account
            usage_ok = entry.get("usage_ok")
    quota_account = _lower(quota.get("account")) if isinstance(quota, dict) else None
    if quota_account:
        if not _accounts_match(bool(sub_marker), quota_account, account):
            return conflict
        if "@" in quota_account or not account:
            account = quota_account
    return {"conflict": False, "marker": marker, "sub_marker": sub_marker, "account": account,
            "acct_key": sub_marker or marker, "usage_ok": usage_ok}


def identities_consistent(first, second):
    if not isinstance(first, dict) or not isinstance(second, dict):
        return False
    if first.get("conflict") or second.get("conflict"):
        return False
    first_sub, second_sub = first.get("sub_marker"), second.get("sub_marker")
    same_sub = bool(first_sub and second_sub and first_sub == second_sub)
    if first_sub and second_sub:
        if not same_sub:
            return False
    elif not first.get("marker") or first.get("marker") != second.get("marker"):
        return False
    return _accounts_match(same_sub, first.get("account"), second.get("account"))


# ---------------------------------------------------------------- 用量事件 → 逐日

def _empty_tokens():
    return {"tokens": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "reason": 0, "cost": 0.0}


def usage_from_events(ctx, events):
    """Cursor 后台的用量事件（Grok Bot 助手给的也是这个格式）→ 逐日用量和七个范围。"""
    days = {}
    for event in events if isinstance(events, list) else []:
        if not isinstance(event, dict):
            continue
        stamp = common.number(event.get("timestamp"))
        tokens = event.get("tokenUsage")
        if stamp is None or stamp <= 0 or not isinstance(tokens, dict):
            continue
        try:
            moment = datetime.fromtimestamp(stamp / 1000.0 if stamp > 100_000_000_000 else stamp,
                                            timezone.utc).astimezone()
        except (OverflowError, OSError, ValueError):
            continue
        parts = {"in": common.usage_int(tokens.get("inputTokens")),
                 "out": common.usage_int(tokens.get("outputTokens")),
                 "cr": common.usage_int(tokens.get("cacheReadTokens")),
                 "cw": common.usage_int(tokens.get("cacheWriteTokens")),
                 "reason": 0}
        total = sum(parts.values())
        if total <= 0:
            continue
        cents = common.number(tokens.get("totalCents"))
        cost = cents / 100.0 if cents is not None and cents >= 0 else 0.0
        model = event.get("model")
        model = model.strip() if isinstance(model, str) and model.strip() else "unknown"
        day = days.setdefault(moment.date().isoformat(),
                              dict(_empty_tokens(), requests=0, models={}, hours=[0] * 24))
        day["tokens"] += total
        day["cost"] += cost
        day["requests"] += 1
        day["hours"][moment.hour] += total
        row = day["models"].setdefault(model, _empty_tokens())
        row["tokens"] += total
        row["cost"] += cost
        for field, value in parts.items():
            day[field] += value
            row[field] += value
    return common.usage_from_days(days, Ranges(ctx.now_datetime()))


def _overlap(previous, current):
    """上一页末尾和这一页开头重复了几条（翻页期间有新事件进来，整体往后挪）。"""
    for count in range(min(len(previous), len(current)), 0, -1):
        if previous[-count:] == current[:count]:
            return count
    return 0


def _fetch_events(ctx, sess):
    """从今年 1 月 1 日零点到现在的全部用量事件，分页拉，最多 MAX_PAGES 页。"""
    now = ctx.now_datetime().astimezone()
    start = now.replace(month=1, day=1, hour=0, minute=0, second=0, microsecond=0)
    headers = {"Cookie": sess["cookie"], "Origin": BASE}
    pages, expected, finished = [], None, False
    for page in range(1, MAX_PAGES + 1):
        payload = common.json_request(
            ctx, BASE + "/api/dashboard/get-filtered-usage-events", headers=headers, method="POST",
            timeout=15, max_bytes=16 * 1024 * 1024,
            body={"page": page, "pageSize": PAGE_SIZE, "startDate": str(int(start.timestamp() * 1000)),
                  "endDate": str(int(now.timestamp() * 1000))})
        reported = common.integer(payload.get("totalUsageEventsCount")) if isinstance(payload, dict) else None
        if reported is not None and reported < 0:
            raise ValueError("cursor usage event count cannot be negative")
        if reported is not None:
            if expected is not None and reported != expected:
                raise ValueError("cursor usage pagination count changed")
            expected = reported
        events = payload.get("usageEventsDisplay") if isinstance(payload, dict) else None
        if not isinstance(events, list):
            raise ValueError("cursor usage events response was invalid")
        if not events:
            finished = True
            break
        pages.append(events)
        if len(events) < PAGE_SIZE:
            finished = True
            break
    if not finished:
        raise ValueError("cursor usage pagination did not complete")
    flat = [event for page in pages for event in page]
    if expected is None or len(flat) == expected:
        return flat
    if len(flat) < expected:
        raise ValueError("cursor usage pagination was incomplete")
    # 多出来的是翻页时被挤到下一页的重复事件：按页边界去掉重叠部分，去完必须正好等于总数
    extra = len(flat) - expected
    merged = list(pages[0])
    for index in range(1, len(pages)):
        cut = min(_overlap(pages[index - 1], pages[index]), extra)
        merged.extend(pages[index][cut:])
        extra -= cut
    if extra or len(merged) != expected:
        raise ValueError("cursor usage pagination was inconsistent")
    return merged


def _previous_usage(ctx, marker, identity):
    """逐日用量这次没拉成时，沿用同一账号上次存下的。"""
    entry = common.cache_entry(PROVIDER)
    if not _same_account(entry, marker, identity):
        return None
    usage = (entry.get("quota") or {}).get("usage")
    if not isinstance(usage, dict):
        return None
    days = usage.get("days")
    if isinstance(days, dict) and days:
        return common.usage_from_days(days, Ranges(ctx.now_datetime()))
    ranges = usage.get("ranges")
    if isinstance(ranges, dict) and any(
            isinstance(row, dict) and (common.usage_int(row.get("tokens")) > 0
                                       or common.usage_int(row.get("requests")) > 0)
            for row in ranges.values()):
        return json.loads(json.dumps(usage))
    return None


# ---------------------------------------------------------------- 额度换算

def plan_name(raw):
    if not isinstance(raw, str) or not raw.strip():
        return None
    return "Cursor " + _PLAN_NAMES.get(raw.strip().lower(), raw.strip())


def _dict(value):
    return value if isinstance(value, dict) else {}


def normalize(summary, now, *, request_usage=None, user_info=None, sess=None):
    """/api/usage-summary（+ 老套餐的 /api/usage 请求次数）→ 额度。金额单位是美分。"""
    if not isinstance(summary, dict):
        return {}
    individual, team = _dict(summary.get("individualUsage")), _dict(summary.get("teamUsage"))
    plan = _dict(individual.get("plan"))

    used = common.number(plan.get("used")) or 0.0
    limit = common.number(plan.get("limit")) or 0.0
    auto_pct = common.percent(plan.get("autoPercentUsed"))
    api_pct = common.percent(plan.get("apiPercentUsed"))
    total_pct = common.percent(plan.get("totalPercentUsed"))
    if total_pct is None and auto_pct is not None and api_pct is not None:
        total_pct = common.percent((auto_pct + api_pct) / 2)
    if total_pct is None:
        total_pct = api_pct if api_pct is not None else auto_pct
    if total_pct is None and limit > 0:
        total_pct = common.percent(used / limit * 100)
    if total_pct is None:
        for block in (_dict(individual.get("overall")), _dict(team.get("pooled"))):
            block_used, block_limit = common.number(block.get("used")), common.number(block.get("limit"))
            if block_used is not None and block_limit is not None and block_limit > 0:
                total_pct = common.percent(block_used / block_limit * 100)
                used, limit = block_used, block_limit
                break
    total_pct = total_pct if total_pct is not None else 0.0

    # 老套餐按请求次数计（gpt-4 那一栏）
    requests = _dict(_dict(request_usage).get("gpt-4"))
    requests_used = common.number(requests.get("numRequestsTotal")
                                  if requests.get("numRequestsTotal") is not None
                                  else requests.get("numRequests"))
    requests_limit = common.number(requests.get("maxRequestUsage"))
    by_requests = requests_used is not None and requests_limit is not None and requests_limit > 0

    start, end = common.epoch(summary.get("billingCycleStart")), common.epoch(summary.get("billingCycleEnd"))
    minutes = int((end - start) / 60) if start and end and end > start else None
    details = []
    if by_requests:
        windows = [common.window("cursor-total", "总额度", requests_used / requests_limit * 100, end, minutes,
                                 f"{int(requests_used)} / {int(requests_limit)} requests")]
    else:
        # plan.used 常常就是套餐面额，和百分比差得多时按第三方模型百分比折算实际花费
        spent = used
        if limit > 0 and abs(used / limit * 100 - total_pct) > 5:
            spent = limit * (api_pct if api_pct is not None else total_pct) / 100.0
        windows = []
        if auto_pct is not None:
            windows.append(common.window("cursor-auto", "Cursor 模型", auto_pct, end, minutes))
        if api_pct is not None:
            windows.append(common.window("cursor-api", "第三方模型", api_pct, end, minutes))
        if limit > 0:
            details.append({"label": "套餐用量",
                            "value": f"{common.money(spent / 100)} / {common.money(limit / 100)}"})

    on_demand, team_on_demand = _dict(individual.get("onDemand")), _dict(team.get("onDemand"))
    on_used = common.number(on_demand.get("used")) or 0.0
    on_limit = common.number(on_demand.get("limit"))
    if not on_limit or on_limit <= 0:
        team_limit = common.number(team_on_demand.get("limit"))
        if team_limit and team_limit > 0:
            on_used, on_limit = common.number(team_on_demand.get("used")) or 0.0, team_limit
    if on_limit and on_limit > 0:
        details.append({"label": "按量预算",
                        "value": f"{common.money(on_used / 100)} / {common.money(on_limit / 100)}"})

    return {
        "available": True,
        "plan": plan_name(summary.get("membershipType")),
        "account": _dict(user_info).get("email") or _dict(sess).get("account"),
        "windows": windows,
        "details": details,
        "source": "cursor-api",
        "updated": int(now),
        "stale": False,
    }


# ---------------------------------------------------------------- 查询

def _cached_for(identity, marker, max_age, now, stale=False):
    """同一凭据的缓存；凭据相同但账号对不上（同一 Cookie 换了号）时返回 {}。"""
    cached = common.cached_quota(PROVIDER, marker, max_age, now, stale=stale)
    if not cached:
        return None
    entry = common.cache_entry(PROVIDER)
    if entry and entry.get("marker") == marker and not _same_account(entry, marker, identity):
        return {}
    return cached


def fetch_quota(ctx, sess):
    """用这份凭据查一次（5 分钟内有缓存就用缓存，联网失败用 1 小时内的缓存兜底）。"""
    from . import grok_bot

    marker = common.marker("cursor-usage-v1", sess["marker"])
    request = _identity(sess)
    if request["conflict"]:
        return {}
    now = ctx.now()
    cached = _cached_for(request, marker, TTL, now)
    if cached is not None:
        return cached
    headers = {"Cookie": sess["cookie"]}
    try:
        summary = common.json_request(ctx, BASE + "/api/usage-summary", headers=headers)
        user_info = request_usage = sand = None
        try:
            user_info = common.json_request(ctx, BASE + "/api/auth/me", headers=headers)
        except Exception:
            pass
        identity = _identity(sess, user_info)
        if identity["conflict"]:
            return {}
        user_id = user_info.get("sub") if isinstance(user_info, dict) else None
        user_id = user_id or sess.get("subject") or sess.get("user_id")
        if isinstance(user_id, str) and user_id:
            try:
                request_usage = common.json_request(
                    ctx, BASE + "/api/usage?user=" + quote(user_id.rsplit("|", 1)[-1], safe=""),
                    headers=headers)
            except Exception:
                pass
        try:
            sand = common.json_request(ctx, BASE + "/api/dashboard/get-sand-usage-status",
                                       headers={**headers, "Origin": BASE}, method="POST", body={})
        except Exception:
            pass
        usage_ok = False
        try:
            usage = usage_from_events(ctx, _fetch_events(ctx, sess))
            usage_ok = True
        except Exception:
            usage = _previous_usage(ctx, marker, identity)
        if usage is None:
            usage = common.usage_from_days({}, Ranges(ctx.now_datetime()))
        quota = normalize(summary, now, request_usage=request_usage, user_info=user_info, sess=sess)
        account = quota.get("account")
        if not (isinstance(account, str) and "@" in account):
            # 这次没拿到邮箱：同一账号上次存过邮箱就沿用
            entry = common.cache_entry(PROVIDER)
            if _same_account(entry, marker, identity):
                saved = (entry.get("quota") or {}).get("account")
                if isinstance(saved, str) and "@" in saved:
                    quota["account"] = saved.strip()
        quota["usage"] = usage
        common.save_quota(PROVIDER, marker, quota, now,
                          extra_entry={"sub_marker": identity["sub_marker"], "usage_ok": usage_ok})
        # Grok Bot 用 Cursor 账号登录时，它的周期额度也在这个接口里，顺手存进 Grok Bot 的缓存
        bot = grok_bot.normalize_sand(sand, now)
        if bot:
            common.save_quota(grok_bot.PROVIDER, marker, bot, now)
        return quota
    except Exception:
        fallback = _cached_for(request, marker, FALLBACK_TTL, now, stale=True)
        if fallback is not None:
            return fallback
        raise


# ---------------------------------------------------------------- 与 Grok Bot 一起跑

_BUNDLE_LOCK = threading.Lock()


def _run_bundle(ctx):
    from . import grok_bot

    outcome = {"cursor": {}, "grok_bot": {}, "errors": {}, "state": {}}
    if common.provider_enabled(ctx, PROVIDER):
        sess = session(ctx)
        try:
            outcome["cursor"] = fetch_quota(ctx, sess) if sess else {}
        except Exception as error:
            outcome["errors"]["cursor_quota"] = error
        if sess:
            # 查询前后各认一次账号：查询期间换了号，这次的结果不算数
            before = request_identity(sess, outcome["cursor"])
            after = request_identity(session(ctx), use_cache=False)
            consistent = identities_consistent(before, after)
            if not consistent:
                outcome["cursor"] = {}
            outcome["state"] = {"request_info": before, "current_info": after, "consistent": consistent}
        else:
            outcome["state"] = {"request_info": None, "current_info": None, "consistent": True}
    if common.provider_enabled(ctx, grok_bot.PROVIDER):
        try:
            outcome["grok_bot"] = grok_bot.native_quota(ctx)
        except Exception as error:
            outcome["errors"]["grok_bot_quota"] = error
    return outcome


def _shared(ctx):
    """同一轮（同一个 ctx）里 Cursor 和 Grok Bot 只跑一次：先 Cursor 后 Grok Bot，谁先来谁触发，另一个等结果。"""
    with _BUNDLE_LOCK:
        holder = ctx.__dict__.setdefault("_cursor_bundle", {"lock": threading.Lock()})
    with holder["lock"]:
        if "outcome" not in holder:
            try:
                holder["outcome"] = _run_bundle(ctx)
            except Exception as error:
                # 读凭据、认账号这些步骤出错：与旧脚本一样整组只记一条 Cursor 错误，Grok Bot 为空，
                # 也不让等着的 Grok Bot 线程把整组再跑一遍
                holder["outcome"] = {"cursor": {}, "grok_bot": {}, "errors": {"cursor_quota": error}, "state": {}}
    return holder["outcome"]


def bundle(ctx):
    """这一轮两个来源的结果、出错信息，以及 Cursor 查询前后的账号身份（逐日用量看板据此决定用不用这次的逐日数据）。"""
    outcome = _shared(ctx)
    return {"cursor": outcome["cursor"], "grok_bot": outcome["grok_bot"],
            "errors": {key: f"{type(error).__name__}: {error}" for key, error in outcome["errors"].items()},
            "state": outcome["state"]}


def fetch(ctx):
    outcome = _shared(ctx)
    if "cursor_quota" in outcome["errors"]:
        raise outcome["errors"]["cursor_quota"]
    return outcome["cursor"]
