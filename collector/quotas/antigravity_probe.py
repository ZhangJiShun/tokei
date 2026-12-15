"""Antigravity 额度的第二条路：跑 agy 自带的只读命令 `agy -p /usage --output-format json`。

还有和它配套的：探测状态文件（退避、版本缓存、会话库 WAL 快照、正在跑的探测进程组）、
单飞锁、私有沙箱目录、“在用 / 空闲”判断、上次被强杀后留下的孤儿探测进程回收。
口径见 docs/collector-spec/quota-antigravity.md 第 4、5 节。

会起进程、杀进程的地方都收在 System 里（测试替换成假的）：
- 只杀自己起的探测进程：spawn 起的进程在新会话里（进程组号 = 它的 pid），超时只杀这个组；
- 孤儿回收只认状态文件里我们自己记下的那个进程组，而且要同时满足：已超 20 秒、组还活着、
  那个 pid 仍在这个组里、它的命令行里正是 `-p /usage --output-format json`。
"""

import fcntl
import json
import os
import re
import shutil
import signal
import subprocess
import threading
import time

from . import common

STATE_FILE = "agy_probe_state.json"
LOCK_FILE = "agy_probe.lock"
SANDBOX_DIR = "agy-probe"

PROBE_ARGS = ("-p", "/usage", "--output-format", "json")
MIN_VERSION = (1, 1, 11)           # 更低的版本会把 /usage 当成一句提问，耗额度
MAX_OUTPUT = 1 << 20
VERSION_TIMEOUT = 3.0
PROBE_TIMEOUT = 12.0
KILL_GRACE = 1.0                   # SIGTERM 之后等多久再 SIGKILL
COMMAND_CHECK_TIMEOUT = 1.0        # 查孤儿进程命令行

IN_USE_WINDOW = 300                # 会话库 WAL 5 分钟内写过 = 在用
IN_USE_PROBE_AGE = 180
IDLE_PROBE_AGE = 1800
FORCE_MIN_INTERVAL = 15
BACKOFF = (60, 120, 240, 480, 600)
LOGGED_OUT_PAUSE = 6 * 3600
ORPHAN_AGE = 20
_LOGIN_WORDS = re.compile(r"not\s+logged\s+in|logged\s+out|sign(?:ed)?[\s_-]*in|log[\s_-]*in", re.I)


# ---------------------------------------------------------------- 起进程、查进程、杀进程（测试替换）

class System:
    """碰真实进程的几件事。只给 Antigravity 额度用。"""

    def pid_alive(self, pid):
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return False
        except PermissionError:
            return True     # 进程在，只是不归我们
        except OSError:
            return False
        return True

    def group_alive(self, pgid):
        try:
            os.killpg(pgid, 0)
        except ProcessLookupError:
            return False
        except PermissionError:
            return True
        except OSError:
            return False
        return True

    def process_group(self, pid):
        """pid 所在的进程组号；查不到抛 OSError。"""
        return os.getpgid(pid)

    def realpath(self, path):
        return os.path.realpath(path)

    def kill_group(self, pgid, proc=None):
        """整组先 SIGTERM，KILL_GRACE 秒后还在就 SIGKILL。proc 是自己的子进程时顺手回收僵尸。"""
        try:
            os.killpg(pgid, signal.SIGTERM)
        except OSError:
            return
        give_up = time.monotonic() + KILL_GRACE
        while time.monotonic() < give_up:
            if proc is not None:
                proc.poll()
            if not self.group_alive(pgid):
                return
            time.sleep(0.05)
        try:
            os.killpg(pgid, signal.SIGKILL)
        except OSError:
            pass

    def spawn(self, argv, timeout, cwd, env, on_start=None):
        """在新会话里跑一个命令到结束 → {returncode, stdout, stderr, timed_out, overflow}。

        stdout + stderr 合计超过 MAX_OUTPUT 或超时就停；不管怎么结束都把整个进程组清掉，不留孙进程。
        """
        proc = subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
        if on_start is not None:
            try:
                on_start(proc)
            except Exception:
                pass
        chunks = {"stdout": bytearray(), "stderr": bytearray()}
        too_much = threading.Event()
        guard = threading.Lock()

        def drain(stream, key):
            try:
                while True:
                    data = stream.read1(65536)
                    if not data:
                        return
                    with guard:
                        if len(chunks["stdout"]) + len(chunks["stderr"]) + len(data) > MAX_OUTPUT:
                            too_much.set()
                            return
                        chunks[key].extend(data)
            except (OSError, ValueError):
                return

        readers = [threading.Thread(target=drain, args=(proc.stdout, "stdout"), daemon=True),
                   threading.Thread(target=drain, args=(proc.stderr, "stderr"), daemon=True)]
        for reader in readers:
            reader.start()
        stop_at = time.monotonic() + timeout
        timed_out = False
        while proc.poll() is None and not too_much.is_set():
            if time.monotonic() >= stop_at:
                timed_out = True
                break
            time.sleep(0.05)
        # 新会话里进程组号就是它自己的 pid：只会杀到自己起的这一组
        self.kill_group(proc.pid, proc)
        try:
            proc.wait(timeout=1)
        except subprocess.TimeoutExpired:
            pass
        for reader in readers:
            reader.join(1)
        for stream in (proc.stdout, proc.stderr):
            try:
                stream.close()
            except Exception:
                pass
        with guard:
            return {"returncode": proc.returncode, "stdout": bytes(chunks["stdout"]),
                    "stderr": bytes(chunks["stderr"]), "timed_out": timed_out,
                    "overflow": too_much.is_set()}


