"""额度对比的回放工具：让旧脚本和新采集器对同一份录好的样本各算一遍。

额度是联网实时数据，先后两次请求结果会变，所以不直接比线上结果，而是：
- 每个样本（case）是一个目录：case.json 写明固定时刻、环境变量、录好的 HTTP 应答和命令输出，
  home/ 是放进临时 HOME 的文件（凭据文件用假的、配置、已有缓存）；
- 新采集器用 ReplayContext 跑（时间固定，请求和命令按样本应答）；
- 旧脚本在子进程里跑：冻结 time.time / datetime.now，把 urllib 和 subprocess.run 换成同一份样本应答；
- 两边比四样东西：返回值、发出的请求（方法、地址、请求头、请求体）、跑过的命令、写下的状态文件。

expected.json 是旧脚本对这份样本算出的结果（scripts/collector_compare.py --quotas --write-golden 生成），
测试只拿新采集器去比它，不再依赖旧脚本。

case.json 字段：
    now        固定时刻（epoch 秒）
    tz         时区（默认 Asia/Shanghai）
    env        额外环境变量（只有这些和 HOME/TZ；所有 TOKEI_* 先清空）
    call       {"old": 旧脚本函数名（无参调用）, "new": "模块名" 或 "模块名:函数名"（参数为 ctx，默认 fetch）}
    http       [{"method", "url", "status", "headers"?, "json" | "body" | "error": {"type", "message"}}]
               同一请求录了多条就按顺序依次应答，用完后重复最后一条；没录的请求按网络不通处理
    commands   [{"argv": [...], "returncode", "stdout", "stderr"} 或 {"argv": [...], "timeout": true}]
               argv_prefix 代替 argv 时按前缀匹配；没录的命令按“找不到程序”处理
    hooks      可选：tests/collector/quota_hooks/<名字>.py，提供 patch_old(old, case) / patch_new(ctx, case)；
               patch_new 改了模块级的东西要返回一个还原函数（新采集器在测试进程里跑，不还原会串到别的测试）
    ignore_state 不比较的状态文件（相对 HOME）
"""

import copy
import importlib
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import urllib.error

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
CASES_ROOT = os.path.join(HERE, "fixtures", "quotas")
OLD_SCRIPT = os.path.join(REPO, "usage.30s.py")
DEFAULT_TZ = "Asia/Shanghai"
STATE_DIR = ".tokei"


# ---------------------------------------------------------------- 样本

def case_dirs(source=None):
    """全部样本目录（fixtures/quotas/<来源>/<样本>/case.json），按路径排序。"""
    found = []
    root = os.path.join(CASES_ROOT, source) if source else CASES_ROOT
    for dirpath, _dirnames, filenames in os.walk(root):
        if "case.json" in filenames:
            found.append(dirpath)
    return sorted(found)


def load_case(case_dir):
    with open(os.path.join(case_dir, "case.json"), "r", encoding="utf-8") as handle:
        case = json.load(handle)
    case["_dir"] = case_dir
    case["_name"] = os.path.relpath(case_dir, CASES_ROOT)
    return case


def load_expected(case_dir):
    path = os.path.join(case_dir, "expected.json")
    if not os.path.isfile(path):
        return None
    with open(path, "r", encoding="utf-8") as handle:
        return json.load(handle)


def prepare_home(case, work):
    """把样本的 home/ 拷进临时目录（保留修改时间）。"""
    home = os.path.join(work, "home")
    source = os.path.join(case["_dir"], "home")
    if os.path.isdir(source):
        shutil.copytree(source, home, symlinks=True)
    else:
        os.makedirs(home)
    mtimes = case.get("mtimes") or {}
    for relative, value in mtimes.items():
        path = os.path.join(home, relative)
        if os.path.exists(path):
            os.utime(path, (value, value))
    return home


# 开发机的环境变量一律不带进来（只留这几个无害的）：否则本机导出的真实密钥、GROK_HOME、XDG_* 之类
# 会改变样本走的路径，--write-golden 还可能把真实密钥随请求头写进 expected.json。
_PASSTHROUGH_ENV = ("LANG", "LC_ALL", "LC_CTYPE", "TMPDIR")
_SAFE_PATH = "/usr/bin:/bin:/usr/sbin:/sbin"


def case_env(case, home):
    env = {key: os.environ[key] for key in _PASSTHROUGH_ENV if key in os.environ}
    env.update({"HOME": home, "TZ": case.get("tz", DEFAULT_TZ), "PATH": _SAFE_PATH})
    env.update({key: str(value) for key, value in (case.get("env") or {}).items()})
    return env


