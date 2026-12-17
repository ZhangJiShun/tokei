"""豆包 Work 用量（collector/tools/doubaowork.py）：Chromium IndexedDB 的二进制解析与会话扫描。

样本全部是合成的 Chromium 数据，不含真实账号 ID、提示词或缓存内容。"""
import datetime as dt
import json
import os
import pathlib
import shutil
import struct
import subprocess
import sys
import unittest
import unittest.mock as mock

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
sys.path.insert(0, HERE + "/collector")
sys.path.insert(0, REPO)

from collector import sync
from collector.core import ledger as ledger_module
from collector.core.ledger import Ledger
from collector.tools import doubaowork
from rewrite_support import CollectorTestCase

SAMPLE_DAY = dt.datetime(2026, 12, 15)
PRIVATE_MARKERS = ("private-title-never-persist", "private-prompt-never-persist")


def day_start():
    """样本的“今天”固定是 2026-12-15（与 rewrite_support.fixed_ranges 相同），取本地零点。"""
    return SAMPLE_DAY.astimezone().timestamp()


def noon():
    return SAMPLE_DAY.replace(hour=12).astimezone().timestamp()


# ---------- 二进制样本构造 ----------
def varint(number):
    out = bytearray()
    while number >= 128:
        out.append(number % 128 + 128)
        number //= 128
    out.append(number)
    return bytes(out)


def with_len(data):
    return varint(len(data)) + data


def v8_encode(value):
    kind = type(value)
    if kind is type(None):
        return b"\x30"
    if kind is bool:
        return b"TF"[0 if value else 1:][:1]
    if kind is str:
        return b"S" + with_len(value.encode("utf-8"))
    if kind is int:
        return b"U" + varint(value)
    if kind is float:
        return b"N" + struct.pack("<d", float(value))
    if kind is list:
        items = b"".join(map(v8_encode, value))
        return b"A" + varint(len(value)) + items + b"$\0" + varint(len(value))
    if kind is dict:
        pairs = b"".join(v8_encode(k) + v8_encode(v) for k, v in value.items())
        return b"o" + pairs + b"{" + varint(len(value))
    raise TypeError(kind)


def blink_wrap(value):
    return b"\xff\x15\xfe" + bytes(12) + b"\xff\x0f" + v8_encode(value)


def snappy_raw(data):
    last = len(data) - 1
    if last < 60:
        tag = bytes([last << 2])
    else:
        width = (last.bit_length() + 7) // 8
        tag = bytes([(59 + width) << 2]) + last.to_bytes(width, "little")
    return varint(len(data)) + tag + data


def stored(value, squeeze=False):
    body = blink_wrap(value)
    if squeeze:
        body = b"\xff\x11\x02" + snappy_raw(body)
    return b"\x01" + body


def wal_bytes(records):
    out = bytearray()
    for record in list(records):
        begin = True
        while begin or record:
            room = 32768 - len(out) % 32768
            if room < 7:
                out += bytes(room)
                room = 32768
            piece, record = record[:room - 7], record[room - 7:]
            if begin:
                kind = 2 if record else 1
            else:
                kind = 3 if record else 4
            crc = doubaowork.masked_crc(bytes([kind]), piece)
            out += struct.pack("<IHB", crc, len(piece), kind) + piece
            begin = False
    return bytes(out)


def write_batch(rows, sequence=100):
    out = struct.pack("<QI", sequence, len(rows))
    for key, value in list(rows):
        live = value is not None
        out += bytes([int(live)]) + with_len(key)
        if live:
            out += with_len(value)
    return out


def sst_block(entries):
    out, last = bytearray(), b""
    for key, value in tuple(entries):
        common = 0
        limit = min(len(last), len(key))
        while common < limit and last[common] == key[common]:
            common += 1
        out += varint(common) + varint(len(key) - common) + varint(len(value))
        out += key[common:] + value
        last = key
    return bytes(out) + struct.pack("<II", 0, 1)


