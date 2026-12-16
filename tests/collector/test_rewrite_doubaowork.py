"""豆包 Work 采集：样本由 fixtures/doubaowork/make_fixture.py 生成（情况清单见那里的说明）。"""

import hashlib
import json
import os
import shutil
import struct
from datetime import datetime
from unittest import mock

from collector.tools import doubaowork
from rewrite_support import CollectorTestCase

UID_A, UID_B = "fixture-user-0001", "fixture-user-0002"
APP = ("Library", "Application Support", "DoubaoWork")


def sid(uid, conversation):
    return hashlib.sha256(json.dumps([uid, conversation], separators=(",", ":")).encode()).hexdigest()


def db_dir(profile, app):
    return APP + (profile, "IndexedDB", f"chrome_doubaowork-{app}_0.indexeddb.leveldb")


class DoubaoWorkTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.install_home("doubaowork")
        # 晚于“现在 + 5 分钟”的会话时间会被当成坏值：时钟固定在样本的“今天”，不受测试机时钟影响
        now = datetime(2026, 12, 15, 12, 0).astimezone().timestamp()   # 与 fixed_ranges 同一时刻（时区已固定）
        clock = mock.patch.object(doubaowork.time, "time", return_value=now)
        clock.start()
        self.addCleanup(clock.stop)

    def scan(self, cache=None):
        return doubaowork.scan(self.book, self.ranges, cache_dir=cache or self.cache)

    def test_fixture_totals(self):
        result = self.scan()
        counts = {key: value["sessions"] for key, value in result["ranges"].items()}
        self.assertEqual(counts, {"today": 1, "yesterday": 1, "week": 2, "last_week": 3, "month": 7,
                                  "year": 8, "all": 8})
        self.assertEqual(result["source"], "doubaowork-local-cache")
        self.assertEqual(result["updated"], 1797300000)   # launcher 里 s1 的更新时间 2026-12-15 10:00
        self.assertEqual(result["ranges"]["today"]["session_ids"], [sid(UID_A, "s3")])
        self.assertEqual(result["days"]["2026-12-12"], {"sessions": [sid(UID_B, "s9")], "_updated": 0, "_accounting_version": 1})
        self.assertEqual(sorted(result["days"]), ["2026-11-20", "2026-12-01", "2026-12-03", "2026-12-08",
                                                  "2026-12-10", "2026-12-12", "2026-12-14", "2026-12-15"])

    def test_counts_latest_version_and_skips_everything_else(self):
        ids = set(self.scan()["ranges"]["all"]["session_ids"])
        counted = {sid(UID_A, name) for name in ("s1", "s2", "s3", "s4", "s5", "s7")} | \
            {sid(UID_B, name) for name in ("s9", "s12")}
        self.assertEqual(ids, counted)
        # 旧版本独有的、被删的、旧表 / 旧日志里的、非 Agent、没日期、未登录、坏库、别的应用：都不算
        for name in ("s-dropped", "s-gone", "s-obsolete", "s-oldlog", "s-chat", "s-plain", "s-nodate",
                     "s-baddate", "s-2024", "s-map", "s8", "s11", "s-background"):
            self.assertNotIn(sid(UID_A, name), ids, name)
        self.assertNotIn(sid("UnLoggedUser", "s6"), ids)

    def test_broken_database_keeps_last_good_rows(self):
        cold = self.scan()
        log = self.path(*db_dir("Default", "chat"), "000007.log")
        with open(log, "r+b") as handle:
            handle.seek(30)
            byte = handle.read(1)
            handle.seek(30)
            handle.write(bytes([byte[0] ^ 0xFF]))
        # 有上次的缓存：沿用；没有缓存：这个库的会话不算，其他库照常
        self.assertEqual(self.scan()["ranges"], cold["ranges"])
        fresh = self.scan(cache=os.path.join(self.work, "fresh-cache"))
        self.assertEqual({k: v["sessions"] for k, v in fresh["ranges"].items()}["all"], 4)   # s1、s7、s9、s12

    def test_cache_reused_and_refreshed_on_change(self):
        cold = self.scan()
        self.assertEqual(self.scan(), cold)
        target = self.path(*db_dir("Profile 2", "chat"), "000006.log")
        value = doubaowork_record(UID_B, "s13", 1797292800)   # 2026-12-15 08:00
        batch = struct.pack("<QI", 50, 1) + b"\x01" + varint(len(KEY)) + KEY + varint(len(value)) + value
        with open(target, "ab") as handle:
            handle.write(log_record(batch))
        warm = self.scan()
        self.assertEqual(warm["ranges"]["today"]["sessions"], 2)
        self.assertIn(sid(UID_B, "s13"), warm["ranges"]["today"]["session_ids"])
        # 同一个键的新版本覆盖了 s9、s12 那一版
        self.assertNotIn(sid(UID_B, "s9"), warm["ranges"]["all"]["session_ids"])

    def test_env_can_point_at_one_database(self):
        os.environ["TOKEI_DOUBAOWORK_DIR"] = self.path(*db_dir("Profile 2", "chat"))
        shutil.rmtree(self.path(*APP, "Default"))
        result = self.scan()
        self.assertEqual(result["ranges"]["all"]["session_ids"], sorted([sid(UID_B, "s9"), sid(UID_B, "s12")]))

    def test_quota_only_when_enabled(self):
        quota = self.scan()["quota"]
        self.assertEqual([w["window_type"] for w in quota["windows"]], [1, 2])
        self.assertNotIn("secret", quota["balance"]["items"][0])
        with open(self.path(".tokei", "config.json"), "w") as handle:
            json.dump({"doubaowork_quota_enabled": "yes"}, handle)
        self.assertNotIn("quota", self.scan())

    def test_no_data_gives_empty_ranges(self):
        shutil.rmtree(self.path(*APP))
        result = self.scan()
        self.assertEqual(result["ranges"]["all"], {"sessions": 0, "session_ids": []})
        self.assertNotIn("updated", result)
        self.assertEqual(result["days"], {})


