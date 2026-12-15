"""读 zstd 压缩的日志（Codex 归档会话是 .jsonl.zst）。

只用标准库：Python 3.14 起自带 compression.zstd；更老的 Python 依次退到第三方 zstandard
模块、系统里的 zstd 命令。都没有就报 OSError，调用方跳过这个文件。
"""

import io
import os
import shutil
import subprocess

ZSTD_COMMANDS = ("/opt/homebrew/bin/zstd", "/usr/local/bin/zstd", "/usr/bin/zstd")


class _Stream:
    """统一把解码器的各种异常换成 OSError，并负责收掉 zstd 子进程。"""

    def __init__(self, inner, process=None):
        self._inner = inner
        self._process = process

    def _call(self, method, n):
        try:
            data = getattr(self._inner, method)(n)
        except OSError:
            raise
        except Exception as exc:
            raise OSError(str(exc)) from exc
        # 读到头时确认解码进程正常退出，坏文件不能当成读完
        if self._process is not None and not data and n != 0:
            try:
                failed = self._process.wait(timeout=5)
            except subprocess.TimeoutExpired as exc:
                raise OSError("zstd decoder did not exit") from exc
            if failed:
                raise OSError("zstd decoder failed")
        return data

    def read(self, n=-1):
        return self._call("read", n)

    def readline(self, n=-1):
        return self._call("readline", n)

    def __iter__(self):
        while True:
            line = self.readline()
            if not line:
                return
            yield line

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        try:
            self._inner.close()
        finally:
            process = self._process
            if process is not None and process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=1)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=1)


def _python_decoder(path):
    try:
        from compression import zstd  # Python 3.14+
        return zstd.open(path, "rb")
    except Exception:
        pass
    source = None
    try:
        import zstandard
        source = open(path, "rb", buffering=0)
        return io.BufferedReader(zstandard.ZstdDecompressor().stream_reader(source))
    except Exception:
        if source is not None:
            source.close()
    return None


def open_zstd(path):
    inner = _python_decoder(path)
    if inner is not None:
        return _Stream(inner)
    commands = list(ZSTD_COMMANDS)
    on_path = shutil.which("zstd")
    if on_path:
        commands.append(on_path)
    for command in dict.fromkeys(commands):
        if not os.path.exists(command):
            continue
        try:
            process = subprocess.Popen([command, "-dc", "--", path], stdout=subprocess.PIPE,
                                       stderr=subprocess.DEVNULL)
        except OSError:
            continue
        return _Stream(process.stdout, process)
    raise OSError("no zstd decoder available")


def open_log(path):
    """按扩展名打开日志：.zst 解压读，其余原样二进制读。"""
    path = os.fspath(path)
    if path.endswith(".zst"):
        return open_zstd(path)
    return open(path, "rb")
