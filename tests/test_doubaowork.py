"""豆包 Work 用量（新采集器 collector/tools/doubaowork.py）：Chromium IndexedDB 的二进制解析与会话扫描。

只用合成的 Chromium 样本，不含真实账号 ID、提示词和缓存。"""
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from datetime import date, datetime, timedelta
from pathlib import Path
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)) + "/collector")
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from collector import sync
from collector.core import ledger as ledger_module
from collector.core.ledger import Ledger
from collector.tools import doubaowork
from rewrite_support import CollectorTestCase

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def today_start():
    """固定“今天”是 2026-12-15（与 rewrite_support.fixed_ranges 同一天），取本地零点。"""
    return datetime(2026, 12, 15).astimezone().timestamp()


def fixed_now():
    return datetime(2026, 12, 15, 12, 0).astimezone().timestamp()


def vint(number):
    result = bytearray()
    while number > 127:
        result.append((number & 127) | 128)
        number >>= 7
    result.append(number)
    return bytes(result)


def sized(data):
    return vint(len(data)) + data


def v8(value):
    if value is None:
        return b"0"
    if isinstance(value, bool):
        return b"T" if value else b"F"
    if isinstance(value, str):
        return b"S" + sized(value.encode("utf-8"))
    if isinstance(value, int):
        return b"U" + vint(value)
    if isinstance(value, float):
        return b"N" + struct.pack("<d", value)
    if isinstance(value, list):
        return b"A" + vint(len(value)) + b"".join(v8(v) for v in value) + b"$\0" + vint(len(value))
    if isinstance(value, dict):
        return b"o" + b"".join(v8(k) + v8(v) for k, v in value.items()) + b"{" + vint(len(value))
    raise TypeError(type(value))


def blink(value):
    return b"\xff\x15\xfe" + b"\0" * 12 + b"\xff\x0f" + v8(value)


def snappy_literal(data):
    n = len(data) - 1
    if n < 60:
        tag = bytes([n << 2])
    else:
        width = (n.bit_length() + 7) // 8
        tag = bytes([(59 + width) << 2]) + n.to_bytes(width, "little")
    return vint(len(data)) + tag + data


def stored(value, compressed=False):
    payload = blink(value)
    return b"\x01" + (b"\xff\x11\x02" + snappy_literal(payload) if compressed else payload)


def log(records):
    data = bytearray()
    for record in records:
        first = True
        while first or record:
            left = 32768 - len(data) % 32768
            if left < 7:
                data.extend(b"\0" * left)
                left = 32768
            chunk, record = record[:left - 7], record[left - 7:]
            kind = (1 if first else 4) if not record else (2 if first else 3)
            data.extend(struct.pack("<IHB", doubaowork.masked_crc(bytes([kind]), chunk), len(chunk), kind))
            data.extend(chunk)
            first = False
    return bytes(data)


def batch(rows, sequence=100):
    data = struct.pack("<QI", sequence, len(rows))
    for key, value in rows:
        data += bytes([int(value is not None)]) + sized(key)
        if value is not None:
            data += sized(value)
    return data


def block(entries):
    data, previous = bytearray(), b""
    for key, value in entries:
        shared = 0
        while shared < min(len(previous), len(key)) and previous[shared] == key[shared]:
            shared += 1
        data.extend(vint(shared) + vint(len(key) - shared) + vint(len(value)) + key[shared:] + value)
        previous = key
    return bytes(data) + struct.pack("<II", 0, 1)


def table(rows, compressed=True):
    entries = [(key + struct.pack("<Q", (seq << 8) | int(value is not None)), value or b"")
               for key, seq, value in rows]
    data = block(entries)
    if compressed:
        data = snappy_literal(data)
    compression = bytes([int(compressed)])
    payload = data + compression + struct.pack("<I", doubaowork.masked_crc(data, compression))
    index = block([(entries[-1][0], vint(0) + vint(len(data)))])
    index_offset = len(payload)
    payload += index + b"\0" + struct.pack("<I", doubaowork.masked_crc(index, b"\0"))
    handles = b"\0\0" + vint(index_offset) + vint(len(index))
    return payload + handles.ljust(40, b"\0") + struct.pack("<Q", 0xDB4775248B80FB57)


KEY = b"\x00\x04\x02\x01\x01\x01\x00c"  # db=4, store=2, data index=1
BLOB_KEY = KEY[:3] + b"\x03" + KEY[4:]


