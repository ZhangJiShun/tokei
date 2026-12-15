"""Claude 订阅额度（5 小时、7 天、Fable 周额度）。口径见 docs/collector-spec/quota-claude.md。

额度不联网查：Claude 桌面版自己每隔几分钟请求一次 /usage，响应（zstd 压缩）留在它的 Chromium HTTP 缓存里。
App 能自己解压时把结果经环境变量 TOKEI_CLAUDE_QUOTA_JSON 传进来，优先用它；否则自己翻缓存目录。
翻缓存很费时（上万个文件），所以记住上次扫到的位置和上次命中的文件，只看变化的部分。
"""

import json
import os

from ..core import paths
from . import common

STATE_FILE = "claude_quota_cache.json"
STATE_VERSION = 3
STALE_AFTER = 1800                 # 读数超过 30 分钟算过期
FULL_SCAN_INTERVAL = 6 * 3600      # 有读数时，最多隔 6 小时全量翻一遍
RETRY_SCAN_INTERVAL = 5 * 60       # 还没读数时，每 5 分钟全量翻一遍
FILE_LIMIT = 16 * 1024 * 1024
FUTURE_SKEW = 5 * 60               # 修改时间晚于“现在 + 5 分钟”的缓存文件当作还不存在
ZSTD_MAGIC = b"\x28\xb5\x2f\xfd"
VALUE_KEYS = ("q5", "q7", "qf")
_WINDOWS = (("q5", "q5_reset", "q5_stale"), ("q7", "q7_reset", "q7_stale"), ("qf", "qf_reset", "qf_stale"))
_PASSED_KEYS = {"q5", "q5_reset", "q7", "q7_reset", "qf", "qf_reset", "q_updated", "_identity"}
_OUTPUT_KEYS = ("q5", "q5_reset", "q7", "q7_reset", "qf", "qf_reset", "q_updated",
                "q5_stale", "q7_stale", "qf_stale")


def cache_dirs():
    default = os.path.join(paths.home(), "Library", "Application Support", "Claude", "Cache", "Cache_Data")
    return paths.existing_dirs(paths.candidates("TOKEI_CLAUDE_CACHE_DIR", default))


def cache_files():
    """缓存目录里 *_0 文件（不含点开头的）→ [{path, mtime_ns, size}]，新的在前。软链接换成真实路径。"""
    found = {}
    for directory in cache_dirs():
        real_dir = os.path.realpath(directory)
        try:
            with os.scandir(directory) as scan:
                entries = [e for e in scan if e.name.endswith("_0") and not e.name.startswith(".")]
        except OSError:
            continue
        for entry in entries:
            try:
                if entry.is_symlink():
                    real = os.path.realpath(entry.path)
                    st = os.stat(real)
                else:
                    real = os.path.join(real_dir, entry.name)
                    st = entry.stat()
            except OSError:
                continue
            found[real] = {"path": real, "mtime_ns": st.st_mtime_ns, "size": st.st_size}
    return sorted(found.values(), key=lambda r: (r["mtime_ns"], r["path"]), reverse=True)


def decompress(data):
    """只用第三方 zstandard 模块（不调外部程序）；没装或解不开返回 None。"""
    try:
        import zstandard
        return zstandard.ZstdDecompressor().decompress(data, max_output_size=len(data) * 20)
    except Exception:
        return None


def _signature(record):
    return f'{record["path"]}|{record["mtime_ns"]}|{record["size"]}'


def _dict(value):
    return value if isinstance(value, dict) else {}


def _fable_limit(limits):
    """limits 里 kind 为 weekly_scoped、作用于 Fable 模型的那一条。"""
    for limit in limits if isinstance(limits, list) else ():
        if not isinstance(limit, dict) or limit.get("kind") != "weekly_scoped":
            continue
        scope = limit.get("scope") or {}
        model = (scope.get("model") or {}) if isinstance(scope, dict) else {}
        name = model.get("display_name") if isinstance(model, dict) else None
        if isinstance(name, str) and name.casefold() == "fable":
            return limit
    return {}


