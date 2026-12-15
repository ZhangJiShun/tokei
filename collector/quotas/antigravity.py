"""Antigravity：Gemini 和 Claude/GPT 两组模型的 5 小时、每周剩余额度。

读数有三个来处，按顺序：
1. 直连本机已在跑的语言服务（`agy acp`、桌面版 / IDE），问额度摘要和账号；
2. 直连不了时，在 agy 运行或在用期间跑它自带的只读命令 `agy -p /usage`（见 antigravity_probe.py）；
3. 合并表里的旧读数：同一窗口剩余只降不升（回升要隔 300 秒再确认），保留到窗口重置后一天。
口径见 docs/collector-spec/quota-antigravity.md。
"""

import glob
import hashlib
import json
import os
import re
import subprocess

from . import antigravity_probe as probe
from . import common

PROVIDER = "antigravity"
DIRECT_TTL = 300
TABLE_FILE = "antigravity_quota_table.json"
DIRS_FILE = "antigravity_dirs.json"
SCAN_FILE = "antigravity_scan_cache.json"

PS_TIMEOUT = 2.0
DIRECT_REQUEST_TIMEOUT = 1.0
DIRECT_BUDGET = 5.0
SCAN_MISS_TTL = 90           # ps 没找到时，90 秒内不再列进程

SAME_WINDOW_SLACK = 120
RISE_CONFIRM = 300
FRESH_5H_LEFT = 4 * 3600 + 55 * 60
STALE_IN_USE = 600
STALE_IDLE = probe.IDLE_PROBE_AGE + 600
DROP_AFTER_RESET = 86400

_SUMMARY_PATH = "/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary"
_STATUS_PATH = "/exa.language_server_pb.LanguageServerService/GetUserStatus"
_STATUS_BODY = {"metadata": {"ideName": "antigravity", "extensionName": "antigravity",
                             "ideVersion": "unknown", "locale": "en"}}

# 输出顺序固定：Gemini 5h、Gemini 周、Claude/GPT 5h、Claude/GPT 周；Argon 单模型周额度有才放最后
_WINDOWS = {
    "gemini-5h": ("Gemini 5h", 300),
    "gemini-weekly": ("Gemini 周", 10080),
    "3p-5h": ("Claude/GPT 5h", 300),
    "3p-weekly": ("Claude/GPT 周", 10080),
    "gemini-argon-weekly": ("Gemini 4 Argon 周", 10080),
}
_SHARED = ("gemini-5h", "gemini-weekly", "3p-5h", "3p-weekly")
_ARGON = "gemini-argon-weekly"


def _minutes(bucket_id):
    return _WINDOWS[bucket_id][1]


def _is_5h(bucket_id):
    return _minutes(bucket_id) == 300


# ---------------------------------------------------------------- 进程

def _flag(command, name):
    found = re.search(re.escape(name) + r'(?:=|\s+)(?:"([^"]+)"|\'([^\']+)\'|([^\s]+))', command, re.I)
    return next((group for group in found.groups() if group is not None), None) if found else None


def split_command(command):
    """命令行拆词；开头带引号的可执行路径（里面有空格）整体保留。"""
    text = str(command or "").strip()
    if text.startswith('"'):
        end = text.find('"', 1)
        if end > 0:
            return [text[1:end]] + text[end + 1:].split()
    return text.split()


def _program(token):
    name = re.split(r"[/\\]", str(token or "").strip().strip("\"'"))[-1].lower()
    return name[:-4] if name.endswith(".exe") else name


def process_mode(command):
    """ide（桌面版 / IDE 的语言服务）、acp、print（agy -p）、cli（交互式 agy）；都不是 → None。

    agy 只看命令行第一个词的程序名，`zsh -c "agy -p …"` 这种包装不算。
    """
    lower = str(command or "").lower()
    server = re.search(r"(^|[/\\])language(?:_|-)server(?:[_-][a-z0-9]+)*(?:\.exe)?\"?(?:\s|$)", lower)
    in_app = ("--app_data_dir" in lower and "antigravity" in lower) or any(
        mark in lower for mark in ("antigravity.app/", "/gemini.app/", "antigravity ide.app/"))
    if server and in_app:
        return "ide"
    words = split_command(command)
    if not words or _program(words[0]) != "agy":
        return None
    args = words[1:]
    if args and args[0] == "acp":
        return "acp"
    if any(arg == "-p" or arg.startswith("-p=") for arg in args):
        return "print"
    return "cli"


