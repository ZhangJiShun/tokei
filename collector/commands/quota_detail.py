"""额度周期详情（`--quota-detail`）：每个额度周期里用了多少 token、花了多少、占了百分之几。
规格见 docs/collector-spec/commands.md 第 6 节。"""

import bisect
import hashlib
import json
import math
import os
import re
import tempfile
from datetime import datetime, timedelta

from ..core import paths
from ..core.timeutil import epoch as iso_epoch
from ..core.timeutil import parse_timestamp
from ..quotas import common
from . import quota_cycles as cycles_mod
from .quota_cycles import (ANTIGRAVITY_WINDOWS, CLAUDE_ACCOUNT_PREFIX, CYCLE_HISTORY, FALLBACK_TTL, JITTER,
                           QUOTA_TOOLS, AnchorLock, AnchorReadError)

SELF_DEVICE = "本机"
# 额度页「用量趋势」里出现的工具：(工具 id, 账本里的来源 id…)。WorkBuddy 国际版是同一个产品，数字按和算。
TREND_TOOLS = (("claude", ("claude",)), ("codex", ("codex",)), ("grok", ("grok",)),
               ("workbuddy", ("workbuddy", "workbuddy_ai")))
MAX_TOKENS = 100_000_000   # 单次生成的 token 上界，超了就是解析错位
MIN_STAMP = 1_577_836_800  # 2020-01-01，更早的时间戳必然是错位
_ORG_RE = re.compile(r'"ownerOrganizationUuid"\s*:\s*"([0-9A-Za-z-]{8,64})"')
_UUID_RE = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
_SUBAGENT_MARK = os.sep + "subagents" + os.sep


def user_file(name, env=None):
    return (os.environ.get(env) if env else None) or os.path.join(paths.user_dir(), name)


# ---------------------------------------------------------------- 本机与对端的账本

def quota_cost(value):
    """只有有限的非负成本才能进公开 JSON。"""
    if isinstance(value, bool):
        return None
    try:
        amount = float(value)
    except (TypeError, ValueError, OverflowError):
        return None
    return amount if math.isfinite(amount) and amount >= 0 else None


def day_tokens(tool, entry):
    """一天的 token 数。三个工具口径不同，别混。"""
    if not isinstance(entry, dict):
        return 0
    if tool == "claude":
        return sum(int(entry.get(k, 0) or 0) for k in ("in", "out", "cr", "cw"))
    if tool == "codex":   # 账本里 codex 的 in 已含 cached，再加 cached 会翻倍
        return sum(int(entry.get(k, 0) or 0) for k in ("in", "out"))
    if entry.get("tokens") is not None:
        return int(entry["tokens"] or 0)
    return sum(int(entry.get(k, 0) or 0) for k in ("in", "out", "cr", "reason"))


def daily_from_tools(tools):
    """账本日表 → {日: {"c","x","g": 窗口 token, "t": {工具 id: token}, "cr": {工具 id: 积分}}}。"""
    out = {}
    for tool, key in QUOTA_TOOLS:
        for day, entry in (tools.get(tool) or {}).items():
            if isinstance(entry, dict):
                out.setdefault(day, {k: 0 for _t, k in QUOTA_TOOLS})[key] = day_tokens(tool, entry)
    for tool, sources in TREND_TOOLS:
        for source in sources:
            for day, entry in (tools.get(source) or {}).items():
                if not isinstance(entry, dict):
                    continue
                row = out.setdefault(day, {k: 0 for _t, k in QUOTA_TOOLS})
                tokens = row.setdefault("t", {})
                tokens[tool] = tokens.get(tool, 0) + day_tokens(source, entry)
                credits = float(entry.get("credits", 0) or 0)
                if credits > 0:
                    bucket = row.setdefault("cr", {})
                    bucket[tool] = round(bucket.get(tool, 0.0) + credits, 2)
    return out


def snapshot_filename(device_id):
    if not isinstance(device_id, str):
        return None
    value = device_id.strip()
    if (not value or value in (".", "..") or len(value) > 128
            or any(ch in "/\\\0" or ord(ch) < 32 for ch in value)):
        return None
    return f"{value}.json"


