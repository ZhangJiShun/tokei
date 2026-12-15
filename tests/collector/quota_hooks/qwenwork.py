"""千问办公额度样本的额外替换。

1. 旧脚本用 http.client 直连本机适配器，回放只接管了 urllib：这里把 http.client.HTTPConnection 换成
   一个走 urllib（也就是走样本应答）的小替身。
2. 配置文件必须是 0600 一类的私有权限，git 只记 644/755：两边开跑前按 case["modes"]（默认 0600）改权限。
3. 缓存标记里有设备号和 inode，每次拷出来的临时文件都不同：两边都按 “1:1” 算，标记才固定得下来。
"""

import os

_DEFAULT_MODES = {".qwenworkcn/mcp-adaptor.config": 0o600, ".qwenworkcn/.status.json": 0o600}


def _apply_modes(case):
    home = os.environ["HOME"]
    modes = dict(_DEFAULT_MODES)
    modes.update({path: int(mode, 8) for path, mode in (case.get("modes") or {}).items()})
    for relative, mode in modes.items():
        path = os.path.join(home, relative)
        if os.path.isfile(path) and not os.path.islink(path):
            os.chmod(path, mode)


class _SameInode:
    """stat 结果的替身：设备号和 inode 固定为 1，其余照旧。"""

    def __init__(self, info):
        self._info = info

    st_dev = 1
    st_ino = 1

    def __getattr__(self, name):
        return getattr(self._info, name)


def patch_old(old, case):
    import http.client
    import io
    import urllib.error
    import urllib.request

    _apply_modes(case)
    real_lstat, real_fstat = os.lstat, os.fstat
    os.lstat = lambda path, *a, **k: _SameInode(real_lstat(path, *a, **k))
    os.fstat = lambda fd: _SameInode(real_fstat(fd))

    class Connection:
        def __init__(self, host, port=None, timeout=None):
            self.base = f"http://{host}:{port}"
            self.response = None

        def request(self, method, path, body=None, headers=None):
            request = urllib.request.Request(self.base + path, data=body, headers=dict(headers or {}),
                                             method=method)
            try:
                answer = urllib.request.OpenerDirector.open(None, request)
                self.response = Response(answer.status, dict(answer.headers), answer.read())
            except urllib.error.HTTPError as error:
                self.response = Response(error.code, dict(error.headers or {}), error.read())

        def getresponse(self):
            return self.response

        def close(self):
            pass

    class Response:
        def __init__(self, status, headers, data):
            self.status = status
            self._headers = headers
            self._data = io.BytesIO(data)

        def read(self, amount=None):
            return self._data.read(amount)

        def getheader(self, name, default=None):
            return next((value for key, value in self._headers.items() if key.lower() == name.lower()), default)

    http.client.HTTPConnection = Connection


def patch_new(ctx, case):
    from collector.quotas import qwenwork

    _apply_modes(case)
    original = qwenwork._inode
    qwenwork._inode = lambda info: "1:1"

    def undo():
        qwenwork._inode = original
    return undo