def parse_processes(output):
    """`ps -ax -o pid=,command=` 的输出 → Antigravity 相关进程。"""
    found = []
    for line in str(output or "").splitlines():
        match = re.match(r"^\s*(\d+)\s+(.+)$", line)
        if not match:
            continue
        command = match.group(2)
        mode = process_mode(command)
        if not mode:
            continue
        port = common.integer(_flag(command, "--extension_server_port"))
        if port is not None and not 0 < port <= 65535:
            port = None
        found.append({
            "pid": int(match.group(1)), "mode": mode, "kind": "ide" if mode == "ide" else "cli",
            "csrf_token": _flag(command, "--csrf_token") or "",
            "extension_port": port,
            "extension_csrf_token": _flag(command, "--extension_server_csrf_token"),
            "gemini_dir": _flag(command, "--gemini-dir") if mode != "ide" else None,
            "probe": mode == "print" and probe._is_probe_args(split_command(command)[1:]),
        })
    return found


def _time_left(ctx, deadline, cap):
    return cap if deadline is None else max(0.0, min(cap, deadline - ctx.monotonic()))


def listening_ports(ctx, pid, timeout=2.0):
    if timeout is not None and timeout <= 0:
        return []
    lsof = next((path for path in ("/usr/sbin/lsof", "/usr/bin/lsof")
                 if os.path.isfile(path) and os.access(path, os.X_OK)), None)
    if not lsof:
        return []
    try:
        result = ctx.run([lsof, "-nP", "-iTCP", "-sTCP:LISTEN", "-a", "-p", str(pid)],
                         timeout=timeout or 2.0)
    except (OSError, subprocess.SubprocessError):
        return []
    text = result.stdout.decode("utf-8", "replace")
    return sorted({int(port) for port in re.findall(r":(\d+)\s+\(LISTEN\)", text)})


def _daemon_dirs():
    base = os.path.join(os.path.expanduser("~"), ".gemini")
    return [os.path.join(base, name, "daemon") for name in ("antigravity", "antigravity-ide",
                                                           "antigravity-backup")]


def daemon_credentials(ctx):
    """桌面版 / IDE 在 daemon/ls_*.json、hub_*.json 里写的 pid、端口、口令（口令只留在内存里）。"""
    alive = probe.system(ctx).pid_alive
    found = []
    for directory in _daemon_dirs():
        for path in sorted(glob.glob(os.path.join(directory, "ls_*.json"))
                           + glob.glob(os.path.join(directory, "hub_*.json"))):
            data = common.load_json(path, {})
            if not isinstance(data, dict):
                continue
            pid = common.integer(data.get("pid"))
            token = data.get("csrfToken")
            if not pid or not isinstance(token, str) or not token or not alive(pid):
                continue
            ports = [port for port in (common.integer(data.get("httpsPort")),
                                       common.integer(data.get("httpPort"))) if port]
            found.append({"pid": pid, "token": token, "ports": ports})
    return found


def _add_daemons(ctx, processes, daemons, deadline):
    """daemon 文件里 pid 活着、端口确实在听的语言服务，ps 没认出来也补进来。"""
    by_pid = {proc["pid"]: proc for proc in processes}
    alive = probe.system(ctx).pid_alive
    for entry in daemons:
        pid = entry["pid"]
        if not alive(pid):
            continue
        proc = by_pid.get(pid)
        listening = proc.get("ports") if proc is not None else None
        if listening is None:
            listening = listening_ports(ctx, pid, _time_left(ctx, deadline, 2.0))
        live = [port for port in entry["ports"] if port in listening]
        if not live:
            continue
        if proc is None:
            proc = by_pid[pid] = {
                "pid": pid, "mode": "ide", "kind": "ide", "csrf_token": "",
                "extension_port": None, "extension_csrf_token": None,
                "ports": listening, "daemon_ports": live, "gemini_dir": None, "probe": False,
            }
            processes.append(proc)
        else:
            proc["ports"] = listening
        if not proc.get("csrf_token"):
            proc["csrf_token"] = entry["token"]
        if not proc.get("daemon_ports"):
            proc["daemon_ports"] = live
    return processes


