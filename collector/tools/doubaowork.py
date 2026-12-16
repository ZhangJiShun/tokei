"""豆包 Work 的用量：只读解析它界面层的 IndexedDB 缓存，数带日期的 Agent 会话（没有 token 账）。

口径见 docs/collector-spec/doubaowork.md。豆包 Work 是 Chromium 套壳，会话列表缓存在
IndexedDB（LevelDB 存储）里。这里只用标准库从格式本身解码：

- LevelDB：CURRENT → MANIFEST（版本编辑，得到当前有效的表文件和日志号）→ 表文件（.ldb/.sst，
  可能 snappy 压缩）和预写日志（.log，32KB 分块、带 CRC32C）；同一个键取序号最大的那一版；
- IndexedDB：键前缀里的库号 / 对象仓库号 / 索引号挑出对象仓库的数据行；大值外置在 .blob 目录；
- 值：Blink 信封 + V8 结构化序列化（只认 JSON 那一部分类型）。

只输出会话 ID 的哈希和创建 / 更新时间，标题、对话内容一律不留。不读 Cookies、Login Data 等任何
其他文件，从不写豆包的目录。某个库读坏了，沿用上次读好的结果（没有就当空），不让整个工具失败。
"""

import glob
import hashlib
import json
import math
import os
import re
import struct
import sys
import time
from datetime import datetime

from ..core import ledger, paths
from ..core.cache import ToolCache
from ..core.timeutil import RANGE_KEYS
from . import _shared

TOOL = "doubaowork"
RULES_VERSION = 1
SOURCE = "doubaowork-local-cache"

MAX_FILE = 64 * 1024 * 1024        # 单个表 / 日志文件
MAX_VALUE = 16 * 1024 * 1024       # 单个值、解压结果、外置 blob
MAX_MANIFEST = 8 * 1024 * 1024
MAX_DB_BYTES = 128 * 1024 * 1024   # 一个库全部要读的文件
MAX_DB_FILES = 1024
MAX_ACTIVE_TABLES = 512
MAX_LIVE_KEYS = 200000
MAX_BATCH_COUNT = 200000
MAX_PROFILES = 16
APPS = ("chat", "launcher")
COMPARATORS = (b"idb_cmp1", b"leveldb.BytewiseComparator")
TABLE_MAGIC = 0xDB4775248B80FB57
LOG_BLOCK = 32768
# 豆包 Work 正式出现之前的时间（2025-01-01）不可能是真实会话
EARLIEST = 1735689600
# 解码出错的种类：格式不对、截断、编码坏、文件读不了。全部当“这个库这次读不了”
DECODE_ERRORS = (OSError, ValueError, struct.error, IndexError, TypeError, OverflowError,
                 RecursionError, MemoryError)


class CorruptData(ValueError):
    pass


# ---------------------------------------------------------------- 字节游标

class Cursor:
    """在 data[pos:end] 里顺序读；越界一律当数据坏了。"""

    __slots__ = ("data", "pos", "end")

    def __init__(self, data, pos=0, end=None):
        self.data, self.pos = data, pos
        self.end = len(data) if end is None else end

    def read(self, size):
        if size < 0 or self.pos + size > self.end:
            raise CorruptData("数据被截断")
        start = self.pos
        self.pos += size
        return self.data[start:self.pos]

    def byte(self):
        if self.pos >= self.end:
            raise CorruptData("数据被截断")
        self.pos += 1
        return self.data[self.pos - 1]

    def varint(self):
        """LEB128 无符号整数，最多 10 字节、不超过 64 位。"""
        result = 0
        for shift in range(0, 70, 7):
            current = self.byte()
            result |= (current & 0x7F) << shift
            if not current & 0x80:
                if result >> 64:
                    break
                return result
        raise CorruptData("变长整数太长")

    def chunk(self):
        """长度前缀的一段字节。"""
        size = self.varint()
        if size > MAX_VALUE:
            raise CorruptData("值太大")
        return self.read(size)

    def done(self):
        return self.pos >= self.end


def read_limited(path, limit):
    with open(path, "rb") as handle:
        data = handle.read(limit + 1)
    if len(data) > limit:
        raise CorruptData("文件超出读取上限")
    return data


def inside(root, name):
    """root 下的文件；软链接指到 root 外面就不读。"""
    root = os.path.realpath(root)
    path = os.path.join(root, name)
    if os.path.commonpath((root, os.path.realpath(path))) != root:
        raise CorruptData("文件在库目录外面")
    return path


# ---------------------------------------------------------------- CRC32C 与 snappy