def snapshot_state(home):
    """HOME 下 .tokei 里每个 JSON 文件解析后的内容（比较写下的缓存和状态）。"""
    state = {}
    root = os.path.join(home, STATE_DIR)
    for dirpath, _dirnames, filenames in os.walk(root):
        for name in filenames:
            if not name.endswith(".json") or name.startswith(".tmp-"):
                continue
            path = os.path.join(dirpath, name)
            relative = os.path.relpath(path, home)
            try:
                with open(path, "r", encoding="utf-8") as handle:
                    state[relative] = json.load(handle)
            except (OSError, ValueError):
                state[relative] = "<unreadable>"
    return state


def changed_state(before, after, ignore=()):
    """写下或改过的状态文件，以及被删掉的（记成 "<deleted>"）。"""
    changed = {path: value for path, value in after.items()
               if before.get(path) != value and path not in ignore}
    changed.update({path: "<deleted>" for path in before if path not in after and path not in ignore})
    return dict(sorted(changed.items()))


# ---------------------------------------------------------------- 应答

def _header_items(headers):
    """请求头按 urllib 的写法规整（名字首字母大写、其余小写），按名字排序。"""
    return sorted((str(name).capitalize(), str(value)) for name, value in (headers or {}).items())


def _body_text(body):
    if body is None:
        return None
    if isinstance(body, bytes):
        try:
            text = body.decode("utf-8")
        except UnicodeDecodeError:
            return "<binary>"
    else:
        text = str(body)
    try:
        return json.loads(text)
    except ValueError:
        return text


class Recordings:
    """按样本应答请求和命令，并记下两边各发了什么。"""

    def __init__(self, case):
        self.http = list(case.get("http") or [])
        self.commands = list(case.get("commands") or [])
        self.used = {}
        self.request_log = []
        self.command_log = []

    def _pick(self, entries, matches, key):
        hits = [index for index, entry in enumerate(entries) if matches(entry)]
        if not hits:
            return None
        count = self.used.get((key, tuple(hits)), 0)
        self.used[(key, tuple(hits))] = count + 1
        return entries[hits[min(count, len(hits) - 1)]]

    def answer_http(self, method, url, headers, body):
        self.request_log.append({"method": method, "url": url, "headers": _header_items(headers),
                                 "body": _body_text(body)})
        entry = self._pick(self.http, lambda e: e.get("url") == url
                           and e.get("method", "GET").upper() == method.upper(), "http")
        if entry is None:
            raise urllib.error.URLError("no recording for " + url)
        if "error" in entry:
            error = entry["error"]
            kind = error.get("type", "URLError")
            message = error.get("message", "")
            if kind == "URLError":
                raise urllib.error.URLError(message)
            if kind == "TimeoutError":
                raise TimeoutError(message)
            raise OSError(message)
        if "json" in entry:
            data = json.dumps(entry["json"], ensure_ascii=False).encode("utf-8")
        else:
            data = str(entry.get("body", "")).encode("utf-8")
        return int(entry.get("status", 200)), dict(entry.get("headers") or {}), data

    def answer_command(self, argv, input_data=None):
        argv = [str(part) for part in argv]
        self.command_log.append({"argv": argv, "input": _body_text(input_data)})

        def matches(entry):
            if "argv" in entry:
                return entry["argv"] == argv
            prefix = entry.get("argv_prefix") or []
            return argv[:len(prefix)] == prefix

        entry = self._pick(self.commands, matches, "cmd")
        if entry is None:
            raise FileNotFoundError(2, "No such file or directory", argv[0] if argv else "")
        if entry.get("timeout"):
            raise subprocess.TimeoutExpired(argv, entry.get("seconds", 1))
        return (int(entry.get("returncode", 0)), str(entry.get("stdout", "")).encode("utf-8"),
                str(entry.get("stderr", "")).encode("utf-8"))


# ---------------------------------------------------------------- 新采集器：回放版 Context

def replay_context(case, recordings, env):
    from collector.quotas.context import Completed, Context, Response

    class ReplayContext(Context):
        def now(self):
            return float(case["now"])

        def request(self, url, *, method="GET", headers=None, body=None, timeout=5, max_bytes=1 << 20,
                    insecure_loopback_tls=False):
            status, response_headers, data = recordings.answer_http(method, url, headers, body)
            return Response(status, response_headers, data[:max_bytes + 1])

        def run(self, argv, *, timeout, input=None, env=None, cwd=None, max_output=None):
            code, stdout, stderr = recordings.answer_command(argv, input)
            if max_output is not None:
                stdout, stderr = stdout[:max_output + 1], b""
            return Completed(code, stdout, stderr)

    return ReplayContext(env=env)


