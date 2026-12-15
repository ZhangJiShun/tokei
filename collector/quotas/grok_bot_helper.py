"""Grok Bot 的原生助手：Tokei App 自带的可执行文件，用 App 里授权过的 Grok Bot 账号去拉额度和用量事件。

助手要从年初分页拉全部用量事件，用得多时要一分多钟，所以放后台跑：结果先写临时文件再改名成
grok_bot_helper.json，下一轮来取；刚启动时只等一小会儿（WAIT 秒），快的当轮就能拿到。
状态文件 grok_bot_helper.state.json 记 {pid, started, marker, minimum_start, done?}。
用量事件按天存在 grok_bot_events/<日期>.json，平时只从最近存档的前一天起补拉。
这里不碰钥匙串。样本回放把 _spawn 换成假的，不起真实助手；“启动 → 等结果 → 取走”这条路由
test_quota_cursor.py 用一个假助手脚本真跑一遍。_process_alive 只发 0 号信号问进程在不在，不改动进程。
口径见 docs/collector-spec/quota-grok-bot.md。
"""

import json
import os
import re
import subprocess
import tempfile
import time
from datetime import date, datetime, timedelta

from . import common
from ..core import paths

PENDING = object()          # 后台还在跑，下一轮再取
WAIT = 8
MAX_RUNTIME = 600
MAX_RESULT_BYTES = 64 * 1024 * 1024   # 首次回填最多 10 万条事件
APP = "/Applications/Tokei.app/Contents/MacOS/Tokei"
_MIN_HELPER_VERSION = 4     # 第 4 版起有 --grok-bot-resolve-helper；更老的 App 不认识参数会打开界面

_PROCESSES = {}             # 本进程启动的助手 pid → Popen，能直接问它退出没有


def _spawn(argv, env):
    return subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL, start_new_session=True, close_fds=True, env=env)


def _process_alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except OSError:     # 没权限发信号也说明进程在
        return True
    return True


def _sleep(seconds):
    time.sleep(seconds)


# ---------------------------------------------------------------- 位置

def files():
    """(结果文件, 状态文件)，都在额度缓存旁边。"""
    return common.state_path("grok_bot_helper.json"), common.state_path("grok_bot_helper.state.json")


def events_dir():
    return common.state_path("grok_bot_events")


def auth_marker_path(ctx):
    """App 里点过“授权”后留下的标记文件；它的修改时间区分每一次授权。"""
    return paths.expand(ctx.env.get("TOKEI_GROK_BOT_AUTH_MARKER")
                        or os.path.join(paths.home(), ".tokei", "grok_bot_keychain_authorized"))


def authorization_generation(ctx):
    path = auth_marker_path(ctx)
    if not path:
        return None
    try:
        info = os.stat(path, follow_symlinks=False)
    except OSError:
        return None
    return info.st_mtime_ns if os.path.isfile(path) else None


def helper_path(ctx):
    """能用的助手可执行文件；App 设置的 TOKEI_GROK_BOT_HELPER 优先，否则问已安装的 App。"""
    if ctx.env.get("TOKEI_GROK_BOT_HELPER_BLOCKED") == "1":
        return None
    configured = ctx.env.get("TOKEI_GROK_BOT_HELPER")
    if isinstance(configured, str) and configured.strip():
        # App 给的是它校验过的助手；不存在时不换别的，免得换成另一个钥匙串身份
        path = paths.expand(configured)
        return path if path and os.path.isfile(path) and os.access(path, os.X_OK) else None
    try:
        version = ctx.run([APP, "--grok-bot-helper-version"], timeout=3)
        if version.returncode != 0 or int(version.stdout.decode("utf-8").strip()) < _MIN_HELPER_VERSION:
            return None
        resolved = ctx.run([APP, "--grok-bot-resolve-helper"], timeout=4)
        answer = json.loads(resolved.stdout.decode("utf-8")) if resolved.returncode == 0 else {}
        if not isinstance(answer, dict) or answer.get("blocked") is not False:
            return None
        path = paths.expand(answer.get("helper"))
        return path if path and os.path.isfile(path) and os.access(path, os.X_OK) else None
    except (OSError, subprocess.TimeoutExpired, ValueError, TypeError):
        return None


# ---------------------------------------------------------------- 后台运行

def running(ctx, state):
    pid, started = state.get("pid"), state.get("started")
    if not isinstance(pid, int) or not isinstance(started, (int, float)):
        return False
    if ctx.now() - started > MAX_RUNTIME:
        return False
    process = _PROCESSES.get(pid)
    if process is not None:
        if process.poll() is not None:
            _PROCESSES.pop(pid, None)
            return False
        return True
    return _process_alive(pid)


