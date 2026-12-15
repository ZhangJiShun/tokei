"""额度查询碰外界的地方：当前时间、联网、子进程、环境变量。

每个额度来源只通过这里拿时间、发请求、跑命令，不直接调 time.time()、urllib 或 subprocess。
测试和新旧对比用回放版（tests/collector/quota_replay.py）替换它：时间固定、请求和命令按录好的样本应答。
"""

import ipaddress
import os
import ssl
import subprocess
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
                redirects=False, insecure_loopback_tls=False):
        """发一个 HTTP 请求 → Response（HTTP 错误码也正常返回，不抛）。

        读到 max_bytes + 1 字节为止，调用方据此判断“响应太大”。
        redirects=False 时不跟随跳转（3xx 原样返回）；目标是本机回环地址时不走系统代理，
        insecure_loopback_tls 只对本机回环地址的 https 生效（本机服务的自签证书）。
        网络不通、超时抛 OSError（urllib.error.URLError 是它的子类）。
        """
        request = urllib.request.Request(url, data=body, headers=dict(headers or {}), method=method)
        parsed = urlsplit(url)
        handlers = []
        if not redirects:
            handlers.append(_NoRedirect())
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
    def run(self, argv, *, timeout, input=None, env=None, cwd=None):
        """跑一个命令到结束 → Completed；超时抛 subprocess.TimeoutExpired，找不到命令抛 OSError。"""
        result = subprocess.run(list(argv), input=input, capture_output=True, timeout=timeout,
                                env=env, cwd=cwd, stdin=None if input is not None else subprocess.DEVNULL)
        return Completed(result.returncode, result.stdout, result.stderr)