def _hooks(case):
    name = case.get("hooks")
    if not name:
        return None
    if HERE not in sys.path:
        sys.path.insert(0, HERE)
    return importlib.import_module(f"quota_hooks.{name}")


def _resolve_new(spec):
    module_name, _, function = spec.partition(":")
    module = importlib.import_module(f"collector.quotas.{module_name}")
    return getattr(module, function or "fetch")


def run_new(case):
    """在本进程里跑新采集器 → {"output", "requests", "commands", "state"}。"""
    import time
    work = tempfile.mkdtemp(prefix="tokei-quota-new-")
    saved = dict(os.environ)
    cleanups = []
    try:
        home = prepare_home(case, work)
        env = case_env(case, home)
        os.environ.clear()
        os.environ.update(env)
        time.tzset()
        before = snapshot_state(home)
        recordings = Recordings(case)
        ctx = replay_context(case, recordings, env)
        hooks = _hooks(case)
        if hooks is not None and hasattr(hooks, "patch_new"):
            undo = hooks.patch_new(ctx, case)
            if callable(undo):
                cleanups.append(undo)
        output = _call(lambda: _resolve_new(case["call"]["new"])(ctx))
        after = snapshot_state(home)
        return _home_marked(_plain({"output": output, "requests": recordings.request_log,
                                    "commands": recordings.command_log,
                                    "state": changed_state(before, after, case.get("ignore_state") or ())}),
                            home)
    finally:
        for undo in reversed(cleanups):
            undo()
        os.environ.clear()
        os.environ.update(saved)
        time.tzset()
        shutil.rmtree(work, ignore_errors=True)


def _call(function):
    """调用并把抛出的异常记成 {"raised": "类型: 信息"}（旧脚本联网失败时直接抛，由外层记进 errors）。"""
    try:
        return function()
    except Exception as error:
        return {"raised": f"{type(error).__name__}: {error}"}


def _home_marked(value, home):
    """临时 HOME 的路径每次都不同，换成 <HOME> 再比。"""
    prefixes = sorted({os.path.realpath(home), os.path.abspath(home)}, key=len, reverse=True)

    def walk(item):
        if isinstance(item, str):
            for prefix in prefixes:
                item = item.replace(prefix, "<HOME>")
            return item
        if isinstance(item, list):
            return [walk(x) for x in item]
        if isinstance(item, dict):
            return {walk(k): walk(v) for k, v in item.items()}
        return item
    return walk(value)


def _plain(value):
    """转成 JSON 能表示的样子（集合按排序列表），两边才能逐字段比。"""
    return json.loads(json.dumps(value, ensure_ascii=False, default=lambda v: sorted(v)
                                 if isinstance(v, (set, frozenset)) else str(v)))


# ---------------------------------------------------------------- 旧脚本：子进程里冻结时钟、替换联网和命令

def run_old(case):
    """在子进程里跑旧脚本的对应函数 → 与 run_new 同样结构。"""
    work = tempfile.mkdtemp(prefix="tokei-quota-old-")
    try:
        home = prepare_home(case, work)
        env = case_env(case, home)
        out = os.path.join(work, "old.json")
        command = [sys.executable, os.path.abspath(__file__), "--run-old", case["_dir"], home, out]
        subprocess.run(command, check=True, env=env, cwd=REPO)
        with open(out, "r", encoding="utf-8") as handle:
            return json.load(handle)
    finally:
        shutil.rmtree(work, ignore_errors=True)


def _freeze_clock(moment):
    import datetime as datetime_module
    import time

    real_datetime, real_date = datetime_module.datetime, datetime_module.date

    class FrozenDatetime(real_datetime):
        @classmethod
        def now(cls, tz=None):
            return cls.fromtimestamp(moment, tz)

        @classmethod
        def utcnow(cls):
            return cls.fromtimestamp(moment, datetime_module.timezone.utc).replace(tzinfo=None)

        @classmethod
        def today(cls):
            return cls.fromtimestamp(moment)

    class FrozenDate(real_date):
        @classmethod
        def today(cls):
            return real_datetime.fromtimestamp(moment).date()

    datetime_module.datetime = FrozenDatetime
    datetime_module.date = FrozenDate
    time.time = lambda: float(moment)
    time.time_ns = lambda: int(moment * 1_000_000_000)


class _FakeResponse(io.BytesIO):
    def __init__(self, status, headers, data):
        super().__init__(data)
        self.status = self.code = status
        self.headers = self.msg = _HeaderView(headers)

    def getcode(self):
        return self.status

    def info(self):
        return self.headers

    def geturl(self):
        return ""


class _HeaderView(dict):
    def get_all(self, name, default=None):
        value = self.get(name)
        return [value] if value is not None else default

    def items(self):
        return list(super().items())