def _midnight_ms(day):
    return int(datetime.combine(day, datetime.min.time()).timestamp() * 1000)


def take_result(ctx, marker):
    """后台跑完的结果（属于这个账号和这次授权的才算），取走即删。"""
    result_path, state_path = files()
    if not os.path.isfile(result_path):
        return None
    state = common.load_json(state_path, {})
    if not isinstance(state, dict) or state.get("marker") != marker:
        return None
    try:
        with open(result_path, "rb") as handle:
            raw = handle.read(MAX_RESULT_BYTES + 1)
    except OSError:
        return None
    try:
        os.remove(result_path)
    except OSError:
        pass
    if len(raw) > MAX_RESULT_BYTES:
        # 首次回填太大：下次只要最近一两天，至少最近的用量能出来
        today = ctx.now_datetime().date()
        start = max(today - timedelta(days=1), date(today.year, 1, 1))
        common.write_json(state_path, dict(state, done=True, minimum_start=_midnight_ms(start)))
        return None
    common.write_json(state_path, dict(state, done=True))
    try:
        payload = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        return None
    return payload if isinstance(payload, dict) else None


def start(ctx, marker):
    """后台没在跑就启动一次助手 → (是否有一次在跑, 是不是这次启动的)。"""
    helper = helper_path(ctx)
    if not helper or not marker:
        return False, False
    result_path, state_path = files()
    state = common.load_json(state_path, {})
    same = isinstance(state, dict) and state.get("marker") == marker
    if same and not state.get("done") and running(ctx, state):
        return True, False
    since = events_since(ctx)
    minimum_start = state.get("minimum_start") if same else None
    year_start = int(datetime(ctx.now_datetime().year, 1, 1).timestamp() * 1000)
    if isinstance(minimum_start, int) and year_start <= minimum_start <= int(ctx.now() * 1000):
        since = max(since or 0, minimum_start)
    else:
        minimum_start = None
    since_args = '--since "$3"' if since is not None else ""
    temporary = f"{result_path}.{os.getpid()}.tmp"
    snapshot = None
    try:
        os.makedirs(os.path.dirname(result_path) or ".", mode=0o700, exist_ok=True)
        if authorization_generation(ctx) is None:
            return False, False
        # 老版本助手遇到钥匙串临时出错会删掉授权标记；每次给它一份标记副本，原标记和缓存代际不受影响
        fd, snapshot = tempfile.mkstemp(prefix=".grok-bot-consent-", dir=os.path.dirname(result_path) or ".")
        os.close(fd)
        env = dict(ctx.env)
        env["TOKEI_GROK_BOT_AUTH_MARKER"] = snapshot
        process = _spawn(
            ["/bin/sh", "-c",
             'umask 077; trap \'rm -f "$1" "$4"\' EXIT; '
             f'"$0" --grok-bot-data-json {since_args} > "$1" && mv -f "$1" "$2"',
             helper, temporary, result_path, str(since or ""), snapshot],
            env)
    except OSError:
        if snapshot:
            try:
                os.unlink(snapshot)
            except OSError:
                pass
        return False, False
    _PROCESSES[process.pid] = process
    common.write_json(state_path, {"pid": process.pid, "started": int(ctx.now()), "marker": marker,
                                   "minimum_start": minimum_start})
    return True, True


def poll(ctx, marker):
    """跑完的结果、None（拿不到）或 PENDING（后台还在跑）。"""
    payload = take_result(ctx, marker)
    if payload is not None:
        return payload
    _result_path, state_path = files()
    state = common.load_json(state_path, {})
    if (isinstance(state, dict) and state.get("marker") == marker and not state.get("done")
            and state.get("pid") and not running(ctx, state)):
        # 上一次跑完却没留下结果：算一次失败，由调用方退避
        common.write_json(state_path, dict(state, done=True))
        return None
    started, started_now = start(ctx, marker)
    if not started:
        return None
    if started_now:
        deadline = ctx.monotonic() + WAIT
        while ctx.monotonic() < deadline:
            _sleep(0.2)
            payload = take_result(ctx, marker)
            if payload is not None:
                return payload
            if not running(ctx, common.load_json(state_path, {})):
                payload = take_result(ctx, marker)
                if payload is not None:
                    return payload
                common.write_json(state_path, dict(common.load_json(state_path, {}), done=True))
                return None
    return PENDING


# ---------------------------------------------------------------- 按天存的用量事件

def stored_days_in(directory, year):
    """目录里 year 年的 {日期: 事件文件路径}。"""
    days = {}
    try:
        names = os.listdir(directory)
    except OSError:
        return days
    for name in names:
        day = name[:-5] if name.endswith(".json") else None
        if day and re.fullmatch(r"\d{4}-\d{2}-\d{2}", day) and day.startswith(f"{year}-"):
            days[day] = os.path.join(directory, name)
    return days