def running_processes(ctx, now, deadline, force=False):
    scan_path = common.state_path(SCAN_FILE)
    if not force:
        record = common.load_json(scan_path, {})
        empty_at = common.number(record.get("empty_at")) if isinstance(record, dict) else None
        if empty_at is not None and 0 <= int(now) - int(empty_at) < SCAN_MISS_TTL:
            return []
    try:
        result = ctx.run(["/bin/ps", "-ax", "-o", "pid=,command="], timeout=PS_TIMEOUT)
    except (OSError, subprocess.SubprocessError):
        return []
    processes = parse_processes(result.stdout.decode("utf-8", "replace"))
    daemons = daemon_credentials(ctx)
    if daemons:
        processes = _add_daemons(ctx, processes, daemons, deadline)
    if processes:
        try:
            os.remove(scan_path)
        except OSError:
            pass
    else:
        try:
            common.write_json(scan_path, {"empty_at": int(now)})
        except OSError:
            pass
    return processes


# ---------------------------------------------------------------- 会话目录

def _fixed_dirs():
    base = os.path.join(os.path.expanduser("~"), ".gemini")
    dirs = [os.path.join(base, name, "conversations")
            for name in ("antigravity-cli", "antigravity", "antigravity-ide")]
    dirs.extend(sorted(glob.glob(os.path.join(os.path.expanduser("~"), ".t3", "userdata", "providers",
                                              "antigravity", "*", "antigravity-acp", "conversations"))))
    return dirs


def learned_dirs():
    data = common.load_json(common.state_path(DIRS_FILE), {})
    dirs = data.get("dirs") if isinstance(data, dict) else None
    return [d for d in dirs if isinstance(d, str) and os.path.isabs(d)] if isinstance(dirs, list) else []


def remember_dirs(processes, now):
    """把会话目录记进 antigravity_dirs.json（菜单栏和下一轮用量扫描都读它）；没变就不写。"""
    previous = learned_dirs()
    from_processes = []
    for process in processes or []:
        if not process.get("gemini_dir"):
            continue
        root = os.path.abspath(os.path.expanduser(process["gemini_dir"]))
        from_processes.append(os.path.join(root, "conversations"))
        nested = os.path.join(root, "antigravity-acp", "conversations")
        if os.path.isdir(nested):
            from_processes.append(nested)
    merged = []
    for path in (*_fixed_dirs(), *previous, *from_processes):
        keep = isinstance(path, str) and os.path.isabs(path) and (
            os.path.isdir(path) or os.path.basename(path.rstrip("/\\")) == "conversations")
        if keep and path not in merged:
            merged.append(path)
    target = common.state_path(DIRS_FILE)
    if merged == previous and os.path.isfile(target):
        return merged
    try:
        common.write_json(target, {"dirs": merged, "updated": int(now)})
    except OSError:
        pass
    return merged


def conversation_dirs(ctx):
    extra = ctx.env.get("TOKEI_ANTIGRAVITY_DIR")
    dirs = []
    for path in (*_fixed_dirs(), *learned_dirs(), *([extra] if extra else [])):
        if path not in dirs:
            dirs.append(path)
    return dirs


# ---------------------------------------------------------------- 额度摘要 → 读数

def _fraction(value):
    if not isinstance(value, dict):
        return None
    raw = value.get("remainingFraction")
    if raw is None and value.get("case") == "remainingFraction":
        raw = value.get("value")
    result = common.number(raw)
    return max(0.0, min(1.0, result)) if result is not None else None