def device_ledgers(own_tools, config):
    """→ ([(设备名, 账本 tools, 快照, 日表)], [对端锚点表])。本机快照为 None。

    额度百分比是账号级的，只算本机会对不上（活儿可能全在另一台机器上干的）。"""
    own_tools = own_tools if isinstance(own_tools, dict) else {}
    devices = [(SELF_DEVICE, own_tools, None, daily_from_tools(own_tools))]
    peer_anchors = []
    config = config if isinstance(config, dict) else {}
    sync_dir = os.path.expanduser(config.get("sync_dir") or "") or os.path.join(paths.user_dir(), "sync")
    own = snapshot_filename(config.get("device_id", "")) or ""
    try:
        names = sorted(os.listdir(sync_dir))
    except OSError:
        return devices, peer_anchors
    for name in names:
        if not name.endswith(".json") or name.casefold() == own.casefold():
            continue   # 自己那份快照是本地账本的副本，再算一遍就是双倍
        try:
            with open(os.path.join(sync_dir, name), "r", encoding="utf-8") as handle:
                snapshot = json.load(handle)
        except (OSError, ValueError):
            continue
        if not isinstance(snapshot, dict):
            continue
        incoming = snapshot.get("_quota_anchors")
        if isinstance(incoming, dict):
            peer_anchors.append(incoming)
        tools = (snapshot.get("_ledger") or {}).get("tools")
        if isinstance(tools, dict) and tools:
            devices.append((snapshot.get("_device") or name[:-5], tools, snapshot, daily_from_tools(tools)))
    return devices, peer_anchors


# ---------------------------------------------------------------- 窗口内的 token

def local_day_range(day_key):
    base = datetime.strptime(day_key, "%Y-%m-%d")
    return int(base.astimezone().timestamp()), int((base + timedelta(days=1)).astimezone().timestamp())


def window_days(start, end):
    """[start, end) 覆盖的本地自然日 → (完整落在窗口内的, 只覆盖一部分的)。"""
    interior, boundary = set(), []
    cursor = datetime.fromtimestamp(start).date()
    last = datetime.fromtimestamp(max(end - 1, start)).date()
    while cursor <= last:
        key = cursor.isoformat()
        day_start, day_end = local_day_range(key)
        if day_start >= start and day_end <= end:
            interior.add(key)
        else:
            boundary.append(key)
        cursor += timedelta(days=1)
    return interior, boundary


def day_hour_bounds(day_key, start, end):
    """该自然日与 [start, end) 相交的小时下标 [lo, hi)；无交集返回 None。"""
    day_start, day_end = local_day_range(day_key)
    lo, hi = max(start, day_start), min(end, day_end)
    if lo >= hi:
        return None
    lo_hour = 0 if lo <= day_start else datetime.fromtimestamp(lo).hour
    if hi >= day_end:
        hi_hour = 24
    else:
        moment = datetime.fromtimestamp(hi)
        hi_hour = moment.hour + (1 if moment.minute or moment.second else 0)
    return lo_hour, max(hi_hour, lo_hour + 1)


def peer_boundary(tools, tool, day_key, bounds, day_total):
    """没有事件缓存时：有 hours[24] 就按小时切，没有就按覆盖小时数折算。"""
    lo_hour, hi_hour = bounds
    entry = (tools.get(tool) or {}).get(day_key)
    hours = entry.get("hours") if isinstance(entry, dict) else None
    if isinstance(hours, list) and len(hours) >= 24:
        return sum(int(hours[h] or 0) for h in range(lo_hour, hi_hour)), False
    return day_total * (hi_hour - lo_hour) // 24, True


def day_cost(tools, tool, day_key):
    entry = (tools.get(tool) or {}).get(day_key)
    return quota_cost(entry.get("cost")) if isinstance(entry, dict) else None