def conversation(identity="task-a", created=None, updated=None, agent=True):
    created = created if created is not None else today_start()
    return {
        "conversation_id": identity, "conversation_type": 3 if agent else 1,
        "create_time": str(int(created)), "update_time": str(int(updated if updated is not None else created)),
        "extra": json.dumps({"agent_mode_last_used": "1", "model_item_key": "9"} if agent else {}),
        "name": "private-title-never-persist", "message": "private-prompt-never-persist",
    }


def cached(rows, uid="synthetic-account-a"):
    return {"uid": uid, "schema": "synthetic-cache-schema", "data": {"conversations": rows, "hasMore": False}}


def database(root, rows, tables=(), obsolete=(), tail=b""):
    root.mkdir(parents=True, exist_ok=True)
    edit = b"\x01" + sized(b"idb_cmp1") + b"\x02" + vint(7) + b"\x03" + vint(8) + b"\x04" + vint(100)
    for number, content in tables:
        (root / f"{number:06d}.ldb").write_bytes(content)
        edit += b"\x07" + vint(0) + vint(number) + vint(len(content)) + sized(KEY) + sized(KEY)
    for number, content in obsolete:
        (root / f"{number:06d}.ldb").write_bytes(content)
        edit += b"\x07" + vint(0) + vint(number) + vint(len(content)) + sized(KEY) + sized(KEY)
        edit += b"\x06" + vint(0) + vint(number)
    (root / "CURRENT").write_text("MANIFEST-000001\n")
    (root / "MANIFEST-000001").write_bytes(log([edit]))
    (root / "000007.log").write_bytes(log([batch(rows)]) + tail)


class DoubaoCase(CollectorTestCase):
    """固定时钟在样本的“今天”中午：晚于“现在 + 5 分钟”的会话时间会被当成坏值。"""

    def setUp(self):
        super().setUp()
        clock = mock.patch.object(doubaowork.time, "time", return_value=fixed_now())
        clock.start()
        self.addCleanup(clock.stop)