def readings(payload):
    """额度摘要（或 /usage 换算后）的 groups → {窗口: {"remaining", "reset"}}。

    remaining 是剩余比例 0–1，读不出为 None。周额度用光后官方把 5 小时档标成 disabled，
    记成 {"disabled": True}：既不能当剩 100%，也不能跳过（否则旧读数一直挂着）。
    同组同档出现多次时取剩余更少的。
    """
    root = payload.get("response") if isinstance(payload, dict) \
        and isinstance(payload.get("response"), dict) else payload
    groups = root.get("groups") if isinstance(root, dict) and isinstance(root.get("groups"), list) else []
    found = {}
    for group in groups:
        if not isinstance(group, dict):
            continue
        name = str(group.get("displayName") or "").lower()
        if "gemini" in name:
            family = "gemini-argon" if "argon" in name else "gemini"
        elif any(word in name for word in ("claude", "gpt", "third")):
            family = "3p"
        else:
            continue
        seen = set()
        for bucket in group.get("buckets") or []:
            if not isinstance(bucket, dict):
                continue
            label = " ".join(str(bucket.get(key) or "") for key in ("window", "bucketId", "displayName"))
            label = label.lower().replace("_", "-")
            if any(word in label for word in ("weekly", "week", "7d")):
                cadence = "weekly"
            elif any(word in label for word in ("5h", "5-hour", "five hour", "five-hour", "session")):
                cadence = "5h"
            else:
                continue
            bucket_id = f"{family}-{cadence}"
            if bucket_id == "gemini-argon-5h" or bucket_id in seen:
                continue
            seen.add(bucket_id)
            if bucket.get("disabled") is True:
                found.setdefault(bucket_id, {"remaining": None, "reset": None, "disabled": True})
                continue
            # Connect JSON 把 oneof 摊平了；老版本包在 remaining 里
            remaining = _fraction(bucket)
            if remaining is None:
                remaining = _fraction(bucket.get("remaining"))
            reset = common.epoch(bucket.get("resetTime"))
            earlier = found.get(bucket_id)
            if earlier is not None and not earlier.get("disabled"):
                if remaining is None or (earlier.get("remaining") is not None
                                         and remaining >= earlier["remaining"]):
                    continue
            found[bucket_id] = {"remaining": remaining, "reset": reset}
    return found


def _row(bucket_id, remaining, reset, updated=None, stale=None, disabled=False):
    title, minutes = _WINDOWS[bucket_id]
    if disabled:
        remaining = reset = None
    if remaining is not None:
        detail = None
    else:
        detail = "周额度用完，暂不适用" if disabled else "暂时无法读取"
    row = common.window("antigravity-" + bucket_id, title,
                        (1 - remaining) * 100 if remaining is not None else None,
                        reset, minutes, detail, usage_known=remaining is not None)
    row["cadence"] = "5h" if minutes == 300 else "week"
    row["group"] = "3p" if bucket_id.startswith("3p-") else "gemini"
    if bucket_id == _ARGON:
        row["scope"] = "model"     # 只限这一个模型，用满了别的模型照样能用
    if updated is not None:
        row["updated"] = int(updated)
    if stale is not None:
        row["stale"] = bool(stale)
    return row


def rows(found):
    """四个共享窗口固定都出（缺的标“暂时无法读取”），Argon 有读数且没停用才加在最后。"""
    if not found:
        return []
    ids = list(_SHARED)
    argon = found.get(_ARGON)
    if isinstance(argon, dict) and argon.get("disabled") is not True:
        ids.append(_ARGON)
    result = []
    for bucket_id in ids:
        reading = found.get(bucket_id) or {}
        result.append(_row(bucket_id, reading.get("remaining"), reading.get("reset"),
                           updated=reading.get("observed_at"), stale=reading.get("stale"),
                           disabled=reading.get("disabled") is True))
    return result


def summary_quota(payload, now):
    windows = rows(readings(payload))
    return {"available": bool(windows), "plan": None, "account": None, "windows": windows,
            "details": [], "source": "antigravity-local", "updated": int(now), "stale": False}