def window_tokens(devices, tool, key, start, end, self_events):
    """→ (token, 各设备 token, 是否估算, 可选美元估算)。

    整日取账本；本机的半天优先用带时间戳的事件（事件的 token/成本总量和账本对得上才算数），
    对端和 Grok 用 hours 或按覆盖小时数折算，并标明是估算。"""
    interior, boundary = window_days(start, end)
    self_by_day, self_totals, self_cost_by_day, self_costs, missing_cost = {}, {}, {}, {}, set()
    boundary_days = set(boundary)
    for event in self_events or ():
        day = event[1]
        if day not in boundary_days:
            continue
        ts, amount = event[0], event[2]
        self_totals[day] = self_totals.get(day, 0) + amount
        event_cost = quota_cost(event[3]) if len(event) > 3 else None
        if event_cost is None:
            missing_cost.add(day)
        else:
            self_costs[day] = self_costs.get(day, 0.0) + event_cost
        if start <= ts < end and day not in interior:
            self_by_day[day] = self_by_day.get(day, 0) + amount
            if event_cost is not None:
                self_cost_by_day[day] = self_cost_by_day.get(day, 0.0) + event_cost

    per_device, approx, cost, cost_known = {}, False, 0.0, True
    for name, tools, _snapshot, daily in devices:
        own = name == SELF_DEVICE and self_events is not None
        total = sum(int((daily.get(day) or {}).get(key, 0)) for day in interior)
        for day in interior:
            if int((daily.get(day) or {}).get(key, 0)) <= 0:
                continue
            value = day_cost(tools, tool, day)
            if value is None:
                cost_known = False
            else:
                cost += value
        for day in boundary:
            bounds = day_hour_bounds(day, start, end)
            if bounds is None:
                continue
            day_total = int((daily.get(day) or {}).get(key, 0))
            complete_tokens = own and self_totals.get(day, 0) == day_total
            if own and (self_by_day.get(day) or not day_total or complete_tokens):
                amount = self_by_day.get(day, 0)
            else:
                amount, guessed = peer_boundary(tools, tool, day, bounds, day_total)
                approx = approx or (guessed and amount > 0)
            total += amount
            if day_total > 0 and amount > 0:
                value = day_cost(tools, tool, day)
                if value is None:
                    cost_known = False
                    continue
                complete_cost = (complete_tokens and day not in missing_cost
                                 and math.isclose(self_costs.get(day, 0), value, rel_tol=1e-9, abs_tol=0.0001))
                if complete_cost and 0 < amount < day_total:
                    cost += self_cost_by_day.get(day, 0.0)
                else:
                    cost += value * max(0.0, min(amount / day_total, 1.0))
        per_device[name] = total
    final_cost = round(cost, 4) if cost_known and math.isfinite(cost) else None
    return sum(per_device.values()), per_device, approx, final_cost


# ---------------------------------------------------------------- 额度读数

def tool_reading(source, tool):
    """从一份额度数据 / 同步快照里取 (已用%, 重置时刻, 读数时间, 窗口)；取不到返回 None。"""
    data = (source or {}).get(tool) or {}
    window = "week"
    if tool == "claude":
        if data.get("q7_stale"):
            return None
        used, reset, updated = data.get("q7"), data.get("q7_reset"), data.get("q_updated")
    elif tool == "codex":
        if data.get("pw_stale"):
            return None
        used, reset, updated = data.get("pw"), data.get("rw"), data.get("q_updated")
    else:
        window = data.get("window")
        if data.get("stale") or window not in ("week", "month"):
            return None
        used, reset, updated = data.get("pct"), data.get("reset"), data.get("q_updated")
    if not isinstance(reset, (int, float)):
        reset = iso_epoch(reset) if isinstance(reset, str) else None
    if not isinstance(reset, (int, float)) or reset <= 0:
        return None
    return used, int(reset), int(updated or 0), window


def current_used(payload, devices, tool, reset, window, now):
    """只认属于这个窗口的当前读数；本机优先，缺订阅时用同步过来的。"""
    def matching(source):
        reading = tool_reading(source, tool)
        if reading is None:
            return None
        used, reading_reset, updated, reading_window = reading
        if (reading_window == window and reading_reset > now and abs(reading_reset - reset) <= JITTER
                and updated <= now + JITTER and type(used) in (int, float) and 0 <= used <= 100):
            return reading
        return None

    local = matching(payload)
    if local is not None:
        return local[0]
    peers = (matching(snapshot) for _name, _tools, snapshot, _daily in devices if snapshot)
    latest = max((r for r in peers if r is not None), key=lambda r: r[2], default=None)
    return latest[0] if latest else None


# ---------------------------------------------------------------- Claude 多账号

def claude_accounts(payload):
    """payload.claude.accounts 里有两个以上账号才返回；每项要有组织 ID。"""
    accounts = ((payload or {}).get("claude") or {}).get("accounts")
    if not isinstance(accounts, list):
        return []
    rows = [a for a in accounts if isinstance(a, dict) and isinstance(a.get("org"), str) and a["org"]]
    return rows if len(rows) >= 2 else []


def _plain_number(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool)