def sst_file(rows, squeeze=True):
    entries = []
    for key, seq, value in rows:
        tag = (seq << 8) | int(value is not None)
        entries.append((key + struct.pack("<Q", tag), value or b""))
    block = sst_block(entries)
    if squeeze:
        block = snappy_raw(block)
    flag = bytes([int(squeeze)])
    body = block + flag + struct.pack("<I", doubaowork.masked_crc(block, flag))
    index = sst_block([(entries[-1][0], varint(0) + varint(len(block)))])
    index_at = len(body)
    body += index + b"\0" + struct.pack("<I", doubaowork.masked_crc(index, b"\0"))
    footer = (b"\0\0" + varint(index_at) + varint(len(index))).ljust(40, b"\0")
    return body + footer + struct.pack("<Q", 0xDB4775248B80FB57)


DATA_KEY = b"\x00\x04\x02\x01\x01\x01\x00c"  # 库 4、对象库 2、数据索引 1
BLOB_KEY = DATA_KEY[:3] + b"\x03" + DATA_KEY[4:]


def make_conversation(ident="task-a", created=None, updated=None, agent=True):
    born = day_start() if created is None else created
    touched = born if updated is None else updated
    extra = {"agent_mode_last_used": "1", "model_item_key": "9"} if agent else {}
    return {"conversation_id": ident, "conversation_type": 3 if agent else 1,
            "create_time": str(int(born)), "update_time": str(int(touched)),
            "extra": json.dumps(extra),
            "name": PRIVATE_MARKERS[0], "message": PRIVATE_MARKERS[1]}


def cache_blob(rows, uid="synthetic-account-a"):
    return {"uid": uid, "schema": "synthetic-cache-schema",
            "data": {"conversations": rows, "hasMore": False}}


def make_database(root, rows, tables=(), obsolete=(), tail=b""):
    pathlib.Path(root).mkdir(parents=True, exist_ok=True)
    manifest = (b"\x01" + with_len(b"idb_cmp1") + b"\x02" + varint(7) + b"\x03" + varint(8)
                + b"\x04" + varint(100))

    def register(number, content):
        (root / ("%06d.ldb" % number)).write_bytes(content)
        return (b"\x07" + varint(0) + varint(number) + varint(len(content))
                + with_len(DATA_KEY) + with_len(DATA_KEY))

    for number, content in list(tables):
        manifest += register(number, content)
    for number, content in list(obsolete):
        manifest += register(number, content) + b"\x06" + varint(0) + varint(number)
    (root / "CURRENT").write_text("MANIFEST-000001" + chr(10))
    (root / "MANIFEST-000001").write_bytes(wal_bytes([manifest]))
    (root / "000007.log").write_bytes(wal_bytes([write_batch(rows)]) + tail)


class DoubaoCase(CollectorTestCase):
    """时钟固定在样本“今天”的中午：晚于“现在 + 5 分钟”的会话时间会被当成坏值。"""

    def rejects(self):
        return self.assertRaises(ValueError)

    def setUp(self) -> None:
        super().setUp()
        patch = mock.patch.object(doubaowork.time, "time", return_value=noon())
        patch.start()
        self.addCleanup(patch.stop)