def readings_from_quota(quota):
    """以前存下的输出 → 读数（合并表还空着时拿它打底）。"""
    found = {}
    for row in (quota or {}).get("windows") or []:
        if not isinstance(row, dict):
            continue
        window_id = str(row.get("id") or "")
        bucket_id = window_id[len("antigravity-"):]
        if not window_id.startswith("antigravity-") or bucket_id not in _WINDOWS:
            continue
        used = common.number(row.get("used_pct"))
        known = row.get("usage_known") is not False and used is not None
        found[bucket_id] = {"remaining": max(0.0, min(1.0, 1 - used / 100)) if known else None,
                            "reset": common.epoch(row.get("reset"))}
    return found


def identity(payload):
    """GetUserStatus → 套餐名和账号邮箱。"""
    if not isinstance(payload, dict):
        return {}
    status = payload.get("userStatus") if isinstance(payload.get("userStatus"), dict) else payload
    tier = status.get("userTier") if isinstance(status.get("userTier"), dict) else {}
    plan_status = status.get("planStatus") if isinstance(status.get("planStatus"), dict) else {}
    info = plan_status.get("planInfo") if isinstance(plan_status.get("planInfo"), dict) else {}
    plan = next((value.strip() for value in (
        tier.get("name"), info.get("planName"), info.get("planDisplayName"), info.get("displayName"),
        info.get("productName"), info.get("planShortName")) if isinstance(value, str) and value.strip()),
        None)
    account = status.get("email") if isinstance(status.get("email"), str) else None
    return {"plan": plan, "account": account}


# ---------------------------------------------------------------- 合并表

def _placeholder(bucket_id, remaining, reset, observed_at):
    """100% 且离重置差不多一整个周期：可能是还没真正开始的新窗口占位。"""
    if remaining is None or remaining < 1 - 1e-9 or reset is None:
        return False
    return (reset - observed_at) >= _minutes(bucket_id) * 60 - 300


def _hold(entry, accepted, observed_at, placeholder):
    """回升或纠偏先挂起：同一个候选值持续 300 秒后才接受，否则表里维持原值并记下候选。"""
    pending = entry.get("pending")
    new_reset = accepted.get("reset")
    same = False
    if (isinstance(pending, dict) and isinstance(pending.get("first_seen"), (int, float))
            and observed_at >= pending["first_seen"]):
        pending_reset = pending.get("reset")
        if placeholder and pending.get("placeholder"):
            same = (pending_reset is None or new_reset is None
                    or new_reset >= pending_reset - SAME_WINDOW_SLACK)
        elif not placeholder and not pending.get("placeholder"):
            same = (pending_reset is None or new_reset is None
                    or abs(pending_reset - new_reset) <= SAME_WINDOW_SLACK)
        if same and int(observed_at) - int(pending["first_seen"]) >= RISE_CONFIRM:
            return accepted
    held = dict(entry)
    held["pending"] = {"remaining": accepted.get("remaining"), "reset": new_reset,
                       "first_seen": pending["first_seen"] if same else observed_at}
    if placeholder:
        held["pending"]["placeholder"] = True
    return held


def merge_window(entry, reading, observed_at, source, bucket_id):
    """一个窗口的新读数并进表里的旧记录（规则见规格第 3 节）。"""
    remaining, reset = reading.get("remaining"), reading.get("reset")
    accepted = {"remaining": remaining, "reset": reset, "observed_at": observed_at,
                "source": source, "pending": None}
    if not isinstance(entry, dict):
        return accepted
    old_remaining, old_reset = entry.get("remaining"), entry.get("reset")
    old_active = old_reset is None or old_reset > observed_at
    if remaining is None:
        # 读不出数，不能盖掉还有效的读数
        return dict(entry) if old_remaining is not None and old_active else accepted
    if old_remaining is None or not old_active:
        return accepted
    if reset is not None and old_reset is not None:
        if reset - old_reset > SAME_WINDOW_SLACK:
            # 重置时间明显变晚 = 新窗口；但旧窗口远没到期、新读数又像整周期 100% 占位时先确认
            if (old_remaining < 1 - 1e-9 and old_reset > observed_at + SAME_WINDOW_SLACK
                    and _placeholder(bucket_id, remaining, reset, observed_at)):
                return _hold(entry, accepted, observed_at, placeholder=True)
            return accepted
        if old_reset - reset > SAME_WINDOW_SLACK:
            if reset > observed_at:
                return _hold(entry, accepted, observed_at, placeholder=False)
            return dict(entry)      # 比表里还旧、而且已过期的窗口：过时读数
    if reset is None:
        accepted["reset"] = old_reset
    if remaining <= old_remaining + 1e-9:
        return accepted
    if (remaining >= 1 - 1e-9 and _is_5h(bucket_id) and reset is not None
            and reset - observed_at > FRESH_5H_LEFT):
        return accepted             # 5 小时窗口刚开始、真没用过
    if source and source == entry.get("source") and remaining - old_remaining <= 0.02 + 1e-9:
        return accepted             # 同一来处的小幅抖动
    return _hold(entry, accepted, observed_at, placeholder=False)