def system(ctx):
    return getattr(ctx, "antigravity_system", None) or System()


# ---------------------------------------------------------------- 状态文件

def load_state():
    state = common.load_json(common.state_path(STATE_FILE), {})
    return state if isinstance(state, dict) else {}


def save_state(state):
    path = common.state_path(STATE_FILE)
    try:
        common.write_json(path, state)
        os.chmod(path, 0o600)
    except OSError:
        pass


def update_state(**changes):
    state = load_state()
    state.update(changes)
    save_state(state)
    return state


# ---------------------------------------------------------------- 在用 / 空闲

def wal_activity(state, now, dirs):
    """看各会话库的 -wal 文件有没有被写过，更新 state 里的快照 → {"in_use", "became_active"}。

    算“写过”：非空且大小变了或修改时间前进了；或者已有基线后新冒出来、5 分钟内改过的非空 WAL。
    """
    stamps = {}
    for directory in dirs:
        try:
            entries = list(os.scandir(directory))
        except OSError:
            continue
        for entry in entries:
            if not entry.name.endswith(".db-wal"):
                continue
            try:
                info = entry.stat()
            except OSError:
                continue
            stamps[entry.path] = {"size": int(info.st_size), "mtime": float(info.st_mtime)}
    previous = state.get("wal_stamps")
    if not isinstance(previous, dict):
        previous = state.get("wal_sizes")      # 老版本只记了大小
    primed = bool(state.get("wal_primed")) or isinstance(previous, dict)
    previous = previous if isinstance(previous, dict) else {}
    touched = False
    for path, stamp in stamps.items():
        if stamp["size"] <= 0:
            continue
        before = previous.get(path)
        if isinstance(before, dict):
            size = common.integer(before.get("size"))
            mtime = common.number(before.get("mtime"))
            if (size is not None and stamp["size"] != size) or (
                    mtime is not None and stamp["mtime"] > mtime + 1e-6):
                touched = True
        elif isinstance(before, (int, float)):
            if stamp["size"] != int(before):
                touched = True
        elif primed and now - stamp["mtime"] <= IN_USE_WINDOW:
            touched = True
    if touched:
        state["last_growth_at"] = now
    state["wal_stamps"] = stamps
    state["wal_primed"] = True
    state.pop("wal_sizes", None)
    last = common.number(state.get("last_growth_at"))
    in_use = last is not None and 0 <= now - last <= IN_USE_WINDOW
    was = bool(state.get("was_in_use"))
    state["was_in_use"] = in_use
    return {"in_use": in_use, "became_active": in_use and not was}


def probe_due(state, activity, has_agy, last_reading_at, now, force=False):
    """该不该跑 /usage。

    退避或未登录暂停期间不跑；既没有 agy 进程也不在用不跑；手动刷新时离上次至少 15 秒；
    在用：读数超过 180 秒才跑（刚转为在用立刻跑一次，否则离上次尝试至少 180 秒）；
    空闲：读数超过 1800 秒、离上次尝试至少 1800 秒才跑。
    """
    if now < (common.number(state.get("next_allowed")) or 0):
        return False
    in_use = bool(activity.get("in_use"))
    if not in_use and not has_agy:
        return False
    age = None if last_reading_at is None else now - last_reading_at
    last_attempt = common.number(state.get("last_attempt"))
    since = None if last_attempt is None else now - last_attempt

    def waited(seconds):
        return since is None or since < 0 or since >= seconds

    if force:
        return waited(FORCE_MIN_INTERVAL)
    limit = IN_USE_PROBE_AGE if in_use else IDLE_PROBE_AGE
    if age is not None and 0 <= age <= limit:
        return False
    if in_use and activity.get("became_active"):
        return True
    return waited(limit)


