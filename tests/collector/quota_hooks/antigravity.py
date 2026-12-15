"""Antigravity 样本的额外替换：查进程、杀进程组、起 agy 子进程都换成假的，绝不碰真实进程。

case.json 里给这些（都可省）：
    alive_pids    pid 活着的列表（daemon 文件里的语言服务）
    alive_groups  进程组还活着的列表（孤儿探测回收）
    pgids         {pid: 进程组号}；没写的 pid 查进程组时抛 ProcessLookupError
    probe_pid     起探测进程时给的假 pid（默认 4242）
    spawn_flags   [{"argv": [...], "timed_out": bool, "overflow": bool}]：这次起进程算超时 / 输出超量

起 agy 子进程按 commands 里录好的应答回答（与普通命令同一份记录，两边跑过的命令一起比较）；
杀进程组记成一条 ["<kill-group>", 组号] 命令，两边杀了谁也一起比较。
临时 HOME 每次不同：起 agy 的命令和版本缓存里的路径把 HOME 前缀换成 "~"，录好的应答和预置的版本缓存才对得上
（其余路径由回放框架统一换成 <HOME>）。
"""

import os
import subprocess

_REALPATH = os.path.realpath     # 旧脚本那边会把 os.path.realpath 换掉，先留一份真的


def _home():
    return os.environ["HOME"]


def _tilde(path):
    path = str(path)
    home = _home()
    return "~" + path[len(home):] if path == home or path.startswith(home + os.sep) else path


def _realpath_tilde(path):
    # 先在真实路径里把临时 HOME（/var → /private/var）也换掉
    real = _REALPATH(path)
    home_real = _REALPATH(_home())
    # 只改 HOME 下面的路径，HOME 本身原样返回（回放框架拿 realpath(HOME) 做 <HOME> 替换）
    if real.startswith(home_real + os.sep):
        return "~" + real[len(home_real):]
    return real


class _Proc:
    def __init__(self, pid):
        self.pid = pid


def _flags(case, argv):
    for entry in case.get("spawn_flags") or []:
        if entry.get("argv") == argv:
            return entry
    return {}


def _spawn(case, run, argv, timeout, on_start):
    argv = [_tilde(part) for part in argv]
    if on_start is not None:
        on_start(_Proc(int(case.get("probe_pid", 4242))))
    try:
        code, stdout, stderr = run(argv, timeout)
        timed_out = False
    except subprocess.TimeoutExpired:
        code, stdout, stderr, timed_out = -9, b"", b"", True
    flags = _flags(case, argv)
    return {"returncode": code, "stdout": stdout, "stderr": stderr,
            "timed_out": bool(flags.get("timed_out", timed_out)), "overflow": bool(flags.get("overflow"))}


def _getpgid(case, pid):
    pgids = {int(key): value for key, value in (case.get("pgids") or {}).items()}
    if int(pid) not in pgids:
        raise ProcessLookupError(3, "No such process")
    return int(pgids[int(pid)])


def _log_kill(run, pgid):
    try:
        run(["<kill-group>", str(pgid)], 1.0)
    except (OSError, subprocess.SubprocessError):
        pass


def patch_old(old, case):
    def run(argv, timeout):
        result = subprocess.run(argv, capture_output=True, timeout=timeout)   # 回放替换过的 run
        return result.returncode, result.stdout, result.stderr

    old._antigravity_pid_alive = lambda pid: int(pid) in (case.get("alive_pids") or [])
    old._antigravity_group_alive = lambda pgid: int(pgid) in (case.get("alive_groups") or [])
    old.os.getpgid = lambda pid: _getpgid(case, pid)          # 旧脚本在子进程里跑，改了不用还原
    old.os.path.realpath = _realpath_tilde
    old._antigravity_kill_group = lambda pgid, grace=None, proc=None: _log_kill(run, pgid)
    old._antigravity_spawn = lambda argv, timeout, cwd, env, on_start=None, max_bytes=None: _spawn(
        case, run, argv, timeout, on_start)


class _FakeSystem:
    def __init__(self, ctx, case):
        self.ctx, self.case = ctx, case

    def _run(self, argv, timeout):
        result = self.ctx.run(argv, timeout=timeout)
        return result.returncode, result.stdout, result.stderr

    def pid_alive(self, pid):
        return int(pid) in (self.case.get("alive_pids") or [])

    def group_alive(self, pgid):
        return int(pgid) in (self.case.get("alive_groups") or [])

    def process_group(self, pid):
        return _getpgid(self.case, pid)

    def realpath(self, path):
        return _realpath_tilde(path)

    def kill_group(self, pgid, proc=None):
        _log_kill(self._run, pgid)

    def spawn(self, argv, timeout, cwd, env, on_start=None):
        return _spawn(self.case, self._run, argv, timeout, on_start)


def patch_new(ctx, case):
    ctx.antigravity_system = _FakeSystem(ctx, case)      # 只改 ctx 上的属性，不用还原