def merge(table, found, observed_at, source):
    """把一次读数并进合并表，返回新表（不改入参）。"""
    out = json.loads(json.dumps(table if isinstance(table, dict) else {}))
    windows = out.get("windows") if isinstance(out.get("windows"), dict) else {}
    for bucket_id, reading in (found or {}).items():
        if bucket_id not in _WINDOWS or not isinstance(reading, dict):
            continue
        if reading.get("disabled") is True:
            windows[bucket_id] = {"remaining": None, "reset": None, "observed_at": observed_at,
                                  "source": source, "pending": None, "disabled": True}
        else:
            windows[bucket_id] = merge_window(windows.get(bucket_id), reading, observed_at, source,
                                              bucket_id)
    out["windows"] = windows
    out["last_reading_at"] = max(common.number(out.get("last_reading_at")) or 0, observed_at)
    out["last_source"] = source
    return out


def prune(table, now):
    """重置后超过一天的窗口、没有重置时间且 7 天没更新的窗口删掉。"""
    windows = table.get("windows") if isinstance(table.get("windows"), dict) else {}
    kept = {}
    for bucket_id, entry in windows.items():
        if not isinstance(entry, dict):
            continue
        reset = common.number(entry.get("reset"))
        observed = common.number(entry.get("observed_at")) or 0
        if reset is not None and now - reset > DROP_AFTER_RESET:
            continue
        if reset is None and now - observed > 7 * 86400:
            continue
        kept[bucket_id] = entry
    table["windows"] = kept
    return table


def table_quota(table, now, in_use):
    """合并表 → 输出。过了重置时刻的窗口照样带原 reset 输出（界面显示“已重置”）；
    最新读数在用时超过 600 秒、空闲时超过 2400 秒整体标过期，单个窗口旧了单独标。"""
    windows = table.get("windows") if isinstance(table, dict) else None
    if not isinstance(windows, dict) or not windows:
        return {}
    observed = [common.number(entry.get("observed_at")) for entry in windows.values()
                if isinstance(entry, dict) and entry.get("remaining") is not None]
    observed = [value for value in observed if value is not None]
    latest = max(observed) if observed else (common.number(table.get("last_reading_at")) or now)
    limit = STALE_IN_USE if in_use else STALE_IDLE
    stale = (now - latest) > limit
    found = {}
    for key, entry in windows.items():
        if not isinstance(entry, dict):
            continue
        seen_at = common.number(entry.get("observed_at"))
        old = (entry.get("remaining") is not None and seen_at is not None and (now - seen_at) > limit)
        found[key] = {"remaining": entry.get("remaining"), "reset": entry.get("reset"),
                      "observed_at": seen_at, "stale": True if (not stale and old) else None,
                      "disabled": entry.get("disabled") is True}
    result = rows(found)
    if not result:
        return {}
    return {
        "available": True, "plan": table.get("plan"), "account": table.get("account"),
        "windows": result, "details": [],
        "source": "cache" if stale else (table.get("last_source") or "cache"),
        "updated": int(latest), "stale": bool(stale),
    }