def read_record(record):
    """一个缓存文件 → 额度读数；不是 /usage 的响应、解不开、没有任何百分比都返回 None。"""
    if not 0 < record["size"] <= FILE_LIMIT:
        return None
    try:
        with open(record["path"], "rb") as handle:
            data = handle.read()
    except OSError:
        return None
    if b"organizations/" not in data or b"/usage" not in data:
        return None
    start = data.find(ZSTD_MAGIC)
    raw = decompress(data[start:]) if start >= 0 else None
    if not raw:
        return None
    try:
        payload = json.loads(raw)
    except Exception:
        return None
    if not isinstance(payload, dict):
        return None
    five, seven = _dict(payload.get("five_hour")), _dict(payload.get("seven_day"))
    fable = _fable_limit(payload.get("limits") or [])
    reading = {
        "q5": five.get("utilization"), "q5_reset": common.iso_epoch(five.get("resets_at")),
        "q7": seven.get("utilization"), "q7_reset": common.iso_epoch(seven.get("resets_at")),
        "qf": fable.get("percent"), "qf_reset": common.iso_epoch(fable.get("resets_at")),
        "q_updated": int(record["mtime_ns"] // 1_000_000_000),
    }
    return reading if any(reading[key] is not None for key in VALUE_KEYS) else None


def with_freshness(snapshot, now):
    """给每个窗口标过期：读数太旧（或时间在未来 5 分钟以上），或这个窗口已经过了重置时间。"""
    if not isinstance(snapshot, dict):
        return {}
    now = int(now)
    result = dict(snapshot)
    try:
        updated = int(result.get("q_updated"))
    except (TypeError, ValueError):
        updated = 0
    age = now - updated
    source_stale = updated <= 0 or age > STALE_AFTER or age < -300
    for value_key, reset_key, stale_key in _WINDOWS:
        reset = result.get(reset_key)
        try:
            reset_passed = reset is not None and int(reset) <= now
        except (TypeError, ValueError):
            reset_passed = False
        result[stale_key] = bool(result.get(value_key) is not None and (source_stale or reset_passed))
    return result


def from_environment(ctx):
    """App 解好的读数（只收百分比、重置时间、读数时间和账户指纹）。"""
    raw = ctx.env.get("TOKEI_CLAUDE_QUOTA_JSON")
    if not raw:
        return None
    try:
        payload = json.loads(raw)
    except (TypeError, ValueError):
        return None
    if not isinstance(payload, dict):
        return None
    snapshot = {key: payload[key] for key in _PASSED_KEYS if key in payload}
    if not any(snapshot.get(key) is not None for key in VALUE_KEYS):
        return None
    return with_freshness(snapshot, ctx.now())


def _load_state():
    """→ (状态, 能否写回)。文件坏了不能写回：不拿空状态盖掉它。"""
    empty = {"version": STATE_VERSION}
    try:
        with open(common.state_path(STATE_FILE), "r", encoding="utf-8") as handle:
            state = json.load(handle)
    except FileNotFoundError:
        return empty, True
    except (OSError, ValueError, RecursionError, TypeError):
        return empty, False
    if not isinstance(state, dict) or state.get("version") != STATE_VERSION:
        return empty, True
    return state, True


def from_cache_files(now):
    """翻 Chromium 缓存找最新的 /usage 响应，按“变化的文件 → 上次命中的文件 → 到期才全量”的顺序。"""
    now = int(now)
    horizon = (now + FUTURE_SKEW) * 1_000_000_000
    records = [r for r in cache_files() if r["mtime_ns"] <= horizon]
    by_path = {r["path"]: r for r in records}
    original, writable = _load_state()
    state = dict(original)
    first_run = "scan_mtime_ns" not in state
    snapshot = state.get("snapshot") if isinstance(state.get("snapshot"), dict) else None
    candidate = state.get("candidate") if isinstance(state.get("candidate"), dict) else None
    watermark = int(state.get("scan_mtime_ns") or -1)
    boundary = set(state.get("scan_boundary") or [])
    looked = set()

    def look(record):
        looked.add(record["path"])
        reading = read_record(record)
        return (record, reading) if reading else None

    # 1. 上次扫描之后新出现或改过的文件，新的先看
    found = None
    for record in records:
        if record["mtime_ns"] > watermark or (record["mtime_ns"] == watermark
                                              and _signature(record) not in boundary):
            found = look(record)
            if found:
                break

    # 2. 上次命中的文件变了就再看一次；不在了或变了却读不出来，说明它失效了
    candidate_gone = False
    if found is None and candidate:
        current = by_path.get(candidate.get("path"))
        if current is None:
            candidate_gone = True
        elif current.get("mtime_ns") != candidate.get("mtime_ns") or current.get("size") != candidate.get("size"):
            if current["path"] in looked:
                candidate_gone = True
            else:
                found = look(current)
                candidate_gone = found is None

    # 3. 到期（或命中文件失效）才全量翻一遍
    if first_run:
        state["last_full_scan"] = now
    interval = RETRY_SCAN_INTERVAL if snapshot is None else FULL_SCAN_INTERVAL
    if found is None and (candidate_gone or now - int(state.get("last_full_scan") or 0) >= interval):
        for record in records:
            if record["path"] not in looked:
                found = look(record)
                if found:
                    break
        state["last_full_scan"] = now

    if found:
        record, snapshot = found
        state["candidate"] = {"path": record["path"], "mtime_ns": record["mtime_ns"], "size": record["size"]}
        state["snapshot"] = snapshot
    elif candidate_gone:
        state.pop("candidate", None)

    newest = records[0]["mtime_ns"] if records else -1
    state["scan_mtime_ns"] = newest
    state["scan_boundary"] = [_signature(r) for r in records if r["mtime_ns"] == newest]
    state["version"] = STATE_VERSION
    if writable and state != original:
        path = common.state_path(STATE_FILE)
        try:
            common.write_json(path, state)
            os.chmod(path, 0o600)
        except Exception:
            pass
    return with_freshness(snapshot, now)


def fetch(ctx):
    if ctx.local_only:
        return {}
    return from_environment(ctx) or from_cache_files(ctx.now())


def place(result, plan):
    target = result.get("claude")
    if not isinstance(target, dict):
        target = result["claude"] = {}
    for key in _OUTPUT_KEYS:
        target[key] = plan.get(key)
    identity = plan.get("_identity")
    if isinstance(identity, str) and len(identity) == 64:
        result.setdefault("quota_identity", {})["claude"] = identity