class DecoderTests(CollectorTestCase):
    def test_crc32c_known_vector(self):
        crc = 0xE3069283   # CRC32C("123456789")
        self.assertEqual(doubaowork.masked_crc(b"123456789"), (((crc >> 15) | (crc << 17)) + 0xA282EAD8) & 0xFFFFFFFF)

    def test_snappy_copy_forms(self):
        # 字面量 "ab" + 1 字节偏移回拷（重叠）、2 字节偏移、4 字节偏移
        self.assertEqual(doubaowork.snappy_decompress(b"\x08\x04ab\x09\x02"), b"ab" * 4)
        self.assertEqual(doubaowork.snappy_decompress(b"\x06\x04ab\x0e\x02\x00"), b"ababab")
        self.assertEqual(doubaowork.snappy_decompress(b"\x06\x04ab\x0f\x02\x00\x00\x00"), b"ababab")
        for bad in (b"\x05\x00a", b"\x04\x0e\x02\x00", b"\x02\x08abc"):
            with self.assertRaises(ValueError):
                doubaowork.snappy_decompress(bad)

    def test_v8_references_and_sparse_arrays(self):
        envelope = b"\x00\xff\x13\xff\x0f"
        shared = doubaowork.decode_value(envelope + b"A\x02o\"\x01kU\x01{\x01^\x01$\x00\x02")
        self.assertIs(shared[0], shared[1])
        self.assertEqual(doubaowork.decode_value(envelope + b"a\x03U\x01\"\x01x@\x01\x03"), [None, "x", None])
        with self.assertRaises(ValueError):
            doubaowork.decode_value(envelope + b";\x00:\x00")


# ---------------------------------------------------------------- 测试里追加记录用的小编码器

KEY = b"\x00\x01\x01\x01\x01list"


def varint(number):
    out = bytearray()
    while number > 0x7F:
        out.append((number & 0x7F) | 0x80)
        number >>= 7
    out.append(number)
    return bytes(out)


def doubaowork_record(uid, conversation, created):
    def text(value):
        raw = value.encode("latin-1")
        return b'"' + varint(len(raw)) + raw

    row = (b"o" + text("conversation_id") + text(conversation) + text("conversation_type") + b"I\x06"
           + text("create_time") + text(str(created)) + text("extra") + text('{"agent_mode_last_used":"1"}')
           + b"{\x04")
    root = (b"o" + text("uid") + text(uid) + text("data") + b"o" + text("conversations") + b"A\x01" + row
            + b"$\x00\x01{\x01{\x02")
    return b"\x01\xff\x13\xff\x0f" + root


def log_record(payload):
    return struct.pack("<IHB", doubaowork.masked_crc(b"\x01", payload), len(payload), 1) + payload
