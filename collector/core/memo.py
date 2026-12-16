"""整工具结果复用：输入完全没变时，直接取上一轮的扫描结果。

热缓存下，Claude、Codex 这类按文件签名增量解析的工具，文件没变时仍要每轮重做去重、逐日聚合、账本对账，
占一次刷新的大半 CPU。这里把扫描的最终结果连同“它由什么算出来”一起存下，下一轮输入完全相同就直接用。
宁可漏用，不返回旧值：
  键 = 采集器代码指纹 + 本轮价格表内容指纹 + 时区 + 今天 + 账本恢复代 + 工具给的 parts（输入文件签名、目录、规则版本……）；
  还要求账本里本工具那一段与算出结果时完全相同。
只有这一轮扫描没有改动账本（前后摘要一致）才存，否则账本里待落盘的更新会被跳过。
结果要能原样存成 JSON 再读回（含集合等的结果不存）。TOKEI_NO_SCAN_MEMO=1 整体关闭。
"""

import hashlib
import json
import os
import tempfile
import time

from . import ledger as ledger_module
from . import paths

VERSION = 1
_CODE = {}
_INCOMPLETE = []


def mark_incomplete():
    """扫描中有输入这一轮没读成功（库被锁、文件读一半）时调用：本轮结果照常返回，但不存，下一轮重读。"""
    _INCOMPLETE.append(True)


def digest(value):
    raw = json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False, default=sorted)
    return hashlib.sha1(raw.encode("utf-8")).hexdigest()


def files_digest(manifest):
    """manifest：[(路径, os.stat 结果)]（paths.walk_files 的返回）或路径列表；读不到的路径跳过。"""
    signatures = []
    for item in manifest:
        path, st = item if isinstance(item, tuple) else (item, None)
        if st is None:
            try:
                st = os.stat(path)
            except OSError:
                continue
        signatures.append((path, st.st_mtime_ns, st.st_size))
    signatures.sort()
    return digest(signatures)


def code_fingerprint():
    """采集器代码的内容指纹（每个进程算一次）：.pyz 就是文件本身，源码运行时是 collector/ 下全部 .py。
    只认内容，重装同一份代码不作废。"""
    if "value" not in _CODE:
        root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
        sha = hashlib.sha1()
        archive = root if os.path.isfile(root) else None   # 在 .pyz 里时 __file__ 位于压缩包内
        try:
            if archive is None and ".pyz" in root:
                archive = root[:root.index(".pyz") + 4]
            if archive:
                with open(archive, "rb") as handle:
                    sha.update(handle.read())
            else:
                for directory, dirs, names in os.walk(root):
                    dirs[:] = sorted(d for d in dirs if d != "__pycache__")
                    for name in sorted(names):
                        if name.endswith(".py"):
                            path = os.path.join(directory, name)
                            sha.update(os.path.relpath(path, root).encode())
                            with open(path, "rb") as handle:
                                sha.update(handle.read())
            _CODE["value"] = sha.hexdigest()[:16]
        except OSError:
            _CODE["value"] = None
    return _CODE["value"]


def price_fingerprint(book):
    """价格表内容的指纹，每个 PriceBook 实例算一次（记在实例上）。"""
    cached = getattr(book, "_memo_fingerprint", None)
    if cached is None:
        cached = digest([book.catalog, book.overrides, book.aliases, book.user_overrides, book.official])
        try:
            book._memo_fingerprint = cached
        except AttributeError:
            pass
    return cached


def _context(book, ranges):
    code = code_fingerprint()
    if code is None:
        return None
    active = ledger_module.active()
    return {"v": VERSION, "code": code, "prices": price_fingerprint(book),
            "tz": [os.environ.get("TZ"), list(time.tzname), time.timezone, time.altzone],
            "today": ranges.today.isoformat(),
            "restore": (active.data or {}).get("_restore_generation") if active else "no-ledger"}


def _ledger_digest(sections):
    active = ledger_module.active()
    if active is None:
        return "no-ledger"
    return digest([[active.stored_days(name) for name in sections], bool(active.readonly)])


def _path(tool, cache_dir):
    """带账本（主刷新）和不带账本（统计类命令、同步快照里的统计页数据）的结果分开存，免得轮流互相覆盖。"""
    mode = "ledger" if ledger_module.active() is not None else "no-ledger"
    return os.path.join(cache_dir or paths.cache_dir(), "memo", f"{tool}.{mode}.json")


def _load(path):
    try:
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def _save(path, payload):
    directory = os.path.dirname(path)
    tmp = None
    try:
        os.makedirs(directory, exist_ok=True)
        fd, tmp = tempfile.mkstemp(prefix=".memo-", suffix=".json", dir=directory)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(payload, handle, separators=(",", ":"), ensure_ascii=False)
        os.replace(tmp, path)
    except (OSError, TypeError, ValueError):
        if tmp:
            try:
                os.unlink(tmp)
            except OSError:
                pass


def _roundtrips(value):
    try:
        return json.loads(json.dumps(value, ensure_ascii=False)) == value
    except (TypeError, ValueError):
        return False


def run(tool, parts, compute, book, ranges, cache_dir=None, ledger_tools=None):
    """parts：除通用状态外本工具结果还依赖的东西（能 JSON 序列化）。compute：真正的扫描，返回结果。
    ledger_tools：结果依赖账本里哪几段（默认只有 tool 自己，Codex 还有 codex_reserve）。"""
    sections = tuple(ledger_tools or (tool,))
    if os.environ.get("TOKEI_NO_SCAN_MEMO") == "1":
        return compute()
    path = _path(tool, cache_dir)
    key = before = None
    try:
        context = _context(book, ranges)
        if context is not None:
            key = digest([context, parts])
            before = _ledger_digest(sections)
            entry = _load(path)
            if entry and entry.get("key") == key and entry.get("ledger") == before and "result" in entry:
                return entry["result"]
    except Exception:   # 记忆坏了就当没有，照常扫描
        key = None
    del _INCOMPLETE[:]
    result = compute()
    try:
        if key is not None and not _INCOMPLETE and _ledger_digest(sections) == before and _roundtrips(result):
            _save(path, {"key": key, "ledger": before, "result": result})
    except Exception:
        pass
    return result