# ---------------------------------------------------------------- agy 本体、版本、沙箱、锁

def find_agy(ctx):
    override = ctx.env.get("TOKEI_AGY_BIN")
    if override:
        return override if os.path.isfile(override) and os.access(override, os.X_OK) else None
    home = os.path.expanduser("~")
    for candidate in (os.path.join(home, ".local", "bin", "agy"), "/opt/homebrew/bin/agy",
                      "/usr/local/bin/agy"):
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return shutil.which("agy", path=ctx.env.get("PATH"))


def sandbox(ctx):
    """私有的空工作目录；PATH 最前面放一定失败的 open / xdg-open，agy 想弹浏览器登录也弹不出来。"""
    root = common.state_path(SANDBOX_DIR)
    work, bin_dir = os.path.join(root, "work"), os.path.join(root, "bin")
    for path in (root, work, bin_dir):
        os.makedirs(path, mode=0o700, exist_ok=True)
        os.chmod(path, 0o700)
    stub = "#!/bin/sh\nexit 1\n"
    for name in ("open", "xdg-open"):
        path = os.path.join(bin_dir, name)
        try:
            with open(path, "r", encoding="utf-8") as handle:
                current = handle.read()
        except OSError:
            current = None
        if current != stub:
            with open(path, "w", encoding="utf-8") as handle:
                handle.write(stub)
        os.chmod(path, 0o700)
    env = dict(ctx.env)
    env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
    env["BROWSER"] = "/usr/bin/false"
    env["PATH"] = bin_dir + os.pathsep + env.get("PATH", "")
    return work, env


def parse_version(text):
    found = re.search(r"(\d+)\.(\d+)\.(\d+)", str(text or ""))
    return tuple(int(part) for part in found.groups()) if found else None


def agy_version(ctx, binary, state):
    """agy 版本；按 (真实路径, 修改时间 ns, 大小) 缓存在 state 里，二进制没换就不重跑 --version。"""
    try:
        info = os.stat(binary)
    except OSError:
        return None
    key = [system(ctx).realpath(binary), int(info.st_mtime_ns), int(info.st_size)]
    cached = state.get("version_cache")
    if isinstance(cached, dict) and cached.get("key") == key:
        version = cached.get("version")
        return tuple(version) if isinstance(version, list) and len(version) == 3 else None
    try:
        cwd, env = sandbox(ctx)
        result = system(ctx).spawn([binary, "--version"], VERSION_TIMEOUT, cwd, env)
        text = (result["stdout"] + b"\n" + result["stderr"]).decode("utf-8", "replace")
        version = None if result["timed_out"] else parse_version(text)
    except (OSError, subprocess.SubprocessError):
        version = None
    state["version_cache"] = {"key": key, "version": list(version) if version else None}
    return version


def _try_lock():
    """不等待地抢 agy_probe.lock；抢不到（别的采集器正在探）返回 None。"""
    path = common.state_path(LOCK_FILE)
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
    except OSError:
        return None
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        os.close(fd)
        return None
    return fd


def _unlock(fd):
    try:
        fcntl.flock(fd, fcntl.LOCK_UN)
    finally:
        os.close(fd)


# ---------------------------------------------------------------- /usage 输出

def usage_groups(output):
    """`agy -p /usage --output-format json` 的输出 → 与本机服务额度摘要相同形状的 {"groups": [...]}。"""
    try:
        data = json.loads(output)
    except (TypeError, ValueError):
        return None
    if not isinstance(data, dict):
        return None
    command = data.get("command") if isinstance(data.get("command"), dict) else {}
    body = command.get("data") if isinstance(command.get("data"), dict) else {}
    groups = body.get("groups")
    if not isinstance(groups, list):
        return None
    converted = []
    for group in groups:
        if not isinstance(group, dict):
            continue
        buckets = [{
            "bucketId": bucket.get("id"), "window": bucket.get("window"),
            "displayName": bucket.get("name"),
            "remainingFraction": bucket.get("remaining_fraction"),
            "resetTime": bucket.get("reset_time"),
            "disabled": bucket.get("disabled") is True,
        } for bucket in group.get("buckets") or [] if isinstance(bucket, dict)]
        converted.append({"displayName": group.get("name"), "buckets": buckets})
    return {"groups": converted}


