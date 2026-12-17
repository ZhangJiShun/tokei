"""Codex 压缩会话（.jsonl.zst）的读取与缓存回归测试。

数据全是合成的。依赖命令行 zstd 的用例在没装时会跳过；
「原始读取器」那条用的是替身，不要求本机装了任何 Python 解码库。"""
import builtins
import contextlib
import io
import os
import shutil
import subprocess
import types
import unittest
import unittest.mock as mock

import codex_support as support
from codex_support import CodexTestCase
from collector.core import compressed
from collector.tools import codex
from test_codex_zstd_rollout import (
    line as rollout_line,
    token_count_line,
    zstd_bytes,
)

CLI_CANDIDATES = ("/opt/homebrew/bin/zstd", "/usr/local/bin/zstd", "/usr/bin/zstd")
PY_DECODER_MODULES = ("compression", "compression.zstd")
SESSION_CWD = "/synthetic/project"


def find_zstd_cli():
    usable = [c for c in (shutil.which("zstd"),) + CLI_CANDIDATES
              if c and os.path.isfile(c) and os.access(c, os.X_OK)]
    return os.path.realpath(usable[0]) if usable else None


@contextlib.contextmanager
def blocked_imports(names, fake=None):
    """让 import 这些模块时抛 ImportError；fake 里给了替身的模块名返回替身。"""
    real_import = builtins.__import__
    fake = fake or {}

    def guarded(name, *args, **kwargs):
        if name in fake:
            return fake[name]
        if name in names:
            raise ImportError("测试里屏蔽了 " + name)
        return real_import(name, *args, **kwargs)

    with mock.patch("builtins.__import__", side_effect=guarded):
        yield