class DoubaoBinaryTests(DoubaoCase):
    def test_masked_crc_matches_the_castagnoli_reference_value(self):
        rotated = ((0xE3069283 >> 15) | (0xE3069283 << 17)) + 0xA282EAD8
        self.assertEqual(rotated & 0xFFFFFFFF, doubaowork.masked_crc(b"123456789"))

    def test_snappy_copies_overlap_and_cover_every_offset_width(self):
        decode = doubaowork.snappy_decompress
        self.assertEqual(b"abc" * 4, decode(b"\x0c\x08abc\x22\x03\x00"))
        self.assertEqual(b"a" * 8, decode(b"\x08\x00a\x0d\x01"))
        self.assertEqual(b"a" * 5, decode(b"\x05\x00a\x0f\x01\x00\x00\x00"))
        for broken in (b"\x05\x00a", b"\x05\x12\x00\x00", varint(doubaowork.MAX_VALUE + 1)):
            with self.rejects():
                decode(broken)

    def test_wal_fragments_checksums_and_a_cut_off_tail(self):
        big = b"x" * 70000
        encoded = wal_bytes([big, b"end"])
        self.assertEqual([big, b"end"], list(doubaowork.log_records(encoded)))
        self.assertEqual([big], list(doubaowork.log_records(encoded[:-2])))
        damaged = bytearray(encoded)
        damaged[12] ^= 1
        with self.rejects():
            list(doubaowork.log_records(bytes(damaged)))
        with self.rejects():
            doubaowork.batch_records(write_batch([(DATA_KEY, b"a")]) + b"bad")

    def test_sst_shared_prefixes_tombstones_and_checksum_failure(self):
        rows = [(DATA_KEY, 9, b"old"), (DATA_KEY, 10, None), (DATA_KEY + b"next", 11, b"new")]
        expected = [(k, seq, int(v is not None), v or b"") for k, seq, v in rows]
        for squeezed in (True, False):
            blob = sst_file(rows, squeezed)
            self.assertEqual(expected, list(doubaowork.table_records(blob)))
            damaged = bytearray(blob)
            damaged[8] ^= 1
            with self.rejects():
                list(doubaowork.table_records(bytes(damaged)))

    def test_v8_values_plain_or_compressed_with_unicode_sparse_and_backrefs(self):
        value = cache_blob([make_conversation()])
        value["中文"] = "豆包😀"
        for squeezed in (True, False):
            self.assertEqual(value, doubaowork.decode_value(stored(value, squeezed)))
        # 根数组 ID 为 0，子对象 ID 为 1，之后可以被再次引用
        prefix = b"\0\xff\x15\xfe" + bytes(12) + b"\xff\x0f"
        pair = doubaowork.decode_value(prefix + b"A\x02oS\x01xU\x01{\x01^\x01$\x00\x02")
        self.assertIs(pair[0], pair[1])
        self.assertEqual([None, "x", None],
                         doubaowork.decode_value(prefix + b"a\x03U\x01S\x01x@\x01\x03"))
        utf16 = "豆包".encode("utf-16-le")
        self.assertEqual("豆包", doubaowork.decode_value(prefix + b"c" + with_len(utf16)))
        for bad in (b"^\x02", b"B\x01\x00"):
            with self.rejects():
                doubaowork.decode_value(prefix + bad)

    def test_superseded_tables_are_skipped_and_current_deletions_win(self):
        root = pathlib.Path(self.work) / "db"
        gone = sst_file([(DATA_KEY, 1, stored(cache_blob([make_conversation("deleted")])))])
        alive = sst_file([(DATA_KEY, 2, stored(cache_blob([make_conversation("current")])))])
        make_database(root, [(DATA_KEY, None)], tables=[(3, alive)], obsolete=[(2, gone)])
        files, _, _ = doubaowork.db_plan(str(root))
        self.assertEqual({"000003.ldb", "000007.log"}, {pathlib.Path(f).name for f in files})
        self.assertEqual([], doubaowork.read_database(str(root), files, set()))
        # 没被 manifest 引用的文件，序号再高也不能算数
        stray = sst_file([(DATA_KEY, 999, stored(cache_blob([make_conversation()])))])
        (root / "000099.ldb").write_bytes(stray)
        planned = doubaowork.db_plan(str(root))[0]
        self.assertEqual([], doubaowork.read_database(str(root), planned, set()))

    def test_manifest_parsing_is_skipped_while_its_signature_is_unchanged(self):
        root = pathlib.Path(self.work) / "db"
        alive = sst_file([(DATA_KEY, 2, stored(cache_blob([make_conversation("current")])))])
        make_database(root, [(DATA_KEY, None)], tables=[(3, alive)])
        original = doubaowork.parse_manifest
        with mock.patch.object(doubaowork, "parse_manifest", side_effect=original) as spy:
            first = doubaowork.db_plan(str(root))
            self.assertEqual(1, spy.call_count)
            self.assertEqual(first[:2], doubaowork.db_plan(str(root), first[2])[:2])
            self.assertEqual(1, spy.call_count, "manifest 没变：带着上次的记忆就不再重新解析")
            # 扫描会把缓存落盘，下一轮（新进程从磁盘读缓存）同样不重新解析
            with mock.patch.dict(os.environ, {"TOKEI_DOUBAOWORK_DIR": str(root)}):
                doubaowork.scan(self.book, self.ranges, cache_dir=self.cache)
                self.assertEqual(2, spy.call_count)
                doubaowork.scan(self.book, self.ranges, cache_dir=self.cache)
                self.assertEqual(2, spy.call_count, "缓存落盘之后，新一轮也不再重新解析")
                manifest = next(root.glob("MANIFEST-*"))
                os.utime(manifest, ns=(1, manifest.stat().st_mtime_ns + 7))  # 内容没变，只改了修改时间
                doubaowork.scan(self.book, self.ranges, cache_dir=self.cache)
                self.assertEqual(3, spy.call_count, "manifest 签名变了就要重新解析")
        # 缓存只省掉解析；.log 文件的清单每一轮照样现查
        planned = doubaowork.db_plan(str(root))[0]
        self.assertEqual({"000003.ldb", "000007.log"}, {pathlib.Path(f).name for f in planned})

    def test_blob_backed_value_needs_a_live_reference_and_an_exact_size(self):
        root = pathlib.Path(self.work) / "chat.indexeddb.leveldb"
        body = blink_wrap(cache_blob([make_conversation()]))
        number = 0x123
        blob_file = pathlib.Path(str(root)[:-8] + ".blob") / "4" / "01" / "123"
        blob_file.parent.mkdir(parents=True)
        blob_file.write_bytes(body)
        wrapper = b"\x01\xff\x11\x01" + varint(len(body)) + b"\0"
        pointer = b"\0" + varint(number) + b"\0" + varint(len(body))
        make_database(root, [(DATA_KEY, wrapper), (BLOB_KEY, pointer)])
        files, _, _ = doubaowork.db_plan(str(root))
        self.assertEqual(1, len(doubaowork.read_database(str(root), files, set())))
        make_database(root, [(DATA_KEY, wrapper), (BLOB_KEY, None)])
        planned = doubaowork.db_plan(str(root))[0]
        self.assertEqual([], doubaowork.read_database(str(root), planned, set()))

    def test_current_file_may_not_point_outside_the_database(self):
        root = pathlib.Path(self.work) / "db"
        root.mkdir()
        (root / "CURRENT").write_text("../MANIFEST-000001")
        with self.rejects():
            doubaowork.db_plan(str(root))


