#!/usr/bin/env python3
"""生成豆包 Work 的脱敏样本：home/Library/Application Support/DoubaoWork 下几份 IndexedDB（LevelDB）库。

全部内容虚构（账号、会话 ID、标题都是占位）。编码按 LevelDB / IndexedDB / V8 的格式自己写，
不依赖被测代码，这样解码器读对了才说明格式理解对了。重新生成：
    python3 tests/collector/fixtures/doubaowork/make_fixture.py

覆盖的情况（会话代号 → 应不应该算）：
- Default/chat：表文件（snappy 压缩、多个数据块、多个重启点）里有缓存 A 的旧版本（含 s-dropped），
  日志里有缓存 A 的新版本（s1 更新时间变了、s-dropped 没了、s3 新增）→ 取新版本；
  表文件里有缓存 G（s-gone），日志里把它删了 → 不算；
  被 MANIFEST 删掉的旧表 000004.ldb（s-obsolete）和比日志号旧的 000003.log（s-oldlog）→ 不读；
  缓存 B 外置在 .blob 文件里（s4，另有一份更旧的 s1）；缓存 C 整体 snappy 压缩（s5）；
  缓存 D 有不支持的 V8 类型（Map）→ 只跳过这一行；缓存 E 是未登录用户 → 不算；
  缓存 A 里还有：普通对话（非 Agent）、agent_mode_last_used 为 0、没有 / 坏的 / 2024 年的创建时间 → 都不算；
  缓存 A 有一段 40KB 的占位文本，日志记录跨 32KB 块分片；日志末尾有一条没写完的记录 → 读到它之前为止。
- Default/launcher：表文件用旧扩展名 .sst、不压缩；s1 更新时间更晚；s7。
- Default/background：不是 chat/launcher，不读（s-background）。
- Profile 1/chat：日志校验和被改坏 → 整个库不算（s8）；Profile 1/launcher：表块校验和被改坏（s11）。
- Profile 2/chat：另一个账号，s9、s12。
- ~/.tokei：打开 doubaowork_quota_enabled，带一份额度投影缓存。
"""

import json
import os
import shutil
import struct
from datetime import datetime, timedelta, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
HOME = os.path.join(HERE, "home")
APP = os.path.join(HOME, "Library", "Application Support", "DoubaoWork")
CST = timezone(timedelta(hours=8))
UID_A, UID_B = "fixture-user-0001", "fixture-user-0002"


def at(month, day, hour, minute=0):
    return int(datetime(2026, month, day, hour, minute, tzinfo=CST).timestamp())


# ---------------------------------------------------------------- 基本编码

def uvarint(number):
    out = bytearray()
    while True:
        low = number & 0x7F
        number >>= 7
        if number:
            out.append(low | 0x80)
        else:
            out.append(low)
            return bytes(out)


def prefixed(data):
    return uvarint(len(data)) + data


def _crc32c(data):
    crc = 0xFFFFFFFF
    for value in data:
        crc ^= value
        for _ in range(8):
            crc = (crc >> 1) ^ (0x82F63B78 * (crc & 1))
    return crc ^ 0xFFFFFFFF


def leveldb_crc(data):
    crc = _crc32c(data)
    return (((crc >> 15) | ((crc << 17) & 0xFFFFFFFF)) + 0xA282EAD8) & 0xFFFFFFFF


def snappy(data):
    """贪心压缩：4 字节哈希找回拷，短偏移用 1 字节偏移的指令，其余用 2 字节偏移。"""
    out, literal_start, pos, table = bytearray(uvarint(len(data))), 0, 0, {}

    def literal(chunk):
        n = len(chunk) - 1
        if n < 60:
            out.append(n << 2)
        else:
            width = (n.bit_length() + 7) // 8
            out.append((59 + width) << 2)
            out.extend(n.to_bytes(width, "little"))
        out.extend(chunk)

    while pos + 4 <= len(data):
        candidate = table.get(data[pos:pos + 4])
        table[data[pos:pos + 4]] = pos
        if candidate is None or pos - candidate > 0xFFFF:
            pos += 1
            continue
        length = 4
        while pos + length < len(data) and data[candidate + length] == data[pos + length] and length < 64:
            length += 1
        if literal_start < pos:
            literal(data[literal_start:pos])
        offset = pos - candidate
        if length <= 11 and offset < 2048:
            out.append(1 | ((length - 4) << 2) | ((offset >> 8) << 5))
            out.append(offset & 0xFF)
        else:
            out.append(2 | ((length - 1) << 2))
            out.extend(struct.pack("<H", offset))
        pos += length
        literal_start = pos
    if literal_start < len(data):
        literal(data[literal_start:])
    return bytes(out)


# ---------------------------------------------------------------- V8 / Blink