def claude_accounts_from_file(path=None):
    """从 claude_accounts.json 构造至少两个账号的摘要，额度读数缺失时给细节页回退用。"""
    target = path or user_file("claude_accounts.json", "TOKEI_CLAUDE_ACCOUNTS_FILE")
    try:
        with open(target, "r", encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError):
        return []
    raw = data.get("accounts") if isinstance(data, dict) else None
    if not isinstance(raw, dict):
        return []
    rows = []
    for org, entry in raw.items():
        if not isinstance(org, str) or not org or not isinstance(entry, dict):
            continue
        updated = entry.get("updated") or 0
        cli_updated = entry.get("cliUpdated") or 0
        use_cli = (_plain_number(cli_updated) and _plain_number(updated) and cli_updated > updated
                   and (entry.get("cliQ5") is not None or entry.get("cliQ7") is not None))
        use_cli_q7 = use_cli and entry.get("cliQ7") is not None
        q7 = entry.get("cliQ7") if use_cli_q7 else entry.get("q7")
        q7_reset = entry.get("cliQ7Reset") if use_cli_q7 else entry.get("q7Reset")
        item = {"org": org, "q_updated": cli_updated if use_cli else updated}
        if isinstance(entry.get("number"), int) and not isinstance(entry.get("number"), bool):
            item["number"] = entry["number"]
        if _plain_number(q7):
            item["q7"] = q7
        if _plain_number(q7_reset):
            item["q7_reset"] = q7_reset
        rows.append(item)
    rows.sort(key=lambda r: (r.get("number", 0), r["org"]))
    return rows if len(rows) >= 2 else []


def account_segments(path=None):
    """换号时间线 → [(起, 止, 组织ID)]；止为 None 表示到现在。读不到返回 []。"""
    try:
        with open(path or user_file("claude_accounts.json", "TOKEI_CLAUDE_ACCOUNTS_FILE"), "r",
                  encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError):
        return []
    rows = data.get("timeline") if isinstance(data, dict) else None
    switches = sorted(((int(r["t"]), str(r["org"])) for r in rows or ()
                       if isinstance(r, dict) and isinstance(r.get("t"), (int, float)) and r.get("org")),
                      key=lambda item: item[0])
    return [(t, switches[i + 1][0] if i + 1 < len(switches) else None, org)
            for i, (t, org) in enumerate(switches)]


def log_retention_days():
    """Claude Code 按文件最后修改时间清理旧会话日志，默认 30 天，可在 settings.json 里改。"""
    try:
        with open(os.path.join(paths.home(), ".claude", "settings.json"), "r", encoding="utf-8") as handle:
            days = json.load(handle).get("cleanupPeriodDays")
    except (OSError, ValueError, AttributeError):
        return 30
    return days if isinstance(days, int) and not isinstance(days, bool) and days > 0 else 30


def file_orgs(file_paths, cache_path=None):
    """{路径: 该文件里出现过的组织 ID}。按 mtime:size 缓存，只重读变过的文件。"""
    cache_path = cache_path or user_file("claude_session_orgs.json", "TOKEI_CLAUDE_SESSION_ORGS_FILE")
    try:
        with open(cache_path, "r", encoding="utf-8") as handle:
            stored = json.load(handle).get("files")
    except (OSError, ValueError, AttributeError):
        stored = None
    stored = stored if isinstance(stored, dict) else {}
    result, fresh, changed = {}, {}, False
    if not file_paths:
        return result
    for path in file_paths:
        try:
            st = os.stat(path)
        except OSError:
            continue
        signature = f"{st.st_mtime}:{st.st_size}"
        hit = stored.get(path)
        if isinstance(hit, dict) and hit.get("sig") == signature and isinstance(hit.get("orgs"), list):
            orgs = hit["orgs"]
        else:
            found = set()
            try:
                with open(path, "r", encoding="utf-8", errors="ignore") as handle:
                    for line in handle:
                        if "ownerOrganizationUuid" in line:
                            found.update(_ORG_RE.findall(line))
            except OSError:
                continue
            orgs = sorted(found)
            changed = True
        fresh[path] = {"sig": signature, "orgs": orgs}
        result[path] = orgs
    if changed or len(fresh) != len(stored):
        try:
            common.write_json(cache_path, {"version": 1, "files": fresh})
        except OSError:
            pass
    return result


def path_resolver(orgs_by_path):
    """→ resolve(路径) = (组织 ID 或 None, 'tag'|'inherit'|None)。文件里出现不止一个账号时不下结论。"""
    sessions = {}
    for path in orgs_by_path:
        parent_dir = os.path.basename(os.path.dirname(path))
        if "scratchpad" not in parent_dir and _SUBAGENT_MARK not in path:
            sessions.setdefault(os.path.splitext(os.path.basename(path))[0], path)
    memo = {}

    def resolve(path, depth=0):
        if path in memo:
            return memo[path]
        orgs = orgs_by_path.get(path) or []
        answer = (None, None)
        if len(orgs) == 1:
            answer = (orgs[0], "tag")
        elif not orgs and depth < 4:
            parent = None
            if _SUBAGENT_MARK in path:
                parent = path.split(_SUBAGENT_MARK)[0] + ".jsonl"
            else:
                folder = os.path.basename(os.path.dirname(path))
                match = _UUID_RE.search(folder) if "scratchpad" in folder else None
                parent = sessions.get(match.group(0)) if match else None
            if parent and parent != path:
                org, _layer = resolve(parent, depth + 1)
                if org:
                    answer = (org, "inherit")
        memo[path] = answer
        return answer

    return resolve