def load_table():
    table = common.load_json(common.state_path(TABLE_FILE), {})
    return table if isinstance(table, dict) else {}


def save_table(table):
    path = common.state_path(TABLE_FILE)
    try:
        common.write_json(path, dict(table, version=1))
        os.chmod(path, 0o600)
    except OSError:
        pass


# ---------------------------------------------------------------- 直连

def _direct_marker(account):
    """不含 pid（agy 重启不丢读数）；知道账号时带账号的哈希。"""
    digest = hashlib.sha256(account.encode("utf-8")).hexdigest() if account else ""
    return common.marker(PROVIDER, "quota-summary-v5", digest)


def endpoints(ctx, process, timeout):
    """(协议, 端口, 口令, 要不要带口令) 列表：扩展端口在前，然后每个监听端口各试 http、https。"""
    found = []
    csrf = process.get("csrf_token") or ""
    if process.get("extension_port"):
        for token in (process.get("extension_csrf_token"), csrf):
            if token is not None:
                found.append(("http", process["extension_port"], token, True))
    ports = process.get("ports")
    ports = list(ports if ports is not None else listening_ports(ctx, process["pid"], timeout))
    for port in process.get("daemon_ports") or []:
        if port not in ports:
            ports.insert(0, port)
    for port in ports:
        found.append(("http", port, csrf, bool(csrf)))
        found.append(("https", port, csrf, bool(csrf)))
    unique = []
    for endpoint in found:
        if endpoint not in unique:
            unique.append(endpoint)
    return unique


def _post(ctx, endpoint, path, body, timeout):
    scheme, port, csrf, needs_csrf = endpoint
    headers = {"Connect-Protocol-Version": "1", "Content-Type": "application/json"}
    if needs_csrf and csrf:
        headers["X-Codeium-Csrf-Token"] = csrf
    return common.json_request(ctx, f"{scheme}://127.0.0.1:{port}{path}", headers=headers, method="POST",
                               body=body, timeout=timeout, insecure_loopback_tls=True)


def _error_rank(error):
    """401/403 是凭据问题，比超时、连不上更值得报出来。"""
    text = str(error or "")
    if "HTTP 401" in text or "HTTP 403" in text:
        return 3
    if isinstance(error, TimeoutError) or "timed out" in text.lower():
        return 2
    return 1


def _directly_reachable(process):
    """只直连 `agy acp` 和带口令（或 daemon 端口）的桌面版语言服务。
    交互式 agy 和 agy -p 的口令只在它内存里，直连必然 401，还会在它日志里留 TLS 错误。"""
    return process.get("mode") == "acp" or (
        process.get("mode") == "ide" and bool(process.get("csrf_token") or process.get("daemon_ports")))


def direct(ctx, processes, preferred, deadline, now, force):
    """→ (quota, readings, 协议, 是否来自缓存, 最值得报的错误)。"""
    targets = [process for process in processes if _directly_reachable(process)]
    if not targets:
        return None, None, None, False, None
    if not force:
        previous = common.latest_cached_quota(PROVIDER, None, now) or {}
        # 本机服务随时能问，不像远程接口那样用满就放宽到一小时（否则会过了 600 秒的过期线）
        cached = common.cached_quota(PROVIDER, _direct_marker(previous.get("account")), DIRECT_TTL, now,
                                     stretch_when_exhausted=False)
        if cached:
            return cached, None, None, True, None
    worst = None
    for process in targets:
        left = _time_left(ctx, deadline, 2.0)
        if left <= 0:
            break
        candidates = endpoints(ctx, process, left)
        if preferred in ("http", "https"):
            candidates.sort(key=lambda endpoint: endpoint[0] != preferred)   # 上次成功的协议排前面
        for endpoint in candidates:
            left = _time_left(ctx, deadline, DIRECT_REQUEST_TIMEOUT)
            if left <= 0:
                break
            try:
                payload = _post(ctx, endpoint, _SUMMARY_PATH, {"forceRefresh": True}, left)
            except Exception as error:
                if worst is None or _error_rank(error) > _error_rank(worst):
                    worst = error
                continue
            quota = summary_quota(payload, now)
            if not quota["available"]:
                continue
            left = _time_left(ctx, deadline, DIRECT_REQUEST_TIMEOUT)
            if left > 0:
                try:
                    who = identity(_post(ctx, endpoint, _STATUS_PATH, _STATUS_BODY, left))
                    quota["plan"], quota["account"] = who.get("plan"), who.get("account")
                except Exception:
                    pass
            common.save_quota(PROVIDER, _direct_marker(quota.get("account")), quota, now)
            return quota, readings(payload), endpoint[0], False, None
    return None, None, None, False, worst