class DoubaoBinaryTests(DoubaoCase):
    def test_crc_uses_castagnoli_known_vector(self):
        expected = (((0xE3069283 >> 15) | (0xE3069283 << 17)) + 0xA282EAD8) & 0xFFFFFFFF
        self.assertEqual(doubaowork.masked_crc(b"123456789"), expected)

    def test_snappy_overlapping_copy_and_all_copy_widths(self):
        self.assertEqual(doubaowork.snappy_decompress(b"\x0c\x08abc\x22\x03\x00"), b"abc" * 4)
        self.assertEqual(doubaowork.snappy_decompress(b"\x08\x00a\x0d\x01"), b"a" * 8)
        self.assertEqual(doubaowork.snappy_decompress(b"\x05\x00a\x0f\x01\x00\x00\x00"), b"a" * 5)
        for invalid in (b"\x05\x00a", b"\x05\x12\x00\x00", vint(doubaowork.MAX_VALUE + 1)):
            with self.assertRaises(ValueError):
                doubaowork.snappy_decompress(invalid)

    def test_wal_fragmentation_checksums_and_incomplete_tail(self):
        payload = b"x" * 70000
        encoded = log([payload, b"end"])
        self.assertEqual(list(doubaowork.log_records(encoded)), [payload, b"end"])
        self.assertEqual(list(doubaowork.log_records(encoded[:-2])), [payload])
        broken = bytearray(encoded); broken[12] ^= 1
        with self.assertRaises(ValueError):
            list(doubaowork.log_records(bytes(broken)))
        with self.assertRaises(ValueError):
            doubaowork.batch_records(batch([(KEY, b"a")]) + b"bad")

    def test_sst_prefix_compression_tombstones_and_checksums(self):
        rows = [(KEY, 9, b"old"), (KEY, 10, None), (KEY + b"next", 11, b"new")]
        for compressed in (True, False):
            data = table(rows, compressed)
            self.assertEqual(list(doubaowork.table_records(data)),
                             [(k, seq, int(v is not None), v or b"") for k, seq, v in rows])
            broken = bytearray(data); broken[8] ^= 1
            with self.assertRaises(ValueError):
                list(doubaowork.table_records(bytes(broken)))

    def test_v8_plain_compressed_unicode_sparse_arrays_and_references(self):
        value = cached([conversation()]); value["中文"] = "豆包😀"
        for compressed in (True, False):
            self.assertEqual(doubaowork.decode_value(stored(value, compressed)), value)
        # Root array gets ID 0; child object ID 1 can be referenced again.
        encoded = b"A\x02oS\x01xU\x01{\x01^\x01$\x00\x02"
        header = b"\0\xff\x15\xfe" + b"\0" * 12 + b"\xff\x0f"
        array = doubaowork.decode_value(header + encoded)
        self.assertIs(array[0], array[1])
        sparse = doubaowork.decode_value(header + b"a\x03U\x01S\x01x@\x01\x03")
        self.assertEqual(sparse, [None, "x", None])
        text = "豆包".encode("utf-16-le")
        self.assertEqual(doubaowork.decode_value(header + b"c" + sized(text)), "豆包")
        with self.assertRaises(ValueError):
            doubaowork.decode_value(header + b"^\x02")
        with self.assertRaises(ValueError):
            doubaowork.decode_value(header + b"B\x01\x00")

    def test_manifest_ignores_obsolete_tables_and_honors_current_deletion(self):
        root = Path(self.work) / "db"
        old = table([(KEY, 1, stored(cached([conversation("deleted")])))])
        live = table([(KEY, 2, stored(cached([conversation("current")])))])
        database(root, [(KEY, None)], tables=[(3, live)], obsolete=[(2, old)])
        files, _, _ = doubaowork.db_plan(str(root))
        self.assertEqual({Path(f).name for f in files}, {"000003.ldb", "000007.log"})
        self.assertEqual(doubaowork.read_database(str(root), files, set()), [])
        # Even a higher sequence in an unreferenced file must be ignored.
        (root / "000099.ldb").write_bytes(table([(KEY, 999, stored(cached([conversation()])))]))
        self.assertEqual(doubaowork.read_database(str(root), doubaowork.db_plan(str(root))[0], set()), [])

    def test_manifest_parse_result_is_cached_by_signature(self):
        root = Path(self.work) / "db"
        live = table([(KEY, 2, stored(cached([conversation("current")])))])
        database(root, [(KEY, None)], tables=[(3, live)])
        parse = doubaowork.parse_manifest
        with mock.patch.object(doubaowork, "parse_manifest", side_effect=parse) as parser:
            first = doubaowork.db_plan(str(root))
            self.assertEqual(parser.call_count, 1)
            self.assertEqual(doubaowork.db_plan(str(root), first[2])[:2], first[:2])
            self.assertEqual(parser.call_count, 1, "manifest 没变：带着上次的记忆不重新解析")
            # 经由扫描落盘，下一轮（新进程、从磁盘读缓存）也不重新解析
            with mock.patch.dict(os.environ, {"TOKEI_DOUBAOWORK_DIR": str(root)}):
                doubaowork.scan(self.book, self.ranges, cache_dir=self.cache)
                self.assertEqual(parser.call_count, 2)
                doubaowork.scan(self.book, self.ranges, cache_dir=self.cache)
                self.assertEqual(parser.call_count, 2, "缓存落盘后新一轮也不重新解析")
                manifest = next(root.glob("MANIFEST-*"))
                os.utime(manifest, ns=(1, manifest.stat().st_mtime_ns + 7))   # 内容不变但改了修改时间
                doubaowork.scan(self.book, self.ranges, cache_dir=self.cache)
                self.assertEqual(parser.call_count, 3, "manifest 签名变了：重新解析")
        # 缓存只省解析；.log 文件集合每轮照旧现查
        files = doubaowork.db_plan(str(root))[0]
        self.assertEqual({Path(f).name for f in files}, {"000003.ldb", "000007.log"})

    def test_external_serialized_blob_requires_live_reference_and_exact_size(self):
        root = Path(self.work) / "chat.indexeddb.leveldb"
        payload = blink(cached([conversation()]))
        number = 0x123
        blob = Path(str(root)[:-8] + ".blob") / "4" / "01" / "123"
        blob.parent.mkdir(parents=True); blob.write_bytes(payload)
        wrapper = b"\x01\xff\x11\x01" + vint(len(payload)) + b"\0"
        reference = b"\0" + vint(number) + b"\0" + vint(len(payload))
        database(root, [(KEY, wrapper), (BLOB_KEY, reference)])
        files, _, _ = doubaowork.db_plan(str(root))
        self.assertEqual(len(doubaowork.read_database(str(root), files, set())), 1)
        database(root, [(KEY, wrapper), (BLOB_KEY, None)])
        self.assertEqual(doubaowork.read_database(str(root), doubaowork.db_plan(str(root))[0], set()), [])

    def test_current_cannot_traverse_out_of_database(self):
        root = Path(self.work) / "db"
        root.mkdir()
        (root / "CURRENT").write_text("../MANIFEST-000001")
        with self.assertRaises(ValueError):
            doubaowork.db_plan(str(root))


