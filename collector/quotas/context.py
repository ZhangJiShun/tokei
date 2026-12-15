"""额度查询碰外界的地方：当前时间、联网、子进程、环境变量。

每个额度来源只通过这里拿时间、发请求、跑命令，不直接调 time.time()、urllib 或 subprocess。
测试和新旧对比用回放版（tests/collector/quota_replay.py）替换它：时间固定、请求和命令按录好的样本应答。

例外（不经过这里，测试另行替换或只读本机文件）：
- collector/core/paths.py 定位目录时读 os.environ；
- Antigravity 探测本机语言服务进程用 antigravity_probe.System（起停进程组），测试换成 ctx.antigravity_system；
- Grok Bot 本机辅助进程的启动、存活检查、等待（grok_bot_helper 的 _spawn / _process_alive / _sleep）；
- Cursor 读本机 SQLite（state.vscdb）、Devin 和 OpenCode Go 读本机 SQLite、Sub2API 读 /etc/localtime 取本机时区；
- OpenCode Go 按 CURL_PATHS 判断本机 curl 是否存在（回放时换成空）。
"""

import ipaddress
import os
import ssl
import subprocess
import tempfile
import time
import urllib.error
import urllib.request
from datetime import datetime
from urllib.parse import urlsplit


class Response:
    __slots__ = ("status", "headers", "body")

    def __init__(self, status, headers, body):
        self.status = status
        self.headers = headers or {}
        self.body = body


class Completed:
    __slots__ = ("returncode", "stdout", "stderr")

    def __init__(self, returncode, stdout=b"", stderr=b""):
        self.returncode = returncode
        self.stdout = stdout
        self.stderr = stderr


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def _is_loopback(host):
    try:
        return ipaddress.ip_address(host).is_loopback
    except (TypeError, ValueError):
        return host == "localhost"


class Context:
    def __init__(self, env=None):
        self.env = os.environ if env is None else env
        self.tools = {}           # 本轮各工具的用量结果（Codex 额度要用日志里的读数和逐小时用量）
        self.local_only = False   # True 时不联网，只用本机已有的读数

    # ---- 时间
    def now(self):
        """当前时刻（epoch 秒，浮点）。"""
        return time.time()

    def now_datetime(self):
        """当前本地时间（不带时区的 datetime，与 datetime.now() 相同）。"""
        return datetime.fromtimestamp(self.now())

    def monotonic(self):
        return time.monotonic()

    # ---- 联网
    def request(self, url, *, method="GET", headers=None, body=None, timeout=5, max_bytes=1 << 20,
                insecure_loopback_tls=False):
        """发一个 HTTP 请求 → Response（HTTP 错误码也正常返回，不抛）。

        读到 max_bytes + 1 字节为止，调用方据此判断“响应太大”。
        从不跟随跳转（3xx 原样返回）：请求头里的凭据不会被带到别的主机。目标是本机回环地址时不走系统代理，
        insecure_loopback_tls 只对本机回环地址的 https 生效（本机服务的自签证书）。
        网络不通、超时抛 OSError（urllib.error.URLError 是它的子类）。
        """
        request = urllib.request.Request(url, data=body, headers=dict(headers or {}), method=method)
        parsed = urlsplit(url)
        handlers = [_NoRedirect()]
        if _is_loopback(parsed.hostname):
            handlers.append(urllib.request.ProxyHandler({}))
            if insecure_loopback_tls and parsed.scheme == "https":
                handlers.append(urllib.request.HTTPSHandler(context=ssl._create_unverified_context()))
        opener = urllib.request.build_opener(*handlers)
        try:
            with opener.open(request, timeout=timeout) as response:
                return Response(response.status, dict(response.headers.items()),
                                response.read(max_bytes + 1))
        except urllib.error.HTTPError as error:
            with error:
                try:
                    data = error.read(max_bytes + 1)
                except OSError:
                    data = b""
                return Response(error.code, dict(error.headers.items()) if error.headers else {}, data)

    # ---- 子进程
    def run(self, argv, *, timeout, input=None, env=None, cwd=None, max_output=None):
        """跑一个命令到结束 → Completed；超时抛 subprocess.TimeoutExpired，找不到命令抛 OSError。

        max_output 给了时：输出先落到临时文件，只读回 max_output + 1 字节（调用方据此判断“太大”），
        错误输出丢弃——出问题的程序狂输出也不会把内存吃满。
        """
        stdin = None if input is not None else subprocess.DEVNULL
        if max_output is None:
            result = subprocess.run(list(argv), input=input, capture_output=True, timeout=timeout,
                                    env=env, cwd=cwd, stdin=stdin)
            return Completed(result.returncode, result.stdout, result.stderr)
        with tempfile.TemporaryFile() as output:
            result = subprocess.run(list(argv), input=input, stdout=output, stderr=subprocess.DEVNULL,
                                    timeout=timeout, env=env, cwd=cwd, stdin=stdin)
            output.seek(0)
            return Completed(result.returncode, output.read(max_output + 1), b"")