class Ref:
    """对已写过的对象的回引（V8 的 ^ 标签）。"""

    def __init__(self, target):
        self.target = target


class Map:
    """V8 支持但解码器不支持的类型，用来造“读不了的行”。"""


def v8(value):
    ids = {}

    def emit(item):
        if isinstance(item, Ref):
            return b"^" + uvarint(ids[id(item.target)])
        if isinstance(item, Map):
            ids[id(item)] = len(ids)
            return b";:\x00"
        if item is None:
            return b"0"
        if item is True or item is False:
            return b"T" if item else b"F"
        if isinstance(item, int):
            return b"I" + uvarint((item << 1) ^ (item >> 63))
        if isinstance(item, float):
            return b"N" + struct.pack("<d", item)
        if isinstance(item, str):
            try:
                return b'"' + prefixed(item.encode("latin-1"))
            except UnicodeEncodeError:
                return b"\x00c" + prefixed(item.encode("utf-16-le"))   # 前面一个对齐填充
        ids[id(item)] = len(ids)
        if isinstance(item, list):
            body = b"".join(emit(element) for element in item)
            return b"A" + uvarint(len(item)) + body + b"$" + uvarint(0) + uvarint(len(item))
        body = b"".join(emit(k) + emit(v) for k, v in item.items())
        return b"o" + body + b"{" + uvarint(len(item))

    return emit(value)


def blink(value, version=21):
    header = b"\xff" + bytes([version])
    if version >= 21:
        header += b"\xfe" + bytes(12)
    return header + b"\xff\x0f" + v8(value)


def record(value, compressed=False, version=21):
    payload = blink(value, version)
    return b"\x01" + (b"\xff\x11\x02" + snappy(payload) if compressed else payload)


def conversation(cid, created, updated=None, kind=3, agent="1", **extra_fields):
    row = {"conversation_id": cid, "conversation_type": kind, "name": f"占位标题 {cid}",
           "extra": json.dumps({"agent_mode_last_used": agent, "model_item_key": "m-0"})}
    if created is not None:
        row["create_time"] = created if isinstance(created, str) else str(created)
    if updated is not None:
        row["update_time"] = updated
    row.update(extra_fields)
    return row


def cache(uid, rows, **more):
    data = {"conversations": rows, "hasMore": False}
    root = {"uid": uid, "schema": "fixture-schema", "data": data}
    root.update(more)
    return root


# ---------------------------------------------------------------- LevelDB

def key(store_key, db=1, store=1, index=1):
    return bytes([0, db, store, index]) + store_key


def log_file(records, tail=b""):
    out = bytearray()
    for payload in records:
        first = True
        while True:
            room = 32768 - len(out) % 32768
            if room < 7:
                out.extend(bytes(room))
                room = 32768
            chunk, payload = payload[:room - 7], payload[room - 7:]
            kind = (1 if not payload else 2) if first else (4 if not payload else 3)
            out.extend(struct.pack("<IHB", leveldb_crc(bytes([kind]) + chunk), len(chunk), kind))
            out.extend(chunk)
            first = False
            if not payload:
                break
    return bytes(out) + tail


def write_batch(sequence, mutations):
    out = bytearray(struct.pack("<QI", sequence, len(mutations)))
    for k, v in mutations:
        out.append(0 if v is None else 1)
        out.extend(prefixed(k))
        if v is not None:
            out.extend(prefixed(v))
    return bytes(out)


def table_block(entries, restart_every=2):
    out, restarts, previous = bytearray(), [], b""
    for index, (k, v) in enumerate(entries):
        shared = 0
        if index % restart_every:
            while shared < min(len(k), len(previous)) and k[shared] == previous[shared]:
                shared += 1
        else:
            restarts.append(len(out))
        out.extend(uvarint(shared) + uvarint(len(k) - shared) + uvarint(len(v)) + k[shared:] + v)
        previous = k
    out.extend(struct.pack(f"<{len(restarts)}I", *restarts))
    out.extend(struct.pack("<I", len(restarts)))
    return bytes(out)


def table_file(rows, compress=True, per_block=2):
    """rows：(用户键, 序号, 值或 None 表示删除)。"""
    internal = sorted(((k + struct.pack("<Q", (seq << 8) | (0 if v is None else 1)), v or b"")
                       for k, seq, v in rows), key=lambda e: (e[0][:-8], -struct.unpack("<Q", e[0][-8:])[0]))
    out, index = bytearray(), []

    def put(block, use_snappy):
        raw = snappy(block) if use_snappy else block
        kind = 1 if use_snappy else 0
        handle = uvarint(len(out)) + uvarint(len(raw))
        out.extend(raw + bytes([kind]) + struct.pack("<I", leveldb_crc(raw + bytes([kind]))))
        return handle

    for start in range(0, len(internal), per_block):
        chunk = internal[start:start + per_block]
        index.append((chunk[-1][0], put(table_block(chunk), compress)))
    meta = put(table_block([(b"\x00", b"")]), False)
    index_handle = put(table_block(index, restart_every=1), False)
    footer = (meta + index_handle).ljust(40, b"\x00") + struct.pack("<Q", 0xDB4775248B80FB57)
    return bytes(out) + footer