def _patch_old_io(recordings):
    import urllib.request

    def fake_open(self, fullurl, data=None, timeout=None):
        if isinstance(fullurl, str):
            fullurl = urllib.request.Request(fullurl, data=data)
        body = fullurl.data if fullurl.data is not None else data
        headers = dict(fullurl.header_items())
        status, response_headers, payload = recordings.answer_http(
            fullurl.get_method(), fullurl.full_url, headers, body)
        if 200 <= status < 300:
            return _FakeResponse(status, response_headers, payload)
        raise urllib.error.HTTPError(fullurl.full_url, status, f"HTTP {status}",
                                     _HeaderView(response_headers), io.BytesIO(payload))

    urllib.request.OpenerDirector.open = fake_open

    real_run = subprocess.run

    def fake_run(args, *pargs, **kwargs):
        argv = [args] if isinstance(args, str) else list(args)
        input_data = kwargs.get("input")
        try:
            code, stdout, stderr = recordings.answer_command(argv, input_data)
        except subprocess.TimeoutExpired:
            raise
        text = kwargs.get("text") or kwargs.get("universal_newlines") or kwargs.get("encoding")
        if text:
            stdout, stderr = stdout.decode("utf-8", "replace"), stderr.decode("utf-8", "replace")
        capture = kwargs.get("capture_output") or kwargs.get("stdout") is not None
        result = subprocess.CompletedProcess(argv, code, stdout if capture else None,
                                             stderr if capture else None)
        if kwargs.get("check") and code:
            raise subprocess.CalledProcessError(code, argv, result.stdout, result.stderr)
        return result

    subprocess.run = fake_run

    def fake_popen(args, *pargs, **kwargs):
        argv = [args] if isinstance(args, str) else list(args)
        recordings.command_log.append({"argv": [str(part) for part in argv], "input": None,
                                       "popen": True})
        raise FileNotFoundError(2, "No such file or directory", argv[0] if argv else "")

    subprocess.Popen = fake_popen
    return real_run


def _old_main(case_dir, home, out):
    import time
    time.tzset()
    case = load_case(case_dir)
    _freeze_clock(float(case["now"]))
    recordings = Recordings(case)
    before = snapshot_state(home)
    _patch_old_io(recordings)
    import importlib.util
    spec = importlib.util.spec_from_file_location("tokei_old_collector", OLD_SCRIPT)
    old = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(old)
    hooks = _hooks(case)
    if hooks is not None and hasattr(hooks, "patch_old"):
        hooks.patch_old(old, case)
    output = _call(getattr(old, case["call"]["old"]))
    after = snapshot_state(home)
    result = _home_marked(_plain({"output": output, "requests": recordings.request_log,
                                  "commands": recordings.command_log,
                                  "state": changed_state(before, after, case.get("ignore_state") or ())}),
                          home)
    with open(out, "w", encoding="utf-8") as handle:
        json.dump(result, handle, ensure_ascii=False, indent=1, sort_keys=True)


# ---------------------------------------------------------------- 比较

def differences(old, new, where="", limit=60):
    """逐字段比较，列出不同之处（数值类型也要一致：0 与 0.0 算不同）。"""
    found = []

    def walk(a, b, path):
        if len(found) >= limit:
            return
        if isinstance(a, dict) and isinstance(b, dict):
            for key in sorted(set(a) | set(b), key=str):
                if key not in b:
                    found.append(f"{path}.{key}: 新的缺这一项（旧 {_short(a[key])}）")
                elif key not in a:
                    found.append(f"{path}.{key}: 新的多出这一项（新 {_short(b[key])}）")
                else:
                    walk(a[key], b[key], f"{path}.{key}")
            return
        if isinstance(a, list) and isinstance(b, list):
            if len(a) != len(b):
                found.append(f"{path}: 条数不同 旧 {len(a)} / 新 {len(b)}")
            for index, (x, y) in enumerate(zip(a, b)):
                walk(x, y, f"{path}[{index}]")
            return
        if a != b or type(a) is not type(b):
            found.append(f"{path}: 旧 {_short(a)} / 新 {_short(b)}")

    walk(old, new, where)
    return found


def _short(value):
    text = json.dumps(value, ensure_ascii=False, default=str)
    return text if len(text) <= 200 else text[:197] + "..."


if __name__ == "__main__":
    if len(sys.argv) == 5 and sys.argv[1] == "--run-old":
        sys.path.insert(0, HERE)
        _old_main(*sys.argv[2:5])
    else:
        print("仅供 scripts/collector_compare.py --quotas 和测试内部调用", file=sys.stderr)
        sys.exit(2)