def segment_org(segments, ts):
    for lo, hi, who in segments:
        if lo <= ts and (hi is None or ts < hi):
            return who
    return None


def window_attribution(events, resolve, segments, start, end):
    """周期里的 token 和成本归到各账号：换号时间线优先，盖不到的用文件自带标记，再继承主会话。
    → ({组织ID: token}, 未知 token, {层: token}, {组织ID: 成本或 None})。"""
    by_org, unknown, cost_by_org = {}, 0, {}
    layers = {"tag": 0, "inherit": 0, "timeline": 0, "conflict": 0}
    for ts, _day, amount, cost, path in events:
        if not start <= ts < end:
            continue
        org = segment_org(segments, ts)
        if org:
            layer = "timeline"
            tagged = resolve(path)[0]
            if tagged and tagged != org:
                layers["conflict"] += amount
        else:
            org, layer = resolve(path)
        if not org:
            unknown += amount
            continue
        by_org[org] = by_org.get(org, 0) + amount
        layers[layer] += amount
        if cost is None:
            cost_by_org[org] = None
        elif cost_by_org.get(org, 0.0) is not None:
            cost_by_org[org] = cost_by_org.get(org, 0.0) + cost
    return by_org, unknown, layers, cost_by_org


def flag_suspect(cycles, factor=3.0, min_pct=5, min_samples=3):
    """token ÷ 已用% 和其他周期差三倍以上，多半是归属出了岔子。样本太少不下结论。"""
    ratios = [c["tokens"] / c["used_pct"] for c in cycles
              if c.get("tokens_known") and (c.get("used_pct") or 0) >= min_pct and c.get("tokens")]
    if len(ratios) < min_samples:
        return
    ratios.sort()
    median = ratios[len(ratios) // 2]
    for c in cycles:
        if c.get("tokens_known") and (c.get("used_pct") or 0) >= min_pct and c.get("tokens"):
            ratio = c["tokens"] / c["used_pct"]
            if ratio > median * factor or ratio < median / factor:
                c["suspect"] = True


def record_account_anchors(anchors, accounts, now):
    """每个账号的周额度读数记成各自的锚点。没登录的账号读数停在过去，只要重置时间还没到就照记。"""
    dirty = False
    for account in accounts:
        used, reset = account.get("q7"), account.get("q7_reset")
        if not isinstance(used, (int, float)) or not isinstance(reset, (int, float)) or reset <= now:
            continue
        seen = int(account.get("q_updated") or 0) or now
        dirty |= cycles_mod.record_anchor(anchors, CLAUDE_ACCOUNT_PREFIX + account["org"], int(reset), used, seen)
    return dirty


# ---------------------------------------------------------------- Antigravity

def antigravity_readings(payload, now, *, allow_cached=False):
    quota = (payload or {}).get("antigravity") or {}
    if not quota.get("available"):
        return {}
    observed = now
    if quota.get("stale"):
        updated = quota.get("updated")
        if (not allow_cached or quota.get("source") != "cache" or type(updated) is not int
                or not 0 <= now - updated <= FALLBACK_TTL):
            return {}
        observed = updated
    known = {key: 7 * 86400 for key, _title, _window in cycles_mod.antigravity_windows()}
    readings = {}
    for row in quota.get("windows") or []:
        if (not isinstance(row, dict) or row.get("id") not in known
                or row.get("usage_known") is False or row.get("stale") is True):
            continue
        used, reset = row.get("used_pct"), row.get("reset")
        if (type(used) not in (int, float) or not math.isfinite(used) or not 0 <= used <= 100
                or type(reset) not in (int, float) or not math.isfinite(reset)
                or reset <= now or reset > observed + known[row["id"]] + JITTER):
            continue
        readings[row["id"]] = (float(used), int(reset))
    return readings


def record_antigravity_readings(anchors, payload, now):
    """服务方可能把同一份读数给好几次刷新，用它的获取时间保住竞争观测的先后。"""
    updated = ((payload or {}).get("antigravity") or {}).get("updated")
    observed = updated if type(updated) is int and 0 < updated <= now else now
    dirty = False
    for key, (used, reset) in antigravity_readings(payload, now).items():
        dirty |= cycles_mod.record_anchor(anchors, key, reset, used, observed, window="week")
    return dirty


def usage_store_file():
    return os.path.join(paths.user_dir(), "antigravity_quota_usage.json")


def remember_antigravity_usage(entries, now):
    """把 Antigravity 会话库里的逐次生成记录单独留一份（日志被清理后还在），按稳定标识去重。
    只存 token 分项，之后价格修正了还能重算。→ {标识: [时刻, 模型, 输入, 输出, 缓存, 思考]}"""
    selected = {}
    for path, entry in (entries or {}).items():
        if not str(path).endswith(".db") or not isinstance(entry, dict) or entry.get("rank") != 3:
            continue
        sid = str(entry.get("sid") or os.path.basename(path))
        rank = (str(entry.get("updated") or ""), int(entry.get("mtime", 0)))
        if sid not in selected or rank > selected[sid][0]:
            selected[sid] = (rank, entry)
    path = usage_store_file()
    state = {"version": 1, "events": {}, "sources": {}}
    if not selected and not os.path.isfile(path):
        return {}
    try:
        try:
            with open(path, "r", encoding="utf-8") as handle:
                loaded = json.load(handle)
            if (isinstance(loaded, dict) and loaded.get("version") == 1 and isinstance(loaded.get("events"), dict)
                    and isinstance(loaded.get("sources"), dict)):
                state = loaded
        except (OSError, ValueError):
            pass
        changed = False
        for sid, (rank, entry) in selected.items():
            source = hashlib.sha256(sid.encode()).hexdigest()[:32]
            signature = str(entry.get("sig") or "")
            previous = state["sources"].get(source)
            previous_signature = previous.get("sig") if isinstance(previous, dict) else previous
            if signature and previous_signature == signature:
                continue
            previous_rank = ((str(previous.get("updated") or ""), int(previous.get("mtime", 0)))
                             if isinstance(previous, dict) else None)
            newer = previous_rank is None or rank >= previous_rank
            for event in entry.get("events") or []:
                if not isinstance(event, dict):
                    continue
                moment = parse_timestamp(event.get("ts", ""))
                values = [event.get(key) for key in ("in", "out", "cached", "thoughts")]
                model = event.get("model") or "unknown"
                if (moment is None or not event.get("id") or not isinstance(model, str)
                        or not model.isprintable() or len(model) > 120
                        or any(type(n) is not int or not 0 <= n <= MAX_TOKENS for n in values)
                        or values[2] > values[0]):
                    continue
                stamp = int(moment.timestamp())
                if not MIN_STAMP <= stamp <= now + 300:
                    continue
                identity = hashlib.sha256((sid + ":" + str(event["id"])).encode()).hexdigest()[:32]
                row = [stamp, model, *values]
                if (identity not in state["events"] or newer) and state["events"].get(identity) != row:
                    state["events"][identity] = row
                    changed = True
            if signature and newer:
                state["sources"][source] = {"sig": signature, "updated": rank[0], "mtime": rank[1]}
                changed = True
        if changed:
            cutoff = now - (CYCLE_HISTORY + 1) * 7 * 86400
            state["events"] = {key: row for key, row in state["events"].items()
                               if isinstance(row, list) and len(row) == 6 and isinstance(row[0], int)
                               and row[0] >= cutoff}
            os.makedirs(os.path.dirname(path), exist_ok=True)
            fd, temporary = tempfile.mkstemp(prefix=".antigravity-usage-", dir=os.path.dirname(path))
            try:
                with os.fdopen(fd, "w", encoding="utf-8") as handle:
                    json.dump(state, handle, ensure_ascii=False, separators=(",", ":"))
                os.replace(temporary, path)
            finally:
                if os.path.exists(temporary):
                    os.unlink(temporary)
    except OSError:
        pass
    return state["events"]


def antigravity_cycles(payload, entries, anchors, now, book, event_cost):
    windows = cycles_mod.antigravity_windows()
    if not any(anchors.get(key) for key, _title, _window in windows):
        return []
    rows = remember_antigravity_usage(entries, now)
    separate_argon = bool(anchors.get("antigravity-gemini-argon-weekly"))
    pools = {"gemini": [], "3p": [], "argon": []}
    unknown = []
    for row in rows.values():
        if not isinstance(row, list) or len(row) != 6:
            continue
        stamp, model, inp, out, cached, thoughts = row
        if (type(stamp) is not int or not isinstance(model, str)
                or any(type(n) is not int or not 0 <= n <= MAX_TOKENS for n in (inp, out, cached, thoughts))
                or cached > inp):
            continue
        if inp + out + thoughts == 0:
            continue
        resolved = str(book.resolve(model) or model).lower()
        family = model.casefold()
        if "gemini" in family:
            pool = "argon" if separate_argon and "argon" in resolved else "gemini"
        elif any(name in family for name in ("claude", "gpt", "openai", "opus", "sonnet", "haiku", "fable")):
            pool = "3p"
        else:
            unknown.append(stamp)
            continue
        pools[pool].append((stamp, inp + out + thoughts, event_cost(book, model, inp, out, cached, thoughts)))
    indexes = {}
    for pool, events in pools.items():
        events.sort()
        stamps, totals, costs = [], [0], [0.0]
        for stamp, amount, cost in events:
            stamps.append(stamp)
            totals.append(totals[-1] + amount)
            costs.append(costs[-1] + cost)
        indexes[pool] = stamps, totals, costs
    unknown.sort()
    quota = (payload or {}).get("antigravity") or {}
    cached_at = quota.get("updated") if quota.get("stale") else None
    readings = antigravity_readings(payload, now, allow_cached=True)
    result = []
    for key, title, _window in windows:
        pool = "argon" if "argon" in key else "3p" if "-3p-" in key else "gemini"
        stamps, totals, costs = indexes[pool]
        reading = readings.get(key)
        if reading and cached_at is not None:
            # 重试可能返回真实重置之前的缓存响应
            observed = anchors.get(key) or []
            latest = max((row.get("last_seen", 0) for row in observed), default=0)
            if not latest or any(abs(row["reset"] - reading[1]) > JITTER
                                 for row in observed if row.get("last_seen", 0) == latest):
                reading = None
        for start, end, peak, current, window in cycles_mod.anchor_cycles(
                anchors, key, CYCLE_HISTORY, now, active_reset=reading[1] if reading else None):
            through = min(end, now + 1)
            if start >= through:
                continue
            lo, hi = bisect.bisect_left(stamps, start), bisect.bisect_left(stamps, through)
            matched = current and reading is not None and abs(reading[1] - end) <= JITTER
            used = peak
            if current:
                used = reading[0] if matched else None
            complete = bisect.bisect_left(unknown, start) == bisect.bisect_left(unknown, through)
            cycle = {"tool": "antigravity", "window": window, "window_id": key, "window_title": title,
                     "start": start, "end": end, "used_pct": used, "tokens": totals[hi] - totals[lo],
                     "cost": round(max(0.0, costs[hi] - costs[lo]), 4),
                     "devices": {SELF_DEVICE: totals[hi] - totals[lo]}, "approx": not complete,
                     "current": current, "usage_scope": "local",
                     "projection_available": matched and cached_at is None}
            if matched and cached_at is not None:
                cycle["cached_reading_at"] = cached_at
            result.append(cycle)
    return result


# ---------------------------------------------------------------- 周期规格与总装

def cycle_specs(payload, devices, peer_anchors, now):
    """→ (能切出周期的工具, 一条锚点都没有的工具, 锚点表)，顺便把这次读到的锚点落盘。

    额度是账号级的，本机读不到就用同步过来的，所以每台设备的读数都记。落盘只写本机这轮亲眼读到的；
    对端锚点在落盘之后才并进来，免得把别人的记录反复回写成自己的观测。"""
    with AnchorLock():
        try:
            anchors = cycles_mod.load_anchors()
            persist = True
        except AnchorReadError:
            anchors, persist = {}, False
        dirty = False
        for tool, _key in QUOTA_TOOLS:
            for _name, _tools, snapshot, _daily in devices:
                reading = tool_reading(snapshot if snapshot else payload, tool)
                if reading:
                    dirty |= cycles_mod.record_anchor(anchors, tool, reading[1], reading[0], now, window=reading[3])
        dirty |= record_account_anchors(anchors, claude_accounts(payload), now)
        dirty |= record_antigravity_readings(anchors, payload, now)
        boundaries = {tool: [dict(row) for row in rows] for tool, rows in anchors.items()}
        for incoming in peer_anchors:
            cycles_mod.merge_anchors(boundaries, incoming)
        dirty |= cycles_mod.reconcile_peaks(anchors, boundaries, now)
        if persist and dirty:
            cycles_mod.save_anchors(anchors)
        for incoming in peer_anchors:
            cycles_mod.merge_anchors(anchors, incoming)
        cycles_mod.adopt_legacy_claude_anchors(anchors, claude_accounts(payload))
    charted = [tool for tool, _key in QUOTA_TOOLS if anchors.get(tool)]
    missing = [tool for tool, _key in QUOTA_TOOLS if not anchors.get(tool)]
    return charted, missing, anchors


def build_quota_detail(payload, own_tools, events, book, config=None, now=None):
    """payload：额度数据（claude q7、codex pw、grok pct、antigravity windows…，带 claude.accounts）；
    own_tools：本机账本的 tools；events：事件来源（见 quota_events.EventSource）；config：~/.tokei/config.json。"""
    now = int(datetime.now().timestamp()) if now is None else int(now)
    payload = payload if isinstance(payload, dict) else {}
    devices, peer_anchors = device_ledgers(own_tools, config)
    charted, missing, anchors = cycle_specs(payload, devices, peer_anchors, now)
    accounts = claude_accounts(payload)
    account_tools = [CLAUDE_ACCOUNT_PREFIX + a["org"] for a in accounts if anchors.get(CLAUDE_ACCOUNT_PREFIX + a["org"])]
    if accounts:
        charted = [tool for tool in charted if tool != "claude"]   # 两个账号的读数混在一条锚点里会张冠李戴，改按账号切
    charted = charted + account_tools

    planned = []
    for tool in charted:
        for start, end, used, current, window in cycles_mod.anchor_cycles(anchors, tool, CYCLE_HISTORY, now):
            planned.append((tool, start, end, used, current, window))

    codex_spans = [(s, e) for tool, s, e, _u, _c, _w in planned if tool == "codex"]
    keys = dict(QUOTA_TOOLS)
    tool_events, cycles = {}, []
    segments = account_segments() if account_tools else []
    attribution = {}
    claude_state = None
    for tool, start, end, used, current, window in planned:
        if tool.startswith(CLAUDE_ACCOUNT_PREFIX):
            org = tool[len(CLAUDE_ACCOUNT_PREFIX):]
            if claude_state is None:
                claude_events = events.claude(with_path=True)
                resolve = path_resolver(file_orgs(set(events.claude_paths()) | {e[4] for e in claude_events}))
                earliest = min((e[0] for e in claude_events), default=None)
                claude_state = (claude_events, resolve, earliest)
            claude_events, resolve, earliest = claude_state
            # 日志要覆盖到周期开头才算数：被清理的文件最后修改时间都早于「现在 - 保留天数」
            known = ((earliest is not None and earliest <= start)
                     or start >= now - log_retention_days() * 86400)
            if (start, end) not in attribution:
                attribution[(start, end)] = window_attribution(claude_events, resolve, segments, start, end)
            by_org, unknown, layers, cost_by_org = attribution[(start, end)]
            tokens = by_org.get(org, 0) if known else 0
            cycles.append({"tool": "claude", "account": org, "window": window, "start": start, "end": end,
                           "used_pct": used, "tokens": tokens, "cost": cost_by_org.get(org) if known else None,
                           "devices": {SELF_DEVICE: tokens}, "approx": False, "tokens_known": known,
                           "unattributed": unknown if known else 0, "attribution": layers if known else {},
                           "current": current})
            continue
        if tool not in tool_events:
            # Grok 没有带时间戳的事件缓存，只能靠账本的 hours
            tool_events[tool] = (events.claude() if tool == "claude"
                                 else events.codex(codex_spans) if tool == "codex" else None)
        tokens, per_device, approx, cost = window_tokens(devices, tool, keys[tool], start, end, tool_events[tool])
        if current:
            used = current_used(payload, devices, tool, end, window, now)
        cycles.append({"tool": tool, "window": window, "start": start, "end": end, "used_pct": used,
                       "tokens": tokens, "cost": cost, "devices": per_device, "approx": approx, "current": current,
                       "projection_available": current and used is not None})
    flag_suspect([c for c in cycles if c.get("account")])
    cycles.extend(antigravity_cycles(payload, events.gemini_entries(), anchors, now, book, events.gemini_cost))

    merged = {}
    for _name, _tools, _snapshot, daily in devices:
        for day, value in daily.items():
            agg = merged.setdefault(day, {key: 0 for _t, key in QUOTA_TOOLS})
            for _tool, key in QUOTA_TOOLS:
                agg[key] += value.get(key, 0)
            for field in ("t", "cr"):
                for tool, amount in (value.get(field) or {}).items():
                    bucket = agg.setdefault(field, {})
                    bucket[tool] = (round(bucket.get(tool, 0) + amount, 2) if field == "cr"
                                    else bucket.get(tool, 0) + int(amount))
    return {"daily": [dict(d=day, **value) for day, value in sorted(merged.items())], "cycles": cycles,
            "devices": [name for name, _tools, _snapshot, _daily in devices], "missing": missing, "now": now}
