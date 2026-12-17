"""压缩的 Codex 会话文件（.jsonl.zst）读取与缓存的长期回归。

输入都是合成的。需要命令行 zstd 的用例在本机没有时跳过；原始读取器那条是行为替身，不依赖已安装的库。
"""
import builtins
import contextlib
import io
import os
import shutil
import subprocess
import types
import unittest
from unittest import mock

import codex_support as cs
from codex_support import CodexTestCase
from collector.core import compressed
from collector.tools import codex
from test_codex_zstd_rollout import _record, _token_count, _zstd_compress


def _existing_cli():
    for executable in (shutil.which("zstd"), "/opt/homebrew/bin/zstd", "/usr/local/bin/zstd", "/usr/bin/zstd"):
        if executable and os.path.isfile(executable) and os.access(executable, os.X_OK):
            return os.path.realpath(executable)
    return None


class CodexZstdRegressionTests(CodexTestCase):
    def setUp(self):
        super().setUp()
        self.sessions = self.codex_sessions()
        os.makedirs(self.sessions)
        self.rollout = os.path.realpath(self.sessions) + "/rollout-fixture.jsonl.zst"

    def payload(self, total=300):
        return ("\n".join([
            _record("2024-01-08T00:00:00Z", type="session_meta",
                    payload={"id": "shared-session", "cwd": "/synthetic/project"}),
            _record("2024-01-08T00:00:01Z", type="turn_context", payload={"model": "gpt-5.5"}),
            _token_count("2024-01-08T00:02:00Z", (total, 0, 25, 5), (total, 0, 25, 5)),
        ]) + "\n").encode("utf-8")

    def compress(self, payload):
        data = _zstd_compress(payload)
        if data is not None:
            return data
        executable = _existing_cli()
        if executable is None:
            self.skipTest("no existing zstd encoder")
        return subprocess.run([executable, "-c"], input=payload, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, check=True, timeout=5).stdout

    def write(self, path, data):
        with open(path, "wb") as handle:
            handle.write(data)

    @contextlib.contextmanager
    def cli_only(self):
        original_import = builtins.__import__

        def missing_decoders(name, *args, **kwargs):
            if name in ("compression", "compression.zstd", "zstandard"):
                raise ImportError("synthetic missing Python decoder")
            return original_import(name, *args, **kwargs)

        with mock.patch("builtins.__import__", side_effect=missing_decoders):
            yield

    def require_cli(self):
        executable = _existing_cli()
        if executable is None:
            self.skipTest("existing zstd CLI unavailable")
        return executable

    def cache_files(self):
        return cs.read_json(os.path.join(self.cache, "codex.json"))["files"]

    def test_cold_warm_and_compressed_rewrite(self):
        self.write(self.rollout, self.compress(self.payload()))
        first = self.total()
        self.assertEqual((first["in"], first["out"]), (300, 25))
        with mock.patch.object(codex, "parse_file", wraps=codex.parse_file) as parse:
            warm = self.total()
        parse.assert_not_called()
        self.assertEqual((warm["in"], warm["out"]), (300, 25))
        self.write(self.rollout, self.compress(self.payload(500)))
        stat = os.stat(self.rollout)   # 低精度文件系统上也要让缓存失效
        os.utime(self.rollout, ns=(stat.st_atime_ns, stat.st_mtime_ns + 2_000_000_000))
        updated = self.total()
        self.assertEqual((updated["in"], updated["out"], updated["sessions"]), (500, 25, 1))

    def test_plain_and_compressed_mirrors_count_once(self):
        self.write(self.rollout, self.compress(self.payload()))
        self.write(os.path.join(os.path.realpath(self.sessions), "rollout-fixture.jsonl"), self.payload())
        initial, warm = self.total(), self.total()
        for result in (initial, warm):
            self.assertEqual((result["in"], result["out"], result["sessions"]), (300, 25, 1))
        entries = self.cache_files()
        self.assertEqual(len(codex.canonical_copies(entries)), 1)

    def test_corrupt_real_cli_does_not_cache_empty_session(self):
        self.require_cli()
        self.write(self.rollout, b"not a zstd frame")
        with self.cli_only():
            result = self.total()
        self.assertEqual(result["in"], 0)
        self.assertNotIn(self.rollout, self.cache_files() if os.path.exists(
            os.path.join(self.cache, "codex.json")) else {})

    def test_real_cli_nonzero_status_is_raised_and_reaped(self):
        self.require_cli()
        self.write(self.rollout, b"not a zstd frame")
        spawn, children = subprocess.Popen, []

        def track(*args, **kwargs):
            process = spawn(*args, **kwargs)
            children.append(process)
            return process

        with self.cli_only(), mock.patch.object(compressed.subprocess, "Popen", side_effect=track):
            with self.assertRaises(OSError):
                with compressed.open_log(self.rollout) as stream:
                    while stream.read(64 * 1024):
                        pass
        self.assertTrue(children)
        self.assertTrue(all(child.poll() is not None for child in children))
        self.assertTrue(all(child.returncode != 0 for child in children))

    def test_existing_path_executable_is_used(self):
        executable = self.require_cli()
        directory = os.path.join(self.work, "bin with spaces")
        os.makedirs(directory)
        alias = os.path.join(directory, "zstd.exe" if os.name == "nt" else "zstd")
        try:
            os.symlink(executable, alias)
        except OSError as exc:
            self.skipTest(f"cannot create CLI test symlink: {exc}")
        self.write(self.rollout, self.compress(self.payload()))
        fixed = {"/opt/homebrew/bin/zstd", "/usr/local/bin/zstd", "/usr/bin/zstd"}
        exists, spawn = os.path.exists, subprocess.Popen

        def without_fixed_paths(path):
            return False if os.fspath(path) in fixed else exists(path)

        with self.cli_only(), mock.patch.dict(os.environ, {"PATH": directory}), \
             mock.patch.object(compressed.os.path, "exists", side_effect=without_fixed_paths), \
             mock.patch.object(compressed.subprocess, "Popen", wraps=spawn) as launch:
            with compressed.open_log(self.rollout) as stream:
                self.assertEqual(stream.read(), self.payload())
        command = launch.call_args.args[0]
        self.assertEqual(os.path.normcase(command[0]), os.path.normcase(alias))
        self.assertEqual(command[1:], ["-dc", "--", self.rollout])

    def test_raw_library_reader_is_buffered_for_metadata(self):
        payload = self.payload()

        class RawReader(io.RawIOBase):   # 只有 readinto/read，没有 readline 的原始读取器
            def __init__(self, source):
                self.source = source
                self.data = io.BytesIO(payload)

            def readable(self):
                return True

            def readinto(self, target):
                return self.data.readinto(target)

            def read(self, size=-1):
                return self.data.read(size)

            def readline(self, size=-1):
                raise io.UnsupportedOperation("raw reader has no readline")

            def close(self):
                self.source.close()
                self.data.close()
                super().close()

        fake = types.SimpleNamespace(ZstdDecompressor=lambda: types.SimpleNamespace(stream_reader=RawReader))
        original_import = builtins.__import__

        def library_only(name, *args, **kwargs):
            if name in ("compression", "compression.zstd"):
                raise ImportError("simulate pre-3.14")
            if name == "zstandard":
                return fake
            return original_import(name, *args, **kwargs)

        self.write(self.rollout, b"synthetic raw-reader input")
        with mock.patch("builtins.__import__", side_effect=library_only):
            self.assertEqual(codex.session_meta(self.rollout), ("shared-session", None, None))
            self.assertEqual(codex.session_cwd(self.rollout), "/synthetic/project")
            with compressed.open_log(self.rollout) as stream:
                self.assertEqual(stream.readline(4), payload[:4])

    def test_rules_upgrade_rebuilds_old_decoder_dependent_cache(self):
        self.write(self.rollout, self.compress(self.payload()))
        self.total()
        cache_path = os.path.join(self.cache, "codex.json")
        saved = cs.read_json(cache_path)
        saved["rules"] = codex.RULES_VERSION - 1     # 解码方式不同时留下的旧缓存
        for entry in saved["files"].values():
            entry["events"] = []
        cs.write_json(cache_path, saved)
        with mock.patch.object(codex, "parse_file", wraps=codex.parse_file) as parse:
            recovered = self.total()
        self.assertTrue(parse.called)
        self.assertEqual(cs.read_json(cache_path)["rules"], codex.RULES_VERSION)
        self.assertEqual(recovered["in"], 300)

    def test_actual_optional_raw_reader_handles_metadata_and_usage(self):
        try:
            import zstandard
        except ImportError:
            self.skipTest("optional zstandard unavailable")
        self.write(self.rollout, self.compress(self.payload()))
        original_import = builtins.__import__
        constructor = zstandard.ZstdDecompressor

        def optional_only(name, *args, **kwargs):
            if name in ("compression", "compression.zstd"):
                raise ImportError("exercise installed zstandard")
            return original_import(name, *args, **kwargs)

        with mock.patch("builtins.__import__", side_effect=optional_only), \
             mock.patch.object(zstandard, "ZstdDecompressor", wraps=constructor) as decoder:
            self.assertEqual(codex.session_meta(self.rollout), ("shared-session", None, None))
            self.assertEqual(codex.session_cwd(self.rollout), "/synthetic/project")
            with compressed.open_log(self.rollout) as stream:
                self.assertEqual(stream.readline(7), self.payload()[:7])
            result = self.total()
        self.assertGreaterEqual(decoder.call_count, 3)
        self.assertEqual((result["in"], result["out"]), (300, 25))

    def test_large_rollout_history_is_not_subject_to_event_size_cap(self):
        # OpenClaw 的 4 MiB 单条事件上限不能变成 Codex 的历史上限
        large = _record("2024-01-08T00:03:00Z", type="response_item",
                        payload={"type": "message", "text": "x" * (9 * 1024 * 1024)})
        tail = _token_count("2024-01-08T00:04:00Z", (500, 0, 25, 5), (200, 0, 0, 0))
        self.write(self.rollout, self.compress(self.payload() + (large + "\n" + tail + "\n").encode()))
        result = self.total()
        self.assertEqual(result["in"], 500)
        self.assertEqual(self.total()["in"], 500)
        try:
            import zstandard
        except ImportError:
            return
        original_import = builtins.__import__

        def optional_only(name, *args, **kwargs):
            if name in ("compression", "compression.zstd"):
                raise ImportError("exercise large history through installed module")
            return original_import(name, *args, **kwargs)

        os.unlink(os.path.join(self.cache, "codex.json"))
        with mock.patch("builtins.__import__", side_effect=optional_only), \
             mock.patch.object(zstandard, "ZstdDecompressor", wraps=zstandard.ZstdDecompressor) as decoder:
            actual = self.total()
        self.assertTrue(decoder.called)
        self.assertEqual(actual["in"], 500)


if __name__ == "__main__":
    unittest.main()