def usage_status(output):
    try:
        data = json.loads(output)
    except (TypeError, ValueError):
        return None
    status = data.get("status") if isinstance(data, dict) else None
    return str(status) if status is not None else None


def run_usage(ctx, now, parse):
    """跑一次 /usage → 读数 {窗口: {...}}；没跑或没读到返回 None。

    parse 把 {"groups": [...]} 换成读数（与直连同一套）。单飞：抢不到锁直接返回；
    成功清零退避；失败按 60/120/240/480/600 秒退避；输出里有登录字样则暂停 6 小时。
    """
    binary = find_agy(ctx)
    if not binary:
        return None
    fd = _try_lock()
    if fd is None:
        return None
    try:
        state = load_state()
        if now < (common.number(state.get("next_allowed")) or 0):
            return None
        version = agy_version(ctx, binary, state)
        save_state(state)
        if version is None or version < MIN_VERSION:
            return None
        state["last_attempt"] = now

        def remember(proc):
            # 先记下进程组，采集器被强杀时下一轮能认出并清掉这个孤儿
            state["probe"] = {"pid": proc.pid, "pgid": proc.pid, "started": now}
            save_state(state)

        try:
            cwd, env = sandbox(ctx)
            result = system(ctx).spawn([binary, *PROBE_ARGS], PROBE_TIMEOUT, cwd, env, on_start=remember)
        except (OSError, subprocess.SubprocessError) as error:
            result = {"returncode": None, "stdout": b"", "stderr": str(error).encode(),
                      "timed_out": False, "overflow": False}
        state["probe"] = None
        stdout = result["stdout"].decode("utf-8", "replace")
        stderr = result["stderr"].decode("utf-8", "replace")
        readings, status = {}, None
        if not result["timed_out"] and not result["overflow"]:
            status = usage_status(stdout)
            payload = usage_groups(stdout)
            if payload and status in (None, "SUCCESS"):
                readings = {key: value for key, value in parse(payload).items()
                            if value.get("remaining") is not None or value.get("disabled")}
        if readings:
            state.update({"failures": 0, "next_allowed": 0, "reason": None, "last_success": now})
            save_state(state)
            return readings
        failures = int(common.number(state.get("failures")) or 0) + 1
        state["failures"] = failures
        # 没登录的 agy 可能一直等浏览器登录到超时，所以超时了也要看输出里有没有登录字样
        if _LOGIN_WORDS.search(stdout + "\n" + stderr):
            state["reason"] = "logged_out"
            state["next_allowed"] = now + LOGGED_OUT_PAUSE
        else:
            if result["timed_out"]:
                state["reason"] = "timeout"
            elif status not in (None, "SUCCESS"):
                state["reason"] = "status:" + status
            else:
                state["reason"] = "failed"
            state["next_allowed"] = now + BACKOFF[min(failures, len(BACKOFF)) - 1]
        save_state(state)
        return None
    finally:
        _unlock(fd)


# ---------------------------------------------------------------- 孤儿探测进程

def _is_probe_args(args):
    probe = list(PROBE_ARGS)
    return any(list(args[i:i + len(probe)]) == probe for i in range(len(args)))


def _command_line(ctx, pid):
    try:
        result = ctx.run(["/bin/ps", "-o", "command=", "-p", str(int(pid))], timeout=COMMAND_CHECK_TIMEOUT)
    except (OSError, subprocess.SubprocessError, ValueError):
        return ""
    return result.stdout.decode("utf-8", "replace").strip()


def reap_orphan(ctx, now, split_command):
    """App 把采集器强杀后，它起的 /usage 探测会变成孤儿。只清状态文件里记着的那一组，条件全满足才动手。"""
    state = load_state()
    record = state.get("probe")
    if not isinstance(record, dict):
        return False
    pid = common.integer(record.get("pid"))
    pgid = common.integer(record.get("pgid"))
    started = common.number(record.get("started"))
    if not pid or not pgid or started is None:
        update_state(probe=None)
        return False
    if now - started <= ORPHAN_AGE:
        return False            # 可能是另一个采集器正在跑的探测
    sys_ = system(ctx)
    if not sys_.group_alive(pgid):
        update_state(probe=None)
        return False
    try:
        same_group = sys_.process_group(pid) == pgid
    except OSError:
        same_group = False
    is_probe = _is_probe_args(split_command(_command_line(ctx, pid)))
    if not same_group or not is_probe:
        # pid 被系统复用给了别的程序：只忘掉记录，不杀
        update_state(probe=None)
        return False
    sys_.kill_group(pgid)
    update_state(probe=None)
    return True