def _crc_table():
    table = []
    for index in range(256):
        value = index
        for _ in range(8):
            value = (value >> 1) ^ 0x82F63B78 if value & 1 else value >> 1
        table.append(value)
    return table


_CRC_TABLE = _crc_table()


def masked_crc(*parts):
    """LevelDB 存的校验和：CRC32C（Castagnoli）再做一次旋转加常数的“掩码”。"""
    table, crc = _CRC_TABLE, 0xFFFFFFFF
    for part in parts:
        for value in part:
            crc = table[(crc ^ value) & 0xFF] ^ (crc >> 8)
    crc ^= 0xFFFFFFFF
    return (((crc >> 15) | (crc << 17)) + 0xA282EAD8) & 0xFFFFFFFF


def snappy_decompress(data):
    """snappy 原始块：变长的解压后长度，然后是字面量和回拷指令。"""
    src = Cursor(data)
    size = src.varint()
    if size > MAX_VALUE:
        raise CorruptData("解压结果太大")
    out = bytearray()
    while not src.done():
        tag = src.byte()
        kind = tag & 3
        if kind == 0:   # 字面量：长度在高 6 位，60~63 表示后跟 1~4 字节长度
            length = tag >> 2
            if length >= 60:
                length = int.from_bytes(src.read(length - 59), "little")
            length += 1
            if len(out) + length > size:
                raise CorruptData("snappy 字面量越界")
            out += src.read(length)
            continue
        if kind == 1:   # 回拷，偏移 11 位
            length = 4 + ((tag >> 2) & 7)
            offset = ((tag >> 5) << 8) | src.byte()
        else:           # 回拷，偏移 2 或 4 字节
            length = (tag >> 2) + 1
            offset = int.from_bytes(src.read(2 if kind == 2 else 4), "little")
        if offset <= 0 or offset > len(out) or len(out) + length > size:
            raise CorruptData("snappy 回拷越界")
        window = out[len(out) - offset:]
        out += window[:length] if offset >= length else (window * (length // offset + 1))[:length]
    if len(out) != size:
        raise CorruptData("snappy 长度不符")
    return bytes(out)


# ---------------------------------------------------------------- LevelDB

def log_records(data):
    """预写日志 / MANIFEST 的逻辑记录。

    文件按 32KB 分块；每条物理记录头 7 字节：掩码 CRC（覆盖类型字节和内容）、长度、类型
    （1 完整、2 开头、3 中间、4 结尾）。块尾不足 7 字节和全 0 头是填充。最后一条没写完（文件被
    截在半截）就停下；校验和不对、分片接不上则整份当坏。
    """
    pos, pending, total = 0, None, len(data)
    while pos + 7 <= total:
        room = LOG_BLOCK - pos % LOG_BLOCK
        if room < 7:
            pos += room
            continue
        checksum, length, kind = struct.unpack_from("<IHB", data, pos)
        if not checksum and not length and not kind:
            if pending is not None:
                raise CorruptData("日志分片中间夹着填充")
            pos += room
            continue
        if length > room - 7:
            raise CorruptData("日志记录跨块")
        body_end = pos + 7 + length
        if body_end > total:
            break
        body = data[pos + 7:body_end]
        if masked_crc((kind,), body) != checksum:
            raise CorruptData("日志校验和不对")
        pos = body_end
        if kind == 1 and pending is None:
            yield body
        elif kind == 2 and pending is None:
            pending = bytearray(body)
        elif kind in (3, 4) and pending is not None:
            if len(pending) + length > MAX_VALUE:
                raise CorruptData("日志记录太大")
            pending += body
            if kind == 4:
                yield bytes(pending)
                pending = None
        else:
            raise CorruptData("日志记录类型不对")


def batch_records(data):
    """一个写批次：8 字节起始序号 + 4 字节条数，每条 类型(0 删除/1 写入) + 键 [+ 值]。"""
    if len(data) < 12:
        raise CorruptData("写批次太短")
    sequence, count = struct.unpack_from("<QI", data, 0)
    if count > MAX_BATCH_COUNT or sequence + count >= 1 << 56:
        raise CorruptData("写批次太大")
    src, rows = Cursor(data, 12), []
    for offset in range(count):
        kind = src.byte()
        if kind not in (0, 1):
            raise CorruptData("不认识的写入类型")
        key = src.chunk()
        rows.append((key, sequence + offset, kind, src.chunk() if kind else b""))
    if not src.done():
        raise CorruptData("写批次长度不符")
    return rows


def block_entries(block):
    """表文件的一个块：前缀压缩的键值条目，块尾是重启点数组和它的个数。"""
    if len(block) < 4:
        raise CorruptData("表块太短")
    count = struct.unpack_from("<I", block, len(block) - 4)[0]
    end = len(block) - 4 * (count + 1)
    if not count or end < 0:
        raise CorruptData("表块重启点不对")
    restarts = struct.unpack_from(f"<{count}I", block, end)
    if restarts[0] or restarts[-1] > end or any(a >= b for a, b in zip(restarts, restarts[1:])):
        raise CorruptData("表块重启点不对")
    src, previous = Cursor(block, 0, end), b""
    while not src.done():
        shared, unshared, size = src.varint(), src.varint(), src.varint()
        if shared > len(previous) or shared + unshared > MAX_VALUE or size > MAX_VALUE:
            raise CorruptData("表块条目不对")
        key = previous[:shared] + src.read(unshared)
        yield key, src.read(size)
        previous = key


def table_records(data):
    """表文件 → (键, 序号, 类型, 值)。

    文件尾 48 字节：元索引块位置、索引块位置（各两个变长整数），补齐后是 8 字节魔数。
    每个块后面跟 1 字节压缩类型（0 不压缩 / 1 snappy）和 4 字节掩码 CRC。
    内部键 = 用户键 + 8 字节（序号 << 8 | 类型）。
    """
    if len(data) < 48 or struct.unpack_from("<Q", data, len(data) - 8)[0] != TABLE_MAGIC:
        raise CorruptData("表文件尾不对")
    footer = Cursor(data, len(data) - 48, len(data) - 8)
    footer.varint()
    footer.varint()
    index_offset, index_size = footer.varint(), footer.varint()
    limit = len(data) - 48

    def load(offset, size):
        if size > MAX_VALUE or offset + size + 5 > limit:
            raise CorruptData("表块位置不对")
        raw, compression = data[offset:offset + size], data[offset + size]
        if masked_crc(raw, (compression,)) != struct.unpack_from("<I", data, offset + size + 1)[0]:
            raise CorruptData("表块校验和不对")
        if compression not in (0, 1):
            raise CorruptData("不认识的压缩方式")
        return snappy_decompress(raw) if compression else raw

    seen = set()
    for _, handle in block_entries(load(index_offset, index_size)):
        src = Cursor(handle)
        where = (src.varint(), src.varint())
        if not src.done() or where in seen:
            raise CorruptData("索引块不对")
        seen.add(where)
        for internal, value in block_entries(load(*where)):
            if len(internal) < 8:
                raise CorruptData("内部键太短")
            tag = struct.unpack_from("<Q", internal, len(internal) - 8)[0]
            if tag & 0xFF not in (0, 1):
                raise CorruptData("不认识的键类型")
            yield internal[:-8], tag >> 8, tag & 0xFF, value


def parse_manifest(data):
    """MANIFEST 的版本编辑 → (当前有效的表文件号, 日志号, 上一个日志号)。"""
    live, log_number, previous_log = set(), None, 0
    for edit in log_records(data):
        src = Cursor(edit)
        while not src.done():
            tag = src.varint()
            if tag == 1:     # 比较器名
                if src.chunk() not in COMPARATORS:
                    raise CorruptData("不认识的比较器")
            elif tag == 2:   # 日志号
                log_number = src.varint()
            elif tag in (3, 4):   # 下一个文件号、最后序号
                src.varint()
            elif tag == 5:   # 压缩指针：层、内部键
                src.varint()
                src.chunk()
            elif tag == 6:   # 删除文件：层、文件号
                src.varint()
                live.discard(src.varint())
            elif tag == 7:   # 新增文件：层、文件号、大小、最小键、最大键
                src.varint()
                number = src.varint()
                src.varint()
                src.chunk()
                src.chunk()
                live.add(number)
            elif tag == 9:   # 上一个日志号
                previous_log = src.varint()
            else:
                raise CorruptData("不认识的版本编辑")
    return live, log_number, previous_log


def manifest_state(root, memo):
    """(CURRENT 指向的 MANIFEST 路径, 解析结果, 新的记忆)。MANIFEST 只追加，大小和修改时间不变就不重解析。"""
    current = read_limited(inside(root, "CURRENT"), 128).decode("ascii").strip()
    if not re.fullmatch(r"MANIFEST-\d+", current):
        raise CorruptData("CURRENT 内容不对")
    manifest = inside(root, current)
    st = os.stat(manifest)
    key = [current, st.st_ino, st.st_mtime_ns, st.st_size]
    if isinstance(memo, dict) and memo.get("key") == key:
        try:
            return manifest, ({int(n) for n in memo["active"]}, memo["log"], int(memo.get("prev") or 0)), memo
        except (KeyError, TypeError, ValueError):
            pass
    state = parse_manifest(read_limited(manifest, MAX_MANIFEST))
    after = os.stat(manifest)
    fresh = None
    if state[1] is not None and [current, after.st_ino, after.st_mtime_ns, after.st_size] == key:
        fresh = {"key": key, "active": sorted(state[0]), "log": state[1], "prev": state[2]}
    return manifest, state, fresh


def db_plan(root, memo=None):
    """要读的文件（有效表文件按编号，再加当前及更新的日志）和它们的签名。

    只认 MANIFEST 里有效的表：已被合并掉的旧表可能还躺在目录里，里面有已删除的数据。
    日志轮换时新日志可能先于 MANIFEST 记录出现，所以号 ≥ 日志号的都读；上一个日志号也读。
    """
    manifest, (live, log_number, previous_log), memo = manifest_state(root, memo)
    if log_number is None or len(live) > MAX_ACTIVE_TABLES:
        raise CorruptData("MANIFEST 不完整")
    files = []
    for number in sorted(live):
        name = f"{number:06d}.ldb"
        files.append(inside(root, name if os.path.isfile(inside(root, name)) else f"{number:06d}.sst"))
    for name in sorted(os.listdir(root)):
        if re.fullmatch(r"\d+\.log", name):
            number = int(name[:-4])
            if number >= log_number or number == previous_log:
                files.append(inside(root, name))
    signature, total = [], 0
    for path in [manifest] + files:
        st = os.stat(path)
        total += st.st_size
        signature.append([os.path.basename(path), st.st_mtime_ns, st.st_size])
    if len(files) > MAX_DB_FILES or total > MAX_DB_BYTES:
        raise CorruptData("库太大")
    return files, signature, memo


# ---------------------------------------------------------------- IndexedDB

def key_prefix(key):
    """IndexedDB 键前缀：首字节三段长度（库号 3 位、对象仓库号 3 位、索引号 2 位，各加 1），
    随后是三个小端整数。→ ([库号, 仓库号, 索引号], 前缀结束位置, 索引号字节数)；不是这种键返回 None。"""
    if not key:
        return None
    sizes = ((key[0] >> 5) + 1, ((key[0] >> 2) & 7) + 1, (key[0] & 3) + 1)
    if len(key) <= 1 + sum(sizes):
        return None
    ids, pos = [], 1
    for size in sizes:
        ids.append(int.from_bytes(key[pos:pos + size], "little"))
        pos += size
    return ids, pos, sizes[2]


def is_store_key(key, indexes=(1,)):
    """对象仓库里的键：索引号 1 是数据行，3 是该行的外置 blob 清单。"""
    prefix = key_prefix(key)
    return bool(prefix and prefix[0][0] > 0 and prefix[0][1] > 0 and prefix[0][2] in indexes)


def blob_dir(root):
    """xxx.indexeddb.leveldb 的外置值在同级的 xxx.indexeddb.blob。"""
    base = root[:-len(".leveldb")] if root.endswith(".leveldb") else root
    return base + ".blob"


def inline_value(root, key, value, live, blobs):
    """值被换成“外置 blob”占位（ff 11 01 + 大小 + 序号）时，按同键的 blob 清单找到文件读回来。

    清单每项：0（blob，不是用户文件）、blob 号、MIME 类型（UTF-16 长度前缀）、大小。
    文件在 <库>.blob/<库号十六进制>/<blob 号次低字节两位十六进制>/<blob 号十六进制>。
    """
    src = Cursor(value)
    src.varint()
    if src.read(3) != b"\xff\x11\x01":
        return value
    size, slot = src.varint(), src.varint()
    if size > MAX_VALUE or slot > 1024 or not src.done():
        raise CorruptData("外置占位不对")
    ids, end, index_size = key_prefix(key)
    manifest_key = key[:end - index_size] + (3).to_bytes(index_size, "little") + key[end:]
    listed = live.get(manifest_key)
    if not listed or not listed[1]:
        raise CorruptData("找不到外置清单")
    entries = Cursor(listed[2])
    for _ in range(slot + 1):
        if entries.read(1) != b"\x00":
            raise CorruptData("外置项不是 blob")
        number = entries.varint()
        mime = entries.varint()
        if mime > 4096:
            raise CorruptData("MIME 太长")
        entries.read(mime * 2)
        declared = entries.varint()
    if declared != size:
        raise CorruptData("外置大小不符")
    root = os.path.realpath(root)
    parent, directory = os.path.dirname(root), os.path.realpath(blob_dir(root))
    if os.path.commonpath((parent, directory)) != parent:
        raise CorruptData("外置目录在配置目录外面")
    path = inside(directory, f"{ids[0]:x}/{(number >> 8) & 0xFF:02x}/{number:x}")
    blobs.add(path)
    payload = read_limited(path, MAX_VALUE)
    if len(payload) != size:
        raise CorruptData("外置文件不完整")
    return b"\x00" + payload   # 补上记录版本号，和内联值同一种形状


# ---------------------------------------------------------------- V8 结构化序列化

class V8Reader:
    """V8 ValueSerializer 里 JSON 能表达的那部分：null/undefined、布尔、数字、三种字符串、
    普通对象、稠密 / 稀疏数组，加上 Date、包装对象和对象回引。其他类型（Map、ArrayBuffer、
    宿主对象……）当读不了，这一行跳过。"""

    MAX_DEPTH = 64
    MAX_NODES = 200000
    MAX_LENGTH = 100000
    _ENDS = {ord("o"): ord("{"), ord("A"): ord("$"), ord("a"): ord("@")}

    def __init__(self, cursor):
        self.src = cursor
        self.refs = []
        self.nodes = 0

    def read(self, depth=0):
        self.nodes += 1
        if depth > self.MAX_DEPTH or self.nodes > self.MAX_NODES:
            raise CorruptData("对象太大")
        src = self.src
        tag = src.byte()
        while tag in (0x00, 0x3F):   # 填充、“校验对象个数”
            if tag == 0x3F:
                src.varint()
            tag = src.byte()
        letter = chr(tag)
        if letter in "-_0":          # 空洞、undefined、null
            return None
        if letter in "TF":
            return letter == "T"
        if letter in "yx":           # new Boolean(...)，占一个回引号
            self.refs.append(letter == "y")
            return letter == "y"
        if letter in "IU":           # int32（zigzag）、uint32
            raw = src.varint()
            if raw > 0xFFFFFFFF:
                raise CorruptData("整数越界")
            return ((raw >> 1) ^ -(raw & 1)) if letter == "I" else raw
        if letter in "NDn":          # double；Date 和 new Number(...) 占回引号
            number = struct.unpack("<d", src.read(8))[0]
            if letter != "N":
                self.refs.append(number)
            return number
        if letter == "S":
            return src.chunk().decode("utf-8")
        if letter == '"':
            return src.chunk().decode("latin-1")
        if letter == "c":
            return src.chunk().decode("utf-16-le")
        if letter == "^":
            index = src.varint()
            if index >= len(self.refs):
                raise CorruptData("回引号不对")
            return self.refs[index]
        if tag not in self._ENDS:
            raise CorruptData("不支持的类型")
        return self._container(tag, depth)

    def _container(self, tag, depth):
        src, is_array = self.src, tag != ord("o")
        length = src.varint() if is_array else 0
        if length > self.MAX_LENGTH:
            raise CorruptData("数组太长")
        result = [None] * length if is_array else {}
        self.refs.append(result)
        if tag == ord("A"):
            for index in range(length):
                result[index] = self.read(depth + 1)
        end, properties = self._ENDS[tag], 0
        while True:
            while src.pos < src.end and src.data[src.pos] == 0:
                src.pos += 1
            if src.pos >= src.end:
                raise CorruptData("对象没有结尾")
            if src.data[src.pos] == end:
                src.pos += 1
                break
            name, item = self.read(depth + 1), self.read(depth + 1)
            if isinstance(name, bool) or not isinstance(name, (str, int)):
                raise CorruptData("属性名不对")
            if not is_array:
                result[name] = item
            elif (isinstance(name, int) or name.isdecimal()) and 0 <= int(name) < length:
                result[int(name)] = item
            properties += 1
        if src.varint() != properties or (is_array and src.varint() != length):
            raise CorruptData("属性个数不符")
        return result


def decode_value(value):
    """IndexedDB 存的值 → Python 对象。

    值 = 记录版本号（变长）+ 载荷；载荷以 ff 11 02 开头时其余部分是 snappy 压缩的。
    解压后：ff + Blink 版本（16~21）；21 起带 fe + 8 字节尾部偏移 + 4 字节尾部长度（大端），
    尾部不属于值本身；然后 ff + V8 版本（13~15）+ 值。值必须正好读到尾部之前。
    """
    src = Cursor(value)
    src.varint()
    payload = value[src.pos:]
    if payload[:3] == b"\xff\x11\x02":
        payload = snappy_decompress(payload[3:])
    src = Cursor(payload)
    if src.read(1) != b"\xff":
        raise CorruptData("没有 Blink 信封")
    version = src.varint()
    if not 16 <= version <= 21:
        raise CorruptData("不认识的 Blink 版本")
    end = len(payload)
    if version >= 21:
        if src.read(1) != b"\xfe":
            raise CorruptData("没有 Blink 尾部头")
        offset, size = struct.unpack(">QI", src.read(12))
        if offset or size:
            if offset < src.pos or offset + size != len(payload):
                raise CorruptData("Blink 尾部位置不对")
            end = offset
    if src.read(1) != b"\xff" or src.varint() not in (13, 14, 15):
        raise CorruptData("不认识的 V8 版本")
    src.end = end
    result = V8Reader(src).read()
    if src.pos != src.end:
        raise CorruptData("值后面还有多余数据")
    return result


# ---------------------------------------------------------------- 会话

def _moment(raw, now):
    """秒级时间戳（数字或数字字符串），落在 2025-01-01 到现在（容 5 分钟）之间才算。"""
    if isinstance(raw, bool) or not isinstance(raw, (str, int, float)):
        return None
    try:
        value = float(raw)
    except (ValueError, OverflowError):
        return None
    if math.isfinite(value) and EARLIEST <= value <= now + 300:
        return int(value)
    return None


def conversations(cached, now):
    """会话列表缓存 {uid, data: {conversations: [...]}} → [{id, created[, updated]}]。

    只数 Agent 会话（conversation_type 3 且 extra.agent_mode_last_used 为 1）；没登录（UnLoggedUser）
    的缓存不算。ID 是 sha256([uid, 会话 ID]) 的十六进制，不留原始 ID。
    """
    if not isinstance(cached, dict) or not isinstance(cached.get("data"), dict):
        return []
    uid, rows = cached.get("uid"), cached["data"].get("conversations")
    if not isinstance(uid, str) or not uid or uid == "UnLoggedUser" or not isinstance(rows, list):
        return []
    found = []
    for row in rows:
        if not isinstance(row, dict) or str(row.get("conversation_type")) != "3":
            continue
        extra = row.get("extra")
        if isinstance(extra, str):
            try:
                extra = json.loads(extra)
            except ValueError:
                continue
        conversation_id = row.get("conversation_id")
        if not isinstance(extra, dict) or str(extra.get("agent_mode_last_used")) != "1" \
                or not isinstance(conversation_id, str) or not conversation_id:
            continue
        created = _moment(row.get("create_time"), now)
        if created is None:
            continue
        identity = json.dumps([uid, conversation_id], separators=(",", ":"))
        item = {"id": hashlib.sha256(identity.encode("utf-8")).hexdigest(), "created": created}
        updated = _moment(row.get("update_time"), now)
        if updated is not None and updated >= created:
            item["updated"] = updated
        found.append(item)
    return found


def keep_newer(rows, item):
    """同一会话出现多次，留更新时间更晚的（一样就留先见到的）。"""
    kept = rows.get(item["id"])
    if kept is None or item.get("updated", 0) > kept.get("updated", 0):
        rows[item["id"]] = item


def read_database(root, files, blobs):
    """一个库 → 会话行（按 ID 排序）。每个键取序号最大的版本；删除了的不算。"""
    live = {}
    for path in files:
        data = read_limited(path, MAX_FILE)
        if path.endswith(".log"):
            records = (row for body in log_records(data) for row in batch_records(body))
        else:
            records = table_records(data)
        for key, sequence, kind, value in records:
            if is_store_key(key, (1, 3)):
                known = live.get(key)
                if known is None or sequence > known[0]:
                    live[key] = (sequence, kind, value)
        if len(live) > MAX_LIVE_KEYS:
            raise CorruptData("键太多")
    rows, now = {}, time.time()
    for key, (_, kind, value) in live.items():
        if not kind or not is_store_key(key):
            continue
        try:
            found = conversations(decode_value(inline_value(root, key, value, live, blobs)), now)
        except DECODE_ERRORS:
            continue   # 别的仓库里有不认识的类型或缺 blob，不影响会话行
        for item in found:
            keep_newer(rows, item)
    return sorted(rows.values(), key=lambda row: row["id"])


def blob_signatures(paths_):
    result = []
    for path in sorted(paths_):
        try:
            st = os.stat(path)
            result.append([path, st.st_mtime_ns, st.st_size])
        except OSError:
            result.append([path, None, None])
    return result


# ---------------------------------------------------------------- 位置

def roots():
    appdata = os.environ.get("APPDATA") or os.path.join(paths.home(), "AppData", "Roaming")
    local = os.environ.get("LOCALAPPDATA") or os.path.join(paths.home(), "AppData", "Local")
    defaults = [os.path.join(paths.home(), "Library", "Application Support", "DoubaoWork"),
                os.path.join(appdata, "DoubaoWork"), os.path.join(local, "DoubaoWork"),
                os.path.join(local, "DoubaoWork", "User Data")]
    if sys.platform.startswith("linux"):
        config = os.environ.get("XDG_CONFIG_HOME", "")
        if not os.path.isabs(config):
            config = os.path.join(paths.home(), ".config")
        defaults += [os.path.join(config, "DoubaoWork"), os.path.join(config, "DoubaoWork", "User Data")]
    return paths.existing_dirs(paths.candidates("TOKEI_DOUBAOWORK_DIR", *defaults))


def databases():
    """各配置（Default、Profile N）下 chat / launcher 两个应用的 IndexedDB 库；
    环境变量也可以直接指向一个库目录（里面有 CURRENT）。"""
    found = []
    for root in roots():
        if os.path.isfile(os.path.join(root, "CURRENT")):
            found.append(root)
            continue
        profiles = [os.path.join(root, "IndexedDB"), os.path.join(root, "Default", "IndexedDB")]
        profiles += [os.path.join(p, "IndexedDB") for p in sorted(glob.glob(os.path.join(root, "Profile *")))[:MAX_PROFILES]]
        for indexed in profiles:
            for app in APPS:
                path = os.path.join(indexed, f"chrome_doubaowork-{app}_0.indexeddb.leveldb")
                if os.path.isdir(path) and os.path.commonpath((root, os.path.realpath(path))) == root:
                    found.append(path)
    return paths.existing_dirs(found)


# ---------------------------------------------------------------- 额度（Tokei 自己写的投影缓存）

def _amount(value):
    if type(value) not in (int, float) or not math.isfinite(value) or not 0 <= value < 1e13:
        raise ValueError("点数不对")
    return value


def _optional_amount(value):
    return None if value is None else _amount(value)


def _balance(raw):
    """额度包：总点数、按类别的剩余、每个包的名称 / 用量 / 到期；任何一项不对整段作废（返回 None）。"""
    if raw is None:
        return None
    try:
        if not isinstance(raw, dict):
            raise ValueError("额度包不对")
        total = _optional_amount(raw.get("total"))
        summaries, items = raw.get("summaries", []), raw.get("items", [])
        if not isinstance(summaries, list) or len(summaries) > 8 or not isinstance(items, list) or len(items) > 20:
            raise ValueError("额度包列表不对")
        clean_summaries = []
        for row in summaries:
            if not isinstance(row, dict) or type(row.get("category")) is not int:
                raise ValueError("汇总不对")
            clean_summaries.append({"category": row["category"], "remaining": _amount(row.get("remaining"))})
        clean_items = []
        for row in items:
            if not isinstance(row, dict):
                raise ValueError("额度包项不对")
            name, percent = row.get("name"), row.get("used_percent")
            if (not isinstance(name, str) or len(name) > 40 or type(row.get("category")) is not int
                    or type(row.get("end_time_ms")) is not int or not 0 <= row["end_time_ms"] <= 32503680000000
                    or type(row.get("time_type")) is not int
                    or (percent is not None and (type(percent) not in (int, float) or not math.isfinite(percent)
                                                 or not 0 <= percent <= 100))):
                raise ValueError("额度包项不对")
            clean_items.append({"name": name, "category": row["category"], "used": _optional_amount(row.get("used")),
                                "total": _optional_amount(row.get("total")), "used_percent": percent,
                                "end_time_ms": row["end_time_ms"], "time_type": row["time_type"]})
        if total is None and not clean_items:
            raise ValueError("额度包是空的")
        has_more = raw.get("has_more", False)
        if type(has_more) is not bool:
            raise ValueError("has_more 不对")
        return {"total": total, "summaries": clean_summaries, "items": clean_items, "has_more": has_more}
    except ValueError:
        return None


def _window(row):
    if not isinstance(row, dict):
        return None
    kind, percent = row.get("window_type"), row.get("used_percent")
    start, end, below_one = row.get("start_time_ms"), row.get("end_time_ms"), row.get("less_than_one_percent")
    if (type(kind) is not int or kind not in (1, 2)
            or type(percent) not in (int, float) or not math.isfinite(percent) or not 0 <= percent <= 100
            or type(start) is not int or type(end) is not int or start < 0 or end < 0
            or end > 32503680000000 or (0 < end < start) or type(below_one) is not bool):
        return None
    return {"window_type": kind, "used_percent": percent, "start_time_ms": start, "end_time_ms": end,
            "less_than_one_percent": below_one}


def quota(now=None):
    """Tokei 界面层写的 ~/.tokei/doubaowork_quota_cache.json（要在 config.json 打开 doubaowork_quota_enabled）。
    只读这份投影，不碰浏览器凭据、不联网；格式有任何不对就当没有。"""
    config = _shared.read_json(os.path.join(paths.user_dir(), "config.json"), {})
    if not isinstance(config, dict) or config.get("doubaowork_quota_enabled") is not True:
        return None
    try:
        data = read_limited(os.path.join(paths.user_dir(), "doubaowork_quota_cache.json"), 65536)
        value = json.loads(data)
        if not isinstance(value, dict) or type(value.get("version")) is not int or value["version"] != 1:
            return None
        status, updated = value.get("status"), value.get("updated")
        if status not in ("connected", "login_required", "unavailable"):
            return None
        current = int(time.time() if now is None else now)
        if updated is not None and (type(updated) is not int or updated <= 0 or updated > current + 300):
            return None
        raw_windows = value.get("windows", [])
        if not isinstance(raw_windows, list) or len(raw_windows) > 2:
            return None
        windows = {}
        for row in raw_windows:
            window = _window(row)
            if window is None or window["window_type"] in windows:
                return None
            windows[window["window_type"]] = window
        balance = _balance(value.get("balance"))
        if value.get("balance") is not None and balance is None:
            return None
        if status == "connected" and ((not windows and balance is None) or updated is None):
            return None
        result = {"version": 1, "status": status, "windows": [windows[k] for k in sorted(windows)]}
        if balance is not None:
            result["balance"] = balance
        if updated is not None:
            result["updated"] = updated
        return result
    except (OSError, ValueError, TypeError, OverflowError):
        return None


# ---------------------------------------------------------------- 扫描

def valid_entry(entry):
    rows = entry.get("rows")
    return (isinstance(entry.get("sig"), list) and isinstance(entry.get("blobs"), list) and isinstance(rows, list)
            and all(isinstance(r, dict) and isinstance(r.get("id"), str) and isinstance(r.get("created"), int)
                    for r in rows))


def _scan_database(root, entry):
    """一个库的会话行和新的缓存条目；读不了就沿用旧条目里上次读好的行。"""
    try:
        files, signature, memo = db_plan(root, (entry or {}).get("manifest"))
        if entry and entry["sig"] == signature and entry["blobs"] == blob_signatures(r[0] for r in entry["blobs"]):
            if memo is not entry.get("manifest"):
                entry = dict(entry, manifest=memo)
            return entry["rows"], entry
        blobs = set()
        rows = read_database(root, files, blobs)
        if db_plan(root, memo)[1] != signature:
            raise CorruptData("读的过程中库在变")
        return rows, {"sig": signature, "blobs": blob_signatures(blobs), "rows": rows, "manifest": memo}
    except DECODE_ERRORS:
        return (entry or {}).get("rows", []), entry


def scan(book, ranges, cache_dir=None):
    cache = ToolCache(TOOL, RULES_VERSION, cache_dir, valid_entry=valid_entry).load()
    rows, live_roots = {}, set()
    for root in databases():
        live_roots.add(root)
        entry = cache.files.get(root)
        found, fresh = _scan_database(root, entry)
        if fresh is not None and fresh is not entry:
            cache.put(root, fresh)
        for item in found:
            keep_newer(rows, item)
    cache.keep_only(live_roots)
    cache.save()

    days, snapshots = {}, {}
    for item in rows.values():
        day_key = datetime.fromtimestamp(item["created"]).date().isoformat()
        day = {"sessions": [item["id"]], "_updated": item.get("updated", 0), "_accounting_version": 1}
        snapshots[item["id"]] = {day_key: day}
        days[day_key] = ledger.combine(days.get(day_key, {}), day)
    merged = ledger.reconcile(TOOL, days, snapshots)
    updated = 0
    buckets = {key: set() for key in RANGE_KEYS}
    for day_key, day in merged.items():
        if not isinstance(day_key, str) or len(day_key) != 10:
            continue
        updated = max(updated, day.get("_updated", 0))
        for key in ranges.keys_for(day_key):
            buckets[key].update(day.get("sessions") or [])
    result = {"ranges": {key: {"sessions": len(ids), "session_ids": sorted(ids)} for key, ids in buckets.items()},
              "source": SOURCE,
              "days": days}
    if updated:
        result["updated"] = updated
    projected = quota()
    if projected is not None:
        result["quota"] = projected
    return result