class CodexZstdRegressionTests(CodexTestCase):
    def setUp(self) -> None:
        super().setUp()
        self.sessions = self.codex_sessions()
        os.makedirs(self.sessions)
        self.rollout = os.path.join(os.path.realpath(self.sessions), "rollout-fixture.jsonl.zst")

    def payload(self, total=300) -> bytes:
        rows = [
            rollout_line("2024-01-08T00:00:00Z", type="session_meta",
                         payload={"id": "shared-session", "cwd": SESSION_CWD}),
            rollout_line("2024-01-08T00:00:01Z", type="turn_context", payload={"model": "gpt-5.5"}),
            token_count_line("2024-01-08T00:02:00Z", (total, 0, 25, 5), (total, 0, 25, 5)),
        ]
        return ("\n".join(rows) + "\n").encode("utf-8")

    def compress(self, raw):
        packed = zstd_bytes(raw)
        if packed is not None:
            return packed
        cli = find_zstd_cli()
        if cli is None:
            self.skipTest("本机没有可用的 zstd 压缩器")
        return subprocess.run([cli, "-c"], input=raw, capture_output=True,
                              check=True, timeout=5).stdout

    def put(self, path, data):
        with open(path, "wb") as out:
            out.write(data)

    def need_cli(self):
        cli = find_zstd_cli()
        if cli is None:
            self.skipTest("本机没有 zstd 命令行")
        return cli

    def without_python_decoders(self) -> contextlib.AbstractContextManager:
        return blocked_imports(PY_DECODER_MODULES + ("zstandard",))

    def cached_files(self):
        return support.read_json(os.path.join(self.cache, "codex.json"))["files"]

    def test_first_read_then_cached_read_then_rewrite(self):
        self.put(self.rollout, self.compress(self.payload()))
        cold = self.total()
        self.assertEqual((300, 25), (cold["in"], cold["out"]))
        with mock.patch.object(codex, "parse_file", wraps=codex.parse_file) as parse:
            cached = self.total()
        self.assertEqual(0, parse.call_count)
        self.assertEqual((300, 25), (cached["in"], cached["out"]))
        self.put(self.rollout, self.compress(self.payload(500)))
        info = os.stat(self.rollout)  # 精度低的文件系统上也要让缓存认出文件变了
        os.utime(self.rollout, ns=(info.st_atime_ns, info.st_mtime_ns + 2_000_000_000))
        fresh = self.total()
        self.assertEqual((500, 25, 1), (fresh["in"], fresh["out"], fresh["sessions"]))

    def test_same_session_as_plain_and_compressed_file_is_counted_once(self):
        self.put(self.rollout, self.compress(self.payload()))
        plain = os.path.join(os.path.realpath(self.sessions), "rollout-fixture.jsonl")
        self.put(plain, self.payload())
        for _ in range(2):
            result = self.total()
            self.assertEqual((300, 25, 1), (result["in"], result["out"], result["sessions"]))
        self.assertEqual(1, len(codex.canonical_copies(self.cached_files())))

    def test_undecodable_file_is_not_cached_as_an_empty_session(self):
        self.need_cli()
        self.put(self.rollout, b"not a zstd frame")
        with self.without_python_decoders():
            result = self.total()
        self.assertEqual(0, result["in"])
        cache_file = os.path.join(self.cache, "codex.json")
        known = self.cached_files() if os.path.exists(cache_file) else {}
        self.assertNotIn(self.rollout, known)

    def test_cli_failure_raises_and_child_processes_are_reaped(self):
        self.need_cli()
        self.put(self.rollout, b"not a zstd frame")
        real_popen = subprocess.Popen
        started = []

        def recording_popen(*args, **kwargs):
            child = real_popen(*args, **kwargs)
            started.append(child)
            return child

        with self.without_python_decoders(), \
             mock.patch.object(compressed.subprocess, "Popen", side_effect=recording_popen):
            with self.assertRaises((OSError,)):
                with compressed.open_log(self.rollout) as stream:
                    while stream.read(65536):
                        pass
        self.assertGreater(len(started), 0)
        for child in started:
            self.assertIsNotNone(child.poll())
            self.assertNotEqual(0, child.returncode)

    def test_zstd_found_on_path_is_the_one_launched(self):
        cli = self.need_cli()
        folder = os.path.join(self.work, "bin with spaces")
        os.makedirs(folder)
        alias = os.path.join(folder, "zstd.exe" if os.name == "nt" else "zstd")
        try:
            os.symlink(cli, alias)
        except OSError as problem:
            self.skipTest("建不了测试用的命令行软链接：%s" % problem)
        self.put(self.rollout, self.compress(self.payload()))
        hidden = set(CLI_CANDIDATES)
        real_exists = os.path.exists
        real_popen = subprocess.Popen

        def exists_except_fixed(path):
            return os.fspath(path) not in hidden and real_exists(path)

        with self.without_python_decoders(), mock.patch.dict(os.environ, {"PATH": folder}), \
             mock.patch.object(compressed.os.path, "exists", side_effect=exists_except_fixed), \
             mock.patch.object(compressed.subprocess, "Popen", wraps=real_popen) as popen:
            with compressed.open_log(self.rollout) as stream:
                self.assertEqual(self.payload(), stream.read())
        argv = popen.call_args.args[0]
        self.assertEqual(os.path.normcase(alias), os.path.normcase(argv[0]))
        self.assertEqual(["-dc", "--", self.rollout], argv[1:])

    def test_library_stream_without_readline_gets_buffered(self):
        raw = self.payload()

        class BareReader(io.RawIOBase):  # 只给 readinto/read，故意不给 readline
            def __init__(self, upstream):
                self.upstream = upstream
                self.stream = io.BytesIO(raw)

            def readinto(self, buffer):
                return self.stream.readinto(buffer)

            def read(self, count=-1):
                return self.stream.read(count)

            readable = lambda self: True  # noqa: E731

            def readline(self, limit=-1):
                raise io.UnsupportedOperation("这个读取器没有 readline")

            def close(self) -> None:
                for handle in (self.upstream, self.stream):
                    handle.close()
                io.RawIOBase.close(self)

        decoder = types.SimpleNamespace(stream_reader=BareReader)
        stand_in = types.SimpleNamespace(ZstdDecompressor=lambda: decoder)
        self.put(self.rollout, b"synthetic raw-reader input")
        with blocked_imports(PY_DECODER_MODULES, fake={"zstandard": stand_in}):
            self.assertEqual(("shared-session", None, None), codex.session_meta(self.rollout))
            self.assertEqual(SESSION_CWD, codex.session_cwd(self.rollout))
            with compressed.open_log(self.rollout) as stream:
                self.assertEqual(raw[:4], stream.readline(4))

    def test_older_rules_version_forces_a_rebuild(self):
        self.put(self.rollout, self.compress(self.payload()))
        self.total()
        cache_file = os.path.join(self.cache, "codex.json")
        stale = support.read_json(cache_file)
        stale["rules"] = codex.RULES_VERSION - 1  # 换了解码方式之前留下的旧缓存
        for item in stale["files"].values():
            item["events"] = []
        support.write_json(cache_file, stale)
        with mock.patch.object(codex, "parse_file", wraps=codex.parse_file) as parse:
            rebuilt = self.total()
        self.assertGreater(parse.call_count, 0)
        self.assertEqual(codex.RULES_VERSION, support.read_json(cache_file)["rules"])
        self.assertEqual(300, rebuilt["in"])

    def test_installed_zstandard_package_reads_metadata_and_usage(self):
        try:
            import zstandard
        except ModuleNotFoundError:
            self.skipTest("没装可选的 zstandard 库")
        self.put(self.rollout, self.compress(self.payload()))
        with blocked_imports(PY_DECODER_MODULES), \
             mock.patch.object(zstandard, "ZstdDecompressor",
                               wraps=zstandard.ZstdDecompressor) as decoder:
            self.assertEqual(("shared-session", None, None), codex.session_meta(self.rollout))
            self.assertEqual(SESSION_CWD, codex.session_cwd(self.rollout))
            with compressed.open_log(self.rollout) as stream:
                self.assertEqual(self.payload()[:7], stream.readline(7))
            result = self.total()
        self.assertLessEqual(3, decoder.call_count)
        self.assertEqual((300, 25), (result["in"], result["out"]))

    def test_huge_history_is_not_cut_by_the_per_event_limit(self):
        # OpenClaw 单条事件 4 MiB 的上限不能变成 Codex 的历史上限
        big = rollout_line("2024-01-08T00:03:00Z", type="response_item",
                           payload={"type": "message", "text": "x" * (9 * 1024 * 1024)})
        last = token_count_line("2024-01-08T00:04:00Z", (500, 0, 25, 5), (200, 0, 0, 0))
        extra = (big + "\n" + last + "\n").encode()
        self.put(self.rollout, self.compress(self.payload() + extra))
        self.assertEqual(500, self.total()["in"])
        self.assertEqual(500, self.total()["in"])
        try:
            import zstandard
        except ModuleNotFoundError:
            return
        os.unlink(os.path.join(self.cache, "codex.json"))
        with blocked_imports(PY_DECODER_MODULES), \
             mock.patch.object(zstandard, "ZstdDecompressor",
                               wraps=zstandard.ZstdDecompressor) as decoder:
            again = self.total()
        self.assertGreater(decoder.call_count, 0)
        self.assertEqual(500, again["in"])