class DoubaoScannerTests(DoubaoCase):
    def setUp(self):
        super().setUp()
        self.root = Path(self.work) / "source"
        patcher = mock.patch.dict(os.environ, {"TOKEI_DOUBAOWORK_DIR": str(self.root)})
        patcher.start()
        self.addCleanup(patcher.stop)
        self.ledger_path = os.path.join(self.work, "ledger.json")
        self.addCleanup(ledger_module.deactivate)

    def scan(self):
        return doubaowork.scan(self.book, self.ranges, cache_dir=self.cache)

    def test_only_new_agent_conversations_count_not_chat_messages_or_update_date(self):
        yesterday = datetime(2026, 12, 14).astimezone()
        rows = [conversation(created=yesterday.timestamp(), updated=fixed_now()), conversation("ordinary", agent=False)]
        database(self.root, [(KEY, stored(cached(rows), compressed=True)),
                             (KEY + b"copy", stored(cached(rows)))])
        result = self.scan()
        self.assertEqual(result["ranges"]["today"]["sessions"], 0)
        self.assertEqual(result["ranges"]["yesterday"]["sessions"], 1)
        self.assertEqual(result["ranges"]["all"]["sessions"], 1)
        self.assertEqual(result["updated"], int(fixed_now()))
        self.assertEqual(set(result["ranges"]["all"]), {"sessions", "session_ids"})
        self.assertRegex(result["ranges"]["all"]["session_ids"][0], r"^[a-f0-9]{64}$")
        serialized = json.dumps(result) + Path(self.cache, "doubaowork.json").read_text()
        for private in ("private-title-never-persist", "private-prompt-never-persist", "synthetic-account-a", "task-a", "model_item_key"):
            self.assertNotIn(private, serialized)

    def test_distinct_accounts_count_once_each_and_warm_scan_does_not_reparse(self):
        database(self.root, [(KEY, stored(cached([conversation()]))),
                             (KEY + b"other", stored(cached([conversation()], uid="synthetic-account-b")))])
        first = self.scan()
        self.assertEqual(first["ranges"]["today"]["sessions"], 2)
        with mock.patch.object(doubaowork, "read_database", side_effect=AssertionError("warm parse")):
            self.assertEqual(self.scan(), first)
        self.assertEqual(sync.safe_payload({"doubaowork": first})["doubaowork"], first)

    def run_with_ledger(self):
        book = Ledger(self.ledger_path, today=date(2026, 12, 15)).open()
        ledger_module.activate(book)
        try:
            result = self.scan()
        finally:
            ledger_module.deactivate()
        self.assertIsNone(book.flush())
        return result

    def test_cache_cleanup_and_collector_restart_keep_deduplicated_history(self):
        database(self.root, [(KEY, stored(cached([conversation()])))])
        first = self.run_with_ledger()
        self.assertEqual(first["ranges"]["all"]["sessions"], 1)
        shutil.rmtree(self.root)
        # 重启：新的账本对象从磁盘读；豆包的目录和扫描缓存都没了，历史靠账本保住
        again = self.run_with_ledger()
        self.assertEqual(again["ranges"], first["ranges"])
        self.assertEqual(again["updated"], first["updated"])
        self.assertEqual(again["days"], {})   # days 只含本轮读到的实时数据
        with open(os.path.join(self.cache, "doubaowork.json"), encoding="utf-8") as handle:
            self.assertFalse(json.load(handle)["files"])
        # Recreated profile/WAL with the same cloud conversation is still one.
        database(self.root, [(KEY, stored(cached([conversation()])))])
        self.assertEqual(self.run_with_ledger()["ranges"]["all"]["sessions"], 1)
        ledger_text = Path(self.ledger_path).read_text()
        self.assertNotIn("synthetic-account", ledger_text)
        self.assertNotIn("private-prompt", ledger_text)
        day = json.loads(ledger_text)["tools"]["doubaowork"].popitem()[1]
        self.assertEqual(ledger_module.token_sum(day, "doubaowork"), 0)

    def test_new_session_same_day_increases_history_and_bad_rotation_keeps_last_good(self):
        database(self.root, [(KEY, stored(cached([conversation()])))])
        self.assertEqual(self.scan()["ranges"]["today"]["sessions"], 1)
        database(self.root, [(KEY, stored(cached([conversation(), conversation("task-b")])))])
        second = self.scan()
        self.assertEqual(second["ranges"]["today"]["sessions"], 2)
        (self.root / "MANIFEST-000001").write_bytes(b"corrupt manifest")
        self.assertEqual(self.scan(), second)

    def test_missing_invalid_and_future_timestamps_are_never_assigned_mtime(self):
        rows = []
        for i, timestamp in enumerate((None, "not-a-date", True, "nan", "1", str(int(fixed_now()) + 3600))):
            row = conversation(str(i)); row["create_time"] = timestamp; rows.append(row)
        database(self.root, [(KEY, stored(cached(rows)))])
        result = self.scan()
        self.assertEqual(result["ranges"]["all"]["sessions"], 0)
        self.assertNotIn("updated", result)

    def test_profile_discovery_and_duplicate_chat_launcher_caches(self):
        chat = self.root / "Default" / "IndexedDB" / "chrome_doubaowork-chat_0.indexeddb.leveldb"
        launcher = self.root / "Profile 1" / "IndexedDB" / "chrome_doubaowork-launcher_0.indexeddb.leveldb"
        for root in (chat, launcher):
            database(root, [(KEY, stored(cached([conversation()])))])
        self.assertEqual(len(doubaowork.databases()), 2)
        self.assertEqual(self.scan()["ranges"]["today"]["sessions"], 1)

    def test_missing_blob_in_another_store_does_not_hide_valid_conversations(self):
        other = KEY[:2] + b"\x03" + KEY[3:]
        reference_key = other[:3] + b"\x03" + other[4:]
        payload = blink(cached([conversation("task-b")]))
        wrapper = b"\x01\xff\x11\x01" + vint(len(payload)) + b"\0"
        reference = b"\0" + vint(0x123) + b"\0" + vint(len(payload))
        database(self.root, [(KEY, stored(cached([conversation()]))),
                             (other, wrapper), (reference_key, reference)])
        self.assertEqual(self.scan()["ranges"]["all"]["sessions"], 1)
        # The missing file can arrive after its WAL entry, without a DB change.
        blob = Path(str(self.root) + ".blob") / "4" / "01" / "123"
        blob.parent.mkdir(parents=True); blob.write_bytes(payload)
        self.assertEqual(self.scan()["ranges"]["all"]["sessions"], 2)
        with mock.patch.object(doubaowork, "read_database", side_effect=AssertionError("warm parse")):
            self.assertEqual(self.scan()["ranges"]["all"]["sessions"], 2)

    def test_shipping_json_entry_point_in_isolated_home(self):
        database(self.root, [(KEY, stored(cached([conversation()])))])
        env = {key: value for key, value in os.environ.items()
               if not key.startswith(("TOKEI_", "CODEX_", "CLAUDE_", "GROK_"))}
        env.update(HOME=self.work, USERPROFILE=self.work,
                   APPDATA=str(Path(self.work) / "Roaming"),
                   LOCALAPPDATA=str(Path(self.work) / "Local"),
                   TOKEI_AUTO_PRICING="0", TOKEI_DOUBAOWORK_DIR=str(self.root),
                   TZ="Asia/Shanghai")
        env.pop("TOKEI_HOME", None)
        for _ in range(2):
            result = subprocess.run([sys.executable, "-m", "collector", "--json", "--local-only", "--no-sync-snapshot"],
                                    env=dict(env, PYTHONPATH=REPO), cwd=REPO, capture_output=True, timeout=60, check=True)
            payload = json.loads(result.stdout)
            # 会话建在固定的 2026-12-15，真实时钟下已经过去：只看总数，今天那一档要看有没有被当成坏值丢掉
            self.assertEqual(payload["doubaowork"]["ranges"]["all"]["sessions"], 1)
            self.assertNotIn("doubaowork", payload.get("_errors", {}))
            self.assertEqual(set(payload["doubaowork"]["ranges"]["all"]), {"sessions", "session_ids"})


if __name__ == "__main__":
    unittest.main()