def stored_days(ctx):
    """今年存下的 {日期: 事件文件路径}。"""
    return stored_days_in(events_dir(), ctx.now_datetime().year)


def events_since(ctx):
    """从哪天零点（毫秒）起补拉：最近存档那天的前一天，不早于年初；还没有存档返回 None（从年初拉）。"""
    days = stored_days(ctx)
    if not days:
        return None
    today = ctx.now_datetime().date()
    last = min(date.fromisoformat(max(days)), today)
    return _midnight_ms(max(last - timedelta(days=1), date(today.year, 1, 1)))


def event_key(event):
    key = event.get("eventKey")
    return key if isinstance(key, str) and key else json.dumps(event, sort_keys=True, separators=(",", ":"))


def _fetch_status(payload, events, directory, year):
    """把这次拉到的事件写进按天存档 → 这次查询的状态 {status, received_events, reported_events?, …}。

    助手报告的总数可能比给出的多：完整时这段日期以本次为准（没有事件的日子删掉存档），
    不完整时只补不删，保留存档里本次没返回的事件。
    """
    status = {"status": "partial", "received_events": len(events)}
    reported = common.integer(payload.get("totalUsageEventsCount"))
    if reported is not None and reported >= 0:
        status["reported_events"] = reported
    try:
        start = datetime.fromtimestamp(int(payload.get("usageStartDate")) / 1000)
    except (TypeError, ValueError, OSError, OverflowError):
        return status
    first_full_day = (start.date() if start.time() == datetime.min.time()
                      else start.date() + timedelta(days=1)).isoformat()
    by_day, seen = {}, set()
    for event in events:
        try:
            moment = datetime.fromtimestamp(int(event.get("timestamp")) / 1000)
        except (AttributeError, TypeError, ValueError, OSError, OverflowError):
            continue
        if moment.year != year or moment < start:
            continue
        key = event_key(event)
        if key in seen:
            continue
        seen.add(key)
        by_day.setdefault(moment.date().isoformat(), []).append(event)
    complete = reported == len(events) == len(seen)
    status["status"] = "complete" if complete else "partial"
    if complete:
        status["complete_from_day"] = first_full_day
    if by_day:
        status["latest_day"] = max(by_day)
    os.makedirs(directory, mode=0o700, exist_ok=True)
    stored = stored_days_in(directory, year)
    if complete:
        for day, path in stored.items():
            if day >= first_full_day and day not in by_day:
                try:
                    os.remove(path)
                except OSError:
                    pass
    for day, day_events in by_day.items():
        path = os.path.join(directory, f"{day}.json")
        if not complete or day < first_full_day:
            for event in common.load_json(path, []) if day in stored else []:
                if isinstance(event, dict) and event_key(event) not in seen:
                    seen.add(event_key(event))
                    day_events.append(event)
        content = json.dumps(day_events, ensure_ascii=False, separators=(",", ":"))
        try:
            with open(path, "r", encoding="utf-8") as handle:
                if handle.read() == content:     # 内容没变就不重写
                    continue
        except OSError:
            pass
        try:
            common.write_json(path, day_events)
        except OSError:
            pass
    return status


def merge_events(ctx, payload):
    """并入存档后，把 payload 里的事件换成今年存档的全部事件（usageFetch 记的仍是本次查询的情况）。"""
    if not isinstance(payload, dict):
        return payload
    directory = events_dir()
    year = ctx.now_datetime().year
    events = payload.get("usageEventsDisplay")
    if "usageFetched" in payload:
        status = {"status": "unavailable"}
        if payload.get("usageFetched") is True and isinstance(events, list):
            status = _fetch_status(payload, events, directory, year)
        payload = dict(payload, usageFetch=status)
    try:
        names = os.listdir(directory)
    except OSError:
        names = []
    for name in names:   # 去年的存档用不上了
        if name.endswith(".json") and not name.startswith(f"{year}-"):
            try:
                os.remove(os.path.join(directory, name))
            except OSError:
                pass
    stored, latest = [], None
    for day, path in sorted(stored_days_in(directory, year).items()):
        loaded = common.load_json(path, [])
        valid = [event for event in loaded if isinstance(event, dict)] if isinstance(loaded, list) else []
        if valid:
            stored.extend(valid)
            latest = day
    if not stored:
        return payload
    if isinstance(payload.get("usageFetch"), dict):
        payload["usageFetch"]["latest_day"] = latest
    return dict(payload, usageFetched=True, usageEventsDisplay=stored,
                usageStartDate=str(int(datetime(year, 1, 1).timestamp() * 1000)))