def manifest(log_number, tables, deleted=(), previous_log=None):
    edit = b"\x01" + prefixed(b"idb_cmp1") + b"\x02" + uvarint(log_number) + b"\x03" + uvarint(log_number + 1) \
        + b"\x04" + uvarint(100)
    if previous_log is not None:
        edit += b"\x09" + uvarint(previous_log)
    edit += b"\x05" + uvarint(0) + prefixed(b"\x00\x01\x01\x01cmp" + bytes(8))
    second = b""
    for number, size in tables:
        second += b"\x07" + uvarint(0) + uvarint(number) + uvarint(size) + prefixed(b"\x00" * 9) + prefixed(b"\xff" * 9)
    for number in deleted:
        second += b"\x06" + uvarint(0) + uvarint(number)
    return log_file([edit, second])


def database(path, log_number, tables=(), logs=(), deleted=(), previous_log=None):
    """tables：[(文件名, 内容)]，logs：[(文件名, 内容)]。表文件都登记进 MANIFEST，deleted 里的再删掉。"""
    os.makedirs(path, exist_ok=True)
    listed = []
    for name, content in tables:
        with open(os.path.join(path, name), "wb") as handle:
            handle.write(content)
        listed.append((int(name.split(".")[0]), len(content)))
    for name, content in logs:
        with open(os.path.join(path, name), "wb") as handle:
            handle.write(content)
    with open(os.path.join(path, "MANIFEST-000001"), "wb") as handle:
        handle.write(manifest(log_number, listed, deleted, previous_log))
    with open(os.path.join(path, "CURRENT"), "w") as handle:
        handle.write("MANIFEST-000001\n")
    for name in ("LOCK", "LOG"):
        open(os.path.join(path, name), "wb").close()


def indexed(profile, app):
    return os.path.join(APP, profile, "IndexedDB", f"chrome_doubaowork-{app}_0.indexeddb.leveldb")


# ---------------------------------------------------------------- 样本