def _probe_identity(table, found, now):
    """/usage 不带账号：沿用上次直连的账号，除非两边都还有效的窗口重置时间对不上（差超过 120 秒）。"""
    last = table.get("direct") if isinstance(table.get("direct"), dict) else {}
    account = last.get("account")
    resets = last.get("resets") if isinstance(last.get("resets"), dict) else {}
    if not account:
        return None, None
    shared = [key for key, reading in found.items()
              if reading.get("reset") is not None
              and isinstance(resets.get(key), (int, float)) and resets[key] > now]
    if all(abs(found[key]["reset"] - resets[key]) <= SAME_WINDOW_SLACK for key in shared):
        return account, last.get("plan")
    return None, None


# ---------------------------------------------------------------- 入口

def fetch(ctx):
    if not common.provider_enabled(ctx, PROVIDER):
        return {}
    now = float(ctx.now())
    force = ctx.env.get("TOKEI_FORCE_QUOTA_REFRESH") == "1"
    try:
        probe.reap_orphan(ctx, now, split_command)
    except Exception:
        pass
    processes = running_processes(ctx, now, ctx.monotonic() + PS_TIMEOUT + DIRECT_BUDGET, force)
    try:
        remember_dirs(processes, now)
    except Exception:
        pass
    state = probe.load_state()
    activity = probe.wal_activity(state, now, conversation_dirs(ctx))
    probe.save_state(state)

    table = load_table()
    if not table.get("windows"):
        # 合并表还空着（刚升级）：用上次存下的直连结果打底，读数不至于一下子没了
        previous = common.latest_cached_quota(PROVIDER, None, now)
        seed = readings_from_quota(previous)
        if seed:
            previous = previous or {}
            table = merge(table, seed, common.number(previous.get("updated")) or now,
                          previous.get("source") or "antigravity-local")
            table["account"], table["plan"] = previous.get("account"), previous.get("plan")

    quota, found, scheme, from_cache, error = direct(
        ctx, processes, state.get("last_scheme"), ctx.monotonic() + DIRECT_BUDGET, now, force)
    if quota and not from_cache:
        account = quota.get("account")
        if account and table.get("account") and account != table.get("account"):
            table["windows"] = {}           # 换了账号，旧读数作废
        table = merge(table, found, now, "antigravity-local")
        table["account"], table["plan"] = account, quota.get("plan")
        table["direct"] = {"account": account, "plan": quota.get("plan"), "at": now,
                           "resets": {key: value.get("reset") for key, value in found.items()
                                      if value.get("reset") is not None}}
        probe.update_state(last_scheme=scheme)
    elif not quota:
        # 有可探的 agy：交互式 / -p / acp，或者拿不到口令的语言服务；自己起的探测进程不算
        has_agy = any(not process.get("probe") and (
            process.get("mode") in ("cli", "print", "acp")
            or (process.get("mode") == "ide" and not _directly_reachable(process)))
            for process in processes)
        if probe.probe_due(state, activity, has_agy, common.number(table.get("last_reading_at")), now,
                           force):
            found = probe.run_usage(ctx, now, readings)
            if found:
                account, plan = _probe_identity(table, found, now)
                table = merge(table, found, now, "antigravity-cli-usage")
                table["account"], table["plan"] = account, plan
    table = prune(table, now)
    save_table(table)
    result = table_quota(table, now, activity["in_use"])
    if result:
        return result
    if error is not None:
        raise error
    return {}
