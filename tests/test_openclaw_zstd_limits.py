"""OpenClaw 事务里 zstd 事件正文的输出上限与窗口上限（collector.tools.openclaw，用真实的 zstd 后端）。"""
import builtins, contextlib, io, json, os, sqlite3, sys, tempfile, unittest
import unittest.mock as mock
import datetime as dt
import pathlib
Path = pathlib.Path

HERE = os.path.dirname(os.path.abspath(__file__))
for entry in (os.path.join(HERE, "collector"), os.path.dirname(HERE)):
    if entry not in sys.path:
        sys.path.insert(0, entry)

from collector.tools import openclaw  # noqa: E402
from rewrite_support import fixed_book  # noqa: E402

import importlib


def load_optional(*names):
    for module_name in names:
        try:
            return importlib.import_module(module_name)
        except ImportError:
            continue
    return None


BUILTIN_ZSTD = load_optional("compression.zstd")
THIRD_PARTY_ZSTD = load_optional("zstandard")

SMALL_EVENT = b'{"synthetic":true}'


class ZstdBoundsTests(unittest.TestCase):
    def need(self, flavour):
        if flavour == "stdlib" and BUILTIN_ZSTD is None:
            self.skipTest("本机 Python 没有内置 zstd")
        if flavour == "optional" and THIRD_PARTY_ZSTD is None:
            self.skipTest("本机没有装 zstandard 包")

    @contextlib.contextmanager  # 临时限定可导入的 zstd 实现
    def using(self, flavour):
        """只放行指定的 zstd 实现：另一种实现的导入要么被拒绝，要么算作错误。"""
        self.need(flavour)
        real_import = builtins.__import__

        def gate(name, *args, **kwargs):
            if flavour == "optional" and name in ("compression", "compression.zstd"):
                raise ImportError("假装只装了第三方包")
            if flavour == "stdlib" and name == "zstandard":
                raise AssertionError("应优先用内置实现，不该去导入第三方包")
            return real_import(name, *args, **kwargs)

        patcher = mock.patch("builtins.__import__", side_effect=gate)
        with patcher:
            yield  # 守卫生效期间执行调用方的代码

    def pack(self, raw, sized):
        if THIRD_PARTY_ZSTD is not None:
            return THIRD_PARTY_ZSTD.ZstdCompressor(write_content_size=sized).compress(raw)
        if BUILTIN_ZSTD is None:
            self.skipTest("没有可用的 zstd 编码器造样本")
        if sized:
            return BUILTIN_ZSTD.compress(raw)
        encoder = BUILTIN_ZSTD.ZstdCompressor()
        return encoder.compress(raw) + encoder.flush()

    def exercise_output_cap(self, flavour):
        self.need(flavour)
        limit = openclaw._MAX_EVENT_BYTES
        for sized in (True, False):
            with self.subTest(backend=flavour, known_size=sized):
                at_limit = b"x" * limit
                with self.using(flavour):
                    self.assertEqual(openclaw.inflate(self.pack(at_limit, sized)), at_limit)
                over = self.pack(b"x" * (limit + 1), sized)
                with self.using(flavour):
                    self.assertIsNone(openclaw.inflate(over), "oversized frame was accepted")

    def test_builtin_backend_caps_output_with_or_without_declared_size(self):
        self.exercise_output_cap("stdlib")

    def test_third_party_backend_caps_output_with_or_without_declared_size(self):
        self.exercise_output_cap("optional")

    def exercise_window_cap(self, flavour):
        self.need(flavour)
        data = bytearray(self.pack(SMALL_EVENT, False))
        self.assertFalse(data[4] & 0x20)  # 非单段帧：第 6 个字节是窗口描述符
        data[5] = (25 - 10) << 3  # 合法的 32 MiB 窗口，而实际输出极小
        forged = bytes(data)
        if THIRD_PARTY_ZSTD is not None:
            self.assertEqual(THIRD_PARTY_ZSTD.get_frame_parameters(forged).window_size, 32 << 20)
            with THIRD_PARTY_ZSTD.ZstdDecompressor().stream_reader(io.BytesIO(forged)) as stream:
                self.assertEqual(stream.read(), SMALL_EVENT)
        with self.using(flavour):
            self.assertIsNone(openclaw.inflate(forged))

    def test_builtin_backend_refuses_inflated_window(self):
        self.exercise_window_cap("stdlib")

    def test_third_party_backend_refuses_inflated_window(self):
        self.exercise_window_cap("optional")

    def exercise_malformed(self, flavour):
        self.need(flavour)
        for sized in (True, False):
            valid = self.pack(SMALL_EVENT, sized)
            broken = {
                "truncated": valid[:-1],
                "trailing": valid + b"garbage",
                "extra-frame": valid + self.pack(b"extra", sized),
                "oversized-extra-frame": valid + self.pack(b"x" * (openclaw._MAX_EVENT_BYTES + 1), sized),
            }
            for label, data in broken.items():
                with self.subTest(backend=flavour, known_size=sized, case=label), self.using(flavour):
                    self.assertIsNone(openclaw.inflate(data))

    def test_builtin_backend_refuses_cut_off_or_padded_frames(self):
        self.exercise_malformed("stdlib")

    def test_third_party_backend_refuses_cut_off_or_padded_frames(self):
        self.exercise_malformed("optional")

    def test_builtin_backend_wins_and_never_touches_the_package(self):
        data = self.pack(b"small event", True)
        with self.using("stdlib"):
            self.assertTrue(openclaw.zstd_available())
            self.assertEqual(openclaw.inflate(data), b"small event")

    def test_real_optional_backend_feeds_sqlite_usage(self):
        if THIRD_PARTY_ZSTD is None:
            self.skipTest("本机没有装 zstandard 包")
        now = dt.datetime.now().astimezone()
        usage = {"input": 7, "output": 2, "totalTokens": 9, "cost": {"total": 0.1}}
        event = {"type": "message", "id": "real-module-event", "timestamp": now.isoformat(),
                 "message": {"role": "assistant", "model": "vendor/test", "usage": usage}}
        packed = THIRD_PARTY_ZSTD.ZstdCompressor(write_content_size=False).compress(json.dumps(event).encode())
        with tempfile.TemporaryDirectory() as scratch:
            db_path = Path(scratch, "agent.sqlite")
            with contextlib.closing(sqlite3.connect(db_path)) as db:
                db.execute("CREATE TABLE transcript_events (session_id TEXT, seq INTEGER, event_json TEXT, "
                           "created_at INTEGER, event_zstd BLOB)")
                db.execute("INSERT INTO transcript_events VALUES (?, ?, NULL, ?, ?)",
                           ("real-module-session", 1, int(now.timestamp() * 1000), packed))
                db.commit()
            with self.using("optional"):
                found = openclaw.read_agent_database(str(db_path), fixed_book())
        day = found["real-module-session"]["days"][now.date().isoformat()]
        self.assertEqual([day["in"], day["out"]], [7, 2])


if __name__ == '__main__':
    raise SystemExit(unittest.main())