def build():
    if os.path.isdir(HOME):
        shutil.rmtree(HOME)
    k_a, k_b, k_c, k_d, k_e, k_g = (key(name) for name in (b"\x01cache-a", b"\x01cache-b", b"\x01cache-c",
                                                           b"\x01cache-d", b"\x01cache-e", b"\x01cache-g"))
    # ---- Default/chat
    old_a = cache(UID_A, [conversation("s1", at(12, 1, 10), str(at(12, 1, 11))),
                          conversation("s2", at(12, 3, 14)),
                          conversation("s-dropped", at(12, 2, 9))])
    gone = cache(UID_A, [conversation("s-gone", at(12, 6, 9))])
    filler = cache(UID_A, [conversation(f"pad-{i}", None) for i in range(12)])
    sst = table_file([(k_a, 10, record(old_a)), (k_g, 11, record(gone)),
                      (key(b"\x01other-1"), 12, record(filler)), (key(b"\x01other-2"), 13, record(filler)),
                      (key(b"\x01meta", index=2), 14, b"\x01")], compress=True)
    obsolete = table_file([(key(b"\x01cache-z"), 5, record(cache(UID_A, [conversation("s-obsolete", at(12, 5, 9))])))])
    meta = {"source": "fixture"}
    new_a = cache(UID_A, [
        conversation("s1", at(12, 1, 10), at(12, 14, 18)),
        conversation("s2", at(12, 3, 14), "garbage"),
        conversation("s3", at(12, 15, 9), float(at(12, 15, 9, 30)), name="x" * 40000),
        conversation("s-chat", at(12, 15, 8), kind=1),
        conversation("s-plain", at(12, 15, 8), agent="0"),
        conversation("s-nodate", None),
        conversation("s-baddate", "not-a-time"),
        conversation("s-2024", at(12, 15, 8) - 800 * 86400),
        conversation("", at(12, 15, 8)),
    ], meta=meta, meta_again=Ref(meta), note="中文占位😀")
    blob_payload = blink(cache(UID_A, [conversation("s4", at(12, 8, 16), at(12, 8, 17)),
                                       conversation("s1", at(12, 1, 10), at(12, 1, 10, 30))]))
    blob_number = 0x105
    wrapper = b"\x01\xff\x11\x01" + uvarint(len(blob_payload)) + uvarint(0)
    mime = "application/vnd.blink-idb-value-wrapper"
    blob_list = b"\x00" + uvarint(blob_number) + uvarint(len(mime)) + mime.encode("utf-16-be") \
        + uvarint(len(blob_payload))
    log_records = [
        write_batch(20, [(k_a, record(new_a)), (k_g, None)]),
        write_batch(22, [(k_b, wrapper), (key(b"\x01cache-b", index=3), blob_list)]),
        write_batch(24, [(k_c, record(cache(UID_A, [conversation("s5", at(12, 10, 21), at(12, 10, 22))]),
                                      compressed=True, version=19))]),
        write_batch(25, [(k_d, record(cache(UID_A, [conversation("s-map", at(12, 11, 9))], extra=Map()))),
                         (k_e, record(cache("UnLoggedUser", [conversation("s6", at(12, 11, 9))])))]),
    ]
    unfinished = struct.pack("<IHB", 12345, 20, 1) + b"partial"
    chat = indexed("Default", "chat")
    database(chat, 7, tables=[("000004.ldb", obsolete), ("000005.ldb", sst)],
             logs=[("000003.log", log_file([write_batch(1, [(key(b"\x01cache-y"), record(
                 cache(UID_A, [conversation("s-oldlog", at(12, 4, 9))])))])])),
                   ("000007.log", log_file(log_records, tail=unfinished))],
             deleted=(4,))
    blob_dir = chat[:-len(".leveldb")] + ".blob"
    os.makedirs(os.path.join(blob_dir, "1", "01"))
    with open(os.path.join(blob_dir, "1", "01", "105"), "wb") as handle:
        handle.write(blob_payload)

    # ---- Default/launcher：.sst 表、不压缩
    launcher_table = table_file([(key(b"\x01list"), 3, record(cache(UID_A, [
        conversation("s1", at(12, 1, 10), at(12, 15, 10)), conversation("s7", at(11, 20, 15))])))], compress=False)
    database(indexed("Default", "launcher"), 9, tables=[("000008.sst", launcher_table)],
             logs=[("000009.log", b"")])

    # ---- Default/background：不读
    database(indexed("Default", "background"), 3, logs=[("000003.log", log_file([write_batch(1, [
        (key(b"\x01x"), record(cache(UID_A, [conversation("s-background", at(12, 15, 9))])))])]))])

    # ---- Profile 1：两个坏库
    broken_log = bytearray(log_file([write_batch(1, [(key(b"\x01x"), record(cache(UID_A, [
        conversation("s8", at(12, 13, 9))])))])]))
    broken_log[20] ^= 0x40
    database(indexed("Profile 1", "chat"), 3, logs=[("000003.log", bytes(broken_log))])
    broken_table = bytearray(table_file([(key(b"\x01x"), 2, record(cache(UID_A, [
        conversation("s11", at(12, 13, 9))])))], compress=False))
    broken_table[10] ^= 0x01
    database(indexed("Profile 1", "launcher"), 5, tables=[("000004.ldb", bytes(broken_table))],
             logs=[("000005.log", b"")])

    # ---- Profile 2：另一个账号；轮换时上一个日志号的日志也要读
    database(indexed("Profile 2", "chat"), 6, previous_log=4,
             logs=[("000004.log", log_file([write_batch(1, [(key(b"\x01list"), record(cache(UID_B, [
                 conversation("s9", at(12, 12, 13)), conversation("s12", at(12, 14, 20))])))])])),
                   ("000006.log", log_file([]))])

    # ---- Tokei 自己的设置和额度投影
    tokei = os.path.join(HOME, ".tokei")
    os.makedirs(tokei)
    with open(os.path.join(tokei, "config.json"), "w") as handle:
        json.dump({"doubaowork_quota_enabled": True}, handle)
    with open(os.path.join(tokei, "doubaowork_quota_cache.json"), "w") as handle:
        json.dump({"version": 1, "status": "connected", "updated": at(12, 15, 8),
                   "windows": [{"window_type": 2, "used_percent": 12.5, "start_time_ms": at(12, 14, 0) * 1000,
                                "end_time_ms": at(12, 21, 0) * 1000, "less_than_one_percent": False},
                               {"window_type": 1, "used_percent": 0, "start_time_ms": at(12, 15, 5) * 1000,
                                "end_time_ms": at(12, 15, 10) * 1000, "less_than_one_percent": True}],
                   "balance": {"total": 1200, "summaries": [{"category": 1, "remaining": 800}],
                               "items": [{"name": "体验包", "category": 1, "used": 400, "total": 1200,
                                          "used_percent": 33.3, "end_time_ms": at(12, 31, 0) * 1000,
                                          "time_type": 1, "secret": "dropped"}],
                               "has_more": False},
                   "account": "dropped-field"}, handle)


if __name__ == "__main__":
    build()