class DoubaoScannerTests(DoubaoCase):
    def setUp(self) -> None:
        super().setUp()
        self.root = pathlib.Path(self.work) / "source"
        patch = mock.patch.dict(os.environ, {"TOKEI_DOUBAOWORK_DIR": str(self.root)})
        patch.start()
        self.addCleanup(patch.stop)
        self.ledger_path = os.path.join(self.work, "ledger.json")
        self.addCleanup(ledger_module.deactivate)

    def run_scan(self):
        return doubaowork.scan(self.book, self.ranges, cache_dir=self.cache)

    def scan_with_ledger(self):
        opened = Ledger(self.ledger_path, today=dt.date(2026, 12, 15)).open()
        ledger_module.activate(opened)
        try:
            result = self.run_scan()
        finally:
            ledger_module.deactivate()
        self.assertIsNone(opened.flush())
        return result

    def test_only_agent_conversations_created_in_range_count(self):
        yesterday = dt.datetime(2026, 12, 14).astimezone()
        rows = [make_conversation(created=yesterday.timestamp(), updated=noon()),
                make_conversation("ordinary", agent=False)]
        make_database(self.root, [(DATA_KEY, stored(cache_blob(rows), squeeze=True)),
                                  (DATA_KEY + b"copy", stored(cache_blob(rows)))])
        result = self.run_scan()
        ranges = result["ranges"]
        self.assertEqual((0, 1, 1), (ranges["today"]["sessions"], ranges["yesterday"]["sessions"],
                                     ranges["all"]["sessions"]))
        self.assertEqual(int(noon()), result["updated"])
        self.assertEqual({"sessions", "session_ids"}, set(ranges["all"]))
        self.assertRegex(ranges["all"]["session_ids"][0], r"^[a-f0-9]{64}$")
        text = json.dumps(result) + pathlib.Path(self.cache, "doubaowork.json").read_text()
        for secret in PRIVATE_MARKERS + ("synthetic-account-a", "task-a", "model_item_key"):
            self.assertNotIn(secret, text)

    def test_each_account_counts_once_and_a_warm_scan_skips_parsing(self):
        other = cache_blob([make_conversation()], uid="synthetic-account-b")
        make_database(self.root, [(DATA_KEY, stored(cache_blob([make_conversation()]))),
                                  (DATA_KEY + b"other", stored(other))])
        first = self.run_scan()
        self.assertEqual(2, first["ranges"]["today"]["sessions"])
        with mock.patch.object(doubaowork, "read_database", side_effect=AssertionError("warm parse")):
            self.assertEqual(first, self.run_scan())
        self.assertEqual(first, sync.safe_payload({"doubaowork": first})["doubaowork"])

    def test_history_survives_cache_wipe_and_restart_without_double_counting(self):
        make_database(self.root, [(DATA_KEY, stored(cache_blob([make_conversation()])))])
        first = self.scan_with_ledger()
        self.assertEqual(1, first["ranges"]["all"]["sessions"])
        shutil.rmtree(str(self.root))
        # 重启：新账本对象从磁盘读取；豆包目录和扫描缓存都没了，历史全靠账本
        again = self.scan_with_ledger()
        self.assertEqual(first["ranges"], again["ranges"])
        self.assertEqual(first["updated"], again["updated"])
        self.assertEqual({}, again["days"])  # days 只含这一轮读到的实时数据
        with open(os.path.join(self.cache, "doubaowork.json"), encoding="utf-8") as fh:
            self.assertFalse(json.load(fh)["files"])
        # 同一个云端会话换了新的 profile/WAL 重建出来，依然只算一个
        make_database(self.root, [(DATA_KEY, stored(cache_blob([make_conversation()])))])
        self.assertEqual(1, self.scan_with_ledger()["ranges"]["all"]["sessions"])
        saved = pathlib.Path(self.ledger_path).read_text()
        for leak in ("synthetic-account", "private-prompt"):
            self.assertNotIn(leak, saved)
        (day,) = json.loads(saved)["tools"]["doubaowork"].values()
        self.assertEqual(0, ledger_module.token_sum(day, "doubaowork"))

    def test_a_second_session_the_same_day_adds_up_and_bad_manifest_keeps_last_scan(self):
        make_database(self.root, [(DATA_KEY, stored(cache_blob([make_conversation()])))])
        self.assertEqual(1, self.run_scan()["ranges"]["today"]["sessions"])
        both = [make_conversation(), make_conversation("task-b")]
        make_database(self.root, [(DATA_KEY, stored(cache_blob(both)))])
        latest = self.run_scan()
        self.assertEqual(2, latest["ranges"]["today"]["sessions"])
        self.root.joinpath("MANIFEST-000001").write_bytes(b"corrupt manifest")
        self.assertEqual(latest, self.run_scan())

    def test_unusable_create_times_are_dropped_rather_than_replaced_by_mtime(self):
        bad_times = (None, "not-a-date", True, "nan", "1", str(int(noon()) + 3600))
        rows: list = []
        for n, stamp in enumerate(bad_times):
            item = make_conversation(str(n))
            item["create_time"] = stamp
            rows.append(item)
        make_database(self.root, [(DATA_KEY, stored(cache_blob(rows)))])
        result = self.run_scan()
        self.assertEqual(0, result["ranges"]["all"]["sessions"])
        self.assertFalse("updated" in result)

    def test_profiles_are_discovered_and_chat_and_launcher_copies_merge(self):
        chat = self.root.joinpath("Default", "IndexedDB", "chrome_doubaowork-chat_0.indexeddb.leveldb")
        launcher = self.root.joinpath("Profile 1", "IndexedDB",
                                      "chrome_doubaowork-launcher_0.indexeddb.leveldb")
        for location in (chat, launcher):
            make_database(location, [(DATA_KEY, stored(cache_blob([make_conversation()])))])
        self.assertEqual(2, len(doubaowork.databases()))
        self.assertEqual(1, self.run_scan()["ranges"]["today"]["sessions"])

    def test_missing_blob_in_another_store_does_not_hide_good_conversations(self):
        other = DATA_KEY[:2] + b"\x03" + DATA_KEY[3:]
        pointer_key = other[:3] + b"\x03" + other[4:]
        body = blink_wrap(cache_blob([make_conversation("task-b")]))
        wrapper = b"\x01\xff\x11\x01" + varint(len(body)) + b"\0"
        pointer = b"\0" + varint(0x123) + b"\0" + varint(len(body))
        make_database(self.root, [(DATA_KEY, stored(cache_blob([make_conversation()]))),
                                  (other, wrapper), (pointer_key, pointer)])
        self.assertEqual(1, self.run_scan()["ranges"]["all"]["sessions"])
        # 文件可能比 WAL 记录晚到，数据库本身没有任何变化
        late = pathlib.Path(str(self.root) + ".blob") / "4" / "01" / "123"
        late.parent.mkdir(parents=True)
        late.write_bytes(body)
        self.assertEqual(2, self.run_scan()["ranges"]["all"]["sessions"])
        with mock.patch.object(doubaowork, "read_database", side_effect=AssertionError("warm parse")):
            self.assertEqual(2, self.run_scan()["ranges"]["all"]["sessions"])

    def test_released_entry_point_in_an_isolated_home(self):
        make_database(self.root, [(DATA_KEY, stored(cache_blob([make_conversation()])))])
        env = {k: v for k, v in os.environ.items()
               if not k.startswith(("TOKEI_", "CODEX_", "CLAUDE_", "GROK_"))}
        env.update(HOME=self.work, USERPROFILE=self.work,
                   APPDATA=str(pathlib.Path(self.work) / "Roaming"),
                   LOCALAPPDATA=str(pathlib.Path(self.work) / "Local"),
                   TOKEI_AUTO_PRICING="0", TOKEI_DOUBAOWORK_DIR=str(self.root), TZ="Asia/Shanghai")
        env.pop("TOKEI_HOME", None)
        command = [sys.executable, "-m", "collector", "--json", "--local-only", "--no-sync-snapshot"]
        for attempt in range(2):
            done = subprocess.run(command, env={**env, "PYTHONPATH": REPO}, cwd=REPO,
                                  capture_output=True, timeout=60, check=True)
            data = json.loads(done.stdout)
            # 会话建在固定的 2026-12-15，真实时钟下早已过去：只看总数，
            # 「今天」那一档只需确认没有被当成坏值丢掉
            self.assertEqual(1, data["doubaowork"]["ranges"]["all"]["sessions"])
            self.assertNotIn("doubaowork", data.get("_errors", {}))
            self.assertEqual({"sessions", "session_ids"}, set(data["doubaowork"]["ranges"]["all"]))
