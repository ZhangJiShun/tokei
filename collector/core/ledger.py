"""历史账本：日志被工具清理后，已经统计过的用量不能跟着缩水。

账本是 ~/.tokei/ledger.json，格式与旧脚本完全相同（用户机器上的多年历史要原样接着用）：
    {"v": 1, "tools": {工具键: {日期: 当天记录}}, "<工具>_schema": 整数, "_restore_generation": 字符串}
当天记录是通用的 token 账（in/out/cr/cw/reason/cost/models/hours/…），带来源快照的工具另有 "_sources"：
    {来源标识(会话或文件路径的 sha256): 该来源当天的贡献}
规则、写盘时机和出错处理见 docs/collector-spec/ledger.md。

用法：采集入口 `activate(Ledger(路径))` 之后，各工具扫完实时数据调用模块级的 `reconcile()`
拿到「实时 + 账本」合并后的逐日数据；没有激活账本时 `reconcile()` 原样返回实时数据（测试和单独调用工具时不碰盘）。
"""

import copy
import hashlib
import json
import math
import os
import tempfile
import time
from datetime import date, timedelta

from . import paths

VERSION = 1
TOKEN_FIELDS = ("in", "out", "cr", "cw", "reason")
# 账本里“token 口径”的白名单字段。cached 不算：记 cached 的工具里它是 in 的子集。
_SUM_FIELDS = ("in", "out", "cr", "cw", "reason", "thoughts")
# 这些工具里 reason 是 out 的子集，不能再加一次
_REASON_IN_OUT = ("codex", "codex_reserve", "openclaw", "musecode")

# 写入 _accounting_version 的口径版本：来源快照的版本不低于它，就以本轮为准（可以变小）
CODEX_ACCOUNTING_VERSION = 7
CLAUDE_ACCOUNTING_VERSION = 2

SOURCES_RETAIN_DAYS = 45          # 更老的天只留合计，不留逐来源明细
TODAY_FLUSH_INTERVAL = 600        # 只有今天变了时，距上次落盘不到这么久先不写
BACKUP_KEEP = 3
BACKUP_MIN_INTERVAL = 3600
LOCK_WAIT_SECONDS = 60.0

# 整体迁移：qodercli 账本重建一次；这几个工具旧版按 Opus 猜价，按现价重算一次
QODERCLI_TOOLS = ("qodercli", "qodercli_cn")
QODERCLI_SCHEMA = 1
UNPRICED_COST_TOOLS = ("workbuddy", "workbuddy_ai", "pi", "qwencode")
UNPRICED_COST_SCHEMA = 3

_COUNTERS = {"in", "out", "cr", "cw", "reason", "cached", "thoughts", "tokens", "est", "calls", "tools",
             "turns", "messages", "usage_calls", "duration", "sub_agents"}
_MONEY = {"cost", "cost_cny", "credits"}


class LedgerReadError(ValueError):
    """账本读不出来：本轮只读日志，不写盘，原文件留给用户恢复。"""


# ---------------------------------------------------------------- 校验

def _bad(what):
    raise LedgerReadError(f"{what}; original preserved")


def _is_num(value):
    return type(value) in (int, float)


def _integral(value):
    if not _is_num(value) or not math.isfinite(value) or value < 0 or int(value) != value:
        _bad("Invalid ledger integer")


def _hours(values):
    if not isinstance(values, list) or len(values) != 24:
        _bad("Invalid ledger hours")
    for value in values:
        _integral(value)


def _nonneg(value, what):
    if not _is_num(value) or not math.isfinite(value) or value < 0:
        _bad(what)


def _project_bucket(bucket):
    """按项目分桶的明细：{项目: {tokens、cost…, models: {模型: 数}, sessions: [会话]}}"""
    if not isinstance(bucket, dict):
        _bad("Invalid ledger project")
    for name, item in bucket.items():
        if name == "sessions":
            if not isinstance(item, list) or any(not isinstance(x, str) for x in item):
                _bad("Invalid ledger identifiers")
        elif name == "models":
            if not isinstance(item, dict):
                _bad("Invalid ledger detail")
            for count in item.values():
                _nonneg(count, "Invalid ledger metric")
        else:
            _nonneg(item, "Invalid ledger metric")


def _record(value):
    if not isinstance(value, dict):
        _bad("Invalid ledger record")
    for key, item in value.items():
        if key.endswith("_version"):
            _integral(item)
        if key in _COUNTERS or key in _MONEY:
            _nonneg(item, "Invalid ledger metric")
            if key in _COUNTERS and key != "duration" and int(item) != item:
                _bad("Invalid ledger counter")
        if isinstance(item, (int, float)) and not isinstance(item, bool):
            if not math.isfinite(item) or item < 0:
                _bad("Invalid ledger value")
        if key in ("models", "_sources"):
            if not isinstance(item, dict):
                _bad("Invalid ledger detail")
            for child in item.values():
                _record(child)
        if key == "hours":
            _hours(item)
        if key == "model_hours":
            if not isinstance(item, dict):
                _bad("Invalid ledger model hours")
            for buckets in item.values():
                _hours(buckets)
        if key in ("projects", "sessions", "usage_sessions"):
            if key == "projects" and isinstance(item, dict):
                for bucket in item.values():
                    _project_bucket(bucket)
            elif key != "projects" and _is_num(item):
                _integral(item)
            elif not isinstance(item, list) or any(not isinstance(x, str) for x in item):
                _bad("Invalid ledger identifiers")


def validate(ledger):
    """通过返回原对象；不认识的版本、结构、数值、日期都抛 LedgerReadError。"""
    if not isinstance(ledger, dict) or type(ledger.get("v")) is not int or ledger["v"] != VERSION:
        _bad("Unsupported ledger version")
    tools = ledger.get("tools")
    if not isinstance(tools, dict):
        _bad("Invalid ledger tools")
    for key, value in ledger.items():
        if key.endswith("_schema"):
            _integral(value)
    if "_restore_generation" in ledger and not isinstance(ledger["_restore_generation"], str):
        _bad("Invalid restore generation")
    for days in tools.values():
        if not isinstance(days, dict):
            _bad("Invalid ledger days")
        for day, value in days.items():
            try:
                if date.fromisoformat(day).isoformat() != day:
                    raise ValueError(day)
            except (TypeError, ValueError):
                _bad("Invalid ledger date")
            _record(value)
    return ledger


def _no_duplicate_keys(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise LedgerReadError("Duplicate ledger key; original preserved")
        result[key] = value
    return result


def parse(text):
    return validate(json.loads(text, object_pairs_hook=_no_duplicate_keys))


# ---------------------------------------------------------------- 日记录的合并运算

def record_version(day):
    """记录的口径版本：_ledger_version 优先，其次 _cost_version。新版本整体替换旧版本，即使合计更小。"""
    if not isinstance(day, dict):
        return 0
    value = day.get("_ledger_version", day.get("_cost_version", 0))
    return int(value) if isinstance(value, (int, float)) and not isinstance(value, bool) else 0


def day_total(day):
    """不分字段的当天体量：所有数值字段相加（成本和 _ 开头的元数据除外）。"""
    return sum(float(v) for k, v in day.items()
               if isinstance(v, (int, float)) and not isinstance(v, bool)
               and k not in ("cost", "cost_cny") and not k.startswith("_"))


def token_sum(day, tool=None):
    total = 0
    for field in _SUM_FIELDS:
        if field == "reason" and tool in _REASON_IN_OUT:
            continue
        value = day.get(field)
        if isinstance(value, (int, float)) and not isinstance(value, bool):
            total += int(value)
    return total


def _perf_combine(left, right, subtract=False):
    """逐模型把请求数/输出/秒数和首字延迟直方图相加（或相减，不低于 0）。"""
    left = left if isinstance(left, dict) else {}
    right = right if isinstance(right, dict) else {}
    sign = -1 if subtract else 1
    result = {}
    for model in [*left, *(m for m in right if m not in left)]:
        a, b = left.get(model), right.get(model)
        a = a if isinstance(a, dict) else {}
        b = b if isinstance(b, dict) else {}
        stats = {}
        for field in ("o", "n"):
            stats[field] = max(int(a.get(field, 0) or 0) + sign * int(b.get(field, 0) or 0), 0)
        for field in ("en", "estimated"):
            if field in a or field in b:
                stats[field] = max(int(a.get(field, 0) or 0) + sign * int(b.get(field, 0) or 0), 0)
        stats["g"] = max(round(float(a.get("g", 0) or 0) + sign * float(b.get("g", 0) or 0), 3), 0.0)
        for key in ("th", "t"):
            hist_a, hist_b = a.get(key), b.get(key)
            if not hist_a and not hist_b:
                continue
            hist = dict(hist_a) if isinstance(hist_a, dict) else {}
            for bucket, count in (hist_b.items() if isinstance(hist_b, dict) else ()):
                hist[bucket] = hist.get(bucket, 0) + sign * count
            hist = {bucket: count for bucket, count in hist.items() if count > 0}
            if hist:
                stats[key] = hist
        result[model] = stats
    return result


def _model_hours_combine(left, right, subtract=False):
    """model_hours 是 {模型: 24 个小时数}：逐模型逐小时相加（旧脚本把它当普通列表取并集，会把数弄坏）。"""
    left = left if isinstance(left, dict) else {}
    right = right if isinstance(right, dict) else {}
    result = {}
    for model in [*left, *(m for m in right if m not in left)]:
        first = (left.get(model) or [0] * 24)[:24]
        second = (right.get(model) or [0] * 24)[:24]
        result[model] = [max(x - y, 0) if subtract else x + y for x, y in zip(first, second)]
    return result


def _normalize(value):
    """只有一边有值时的规整：集合排成列表、小时数补齐、元数据取不小于 0 的值，丢掉 _sources。"""
    result = {}
    for key, item in value.items():
        if key == "_sources":
            continue
        if key == "perf":
            result[key] = _perf_combine(item, None)
        elif key == "model_hours" and isinstance(item, dict):
            result[key] = _model_hours_combine(item, None)
        elif isinstance(item, dict):
            result[key] = _normalize(item)
        elif key.startswith("_"):
            result[key] = max(item or 0, 0)
        elif isinstance(item, (int, float)):
            result[key] = (item or 0) + 0
        elif key == "hours":
            result[key] = [x + 0 for x in (item or [0] * 24)[:24]]
        elif isinstance(item, (list, set)):
            result[key] = sorted(set(item))
        elif item is not None:
            result[key] = item
    return result


def combine(left, right, subtract=False):
    """两份日记录相加（或 left 减 right）：数值相加、模型和小时逐项加、列表取并集；元数据取较大者，不求和。"""
    if not subtract:
        if not right:
            return _normalize(left)
        if not left:
            return _normalize(right)
    result = {}
    for key in [*left, *(k for k in right if k not in left)]:
        if key == "_sources":
            continue
        a, b = left.get(key), right.get(key)
        if key == "perf":
            result[key] = _perf_combine(a, b, subtract)
        elif key == "model_hours" and isinstance(a if a is not None else b, dict):
            result[key] = _model_hours_combine(a, b, subtract)
        elif isinstance(a, dict) or isinstance(b, dict):
            result[key] = combine(a if isinstance(a, dict) else {}, b if isinstance(b, dict) else {}, subtract)
        elif key.startswith("_"):
            result[key] = max(a or 0, b or 0)
        elif isinstance(a, (int, float)) or isinstance(b, (int, float)):
            result[key] = max((a or 0) - (b or 0), 0) if subtract else (a or 0) + (b or 0)
        elif key == "hours":
            first, second = a or [0] * 24, b or [0] * 24
            result[key] = [max(x - y, 0) if subtract else x + y for x, y in zip(first, second)]
        elif isinstance(a, (list, set)) or isinstance(b, (list, set)):
            result[key] = sorted(set(a or []) - set(b or []) if subtract else set(a or []) | set(b or []))
        elif a is not None or b is not None:
            result[key] = a if subtract else b if b is not None else a
    return result


def drop_empty_perf(day):
    """“旧记录减去现有日志”剩下的余量：请求数减到 0 的速度统计没有意义。"""
    perf = day.get("perf") if isinstance(day, dict) else None
    if isinstance(perf, dict):
        kept = {m: s for m, s in perf.items() if isinstance(s, dict) and int(s.get("n", 0) or 0) > 0}
        if kept:
            day["perf"] = kept
        else:
            day.pop("perf", None)
    return day


def same(left, right, skip=()):
    """两份值是否相同；浮点允许末位误差（先减后加会差一个 ulp，不能因此认为这天变了）。"""
    if isinstance(left, dict) and isinstance(right, dict):
        return all(same(left.get(key), right.get(key))
                   for key in (left.keys() | right.keys()) if key not in skip)
    if (isinstance(left, float) or isinstance(right, float)) and \
            isinstance(left, (int, float)) and isinstance(right, (int, float)):
        return math.isclose(left, right, rel_tol=1e-9, abs_tol=1e-12)
    return left == right


def _revision(day):
    return (day.get("_accounting_version", 0), record_version(day))


def source_preferred(candidate, kept):
    """同一来源的新快照是否取代账本里的旧快照：口径更新、或口径相同且体量不小。"""
    if kept is None:
        return True
    new, old = _revision(candidate), _revision(kept)
    return new > old or (new == old and day_total(candidate) >= day_total(kept))


def codex_legacy_day(day):
    """没有来源明细的老 Codex 天：合计保留，不凭空编造归属。"""
    day = dict(day)
    inp, out = day.get("in", 0), day.get("out", 0)
    day["cached"] = min(day.get("cached", 0), inp)
    day["reason"] = min(day.get("reason", 0), out)
    expected = {"in": inp - day["cached"], "out": out, "cr": day["cached"],
                "cw": 0, "reason": day["reason"], "cost": day.get("cost", 0)}
    models = day.get("models") or {}
    if any(sum(v.get(k, 0) for v in models.values()) != expected[k] for k in TOKEN_FIELDS):
        day["models"] = {"unknown": expected} if inp + out or expected["cost"] else {}
    if sum(day.get("hours") or []) > inp + out:
        day["hours"] = [0] * 24   # 老的小时分配不可信，明确置空
    return day


def merge_sources(kept, current, tool=None):
    """账本里这一天（kept）与本轮看到的各来源快照（current）合并：
    没出现的来源保留，出现的来源替换，合计由全部来源重新相加——不是整天取大。"""
    kept = kept or {}
    sources = dict(kept.get("_sources") or {})
    if "_sources" not in kept and kept:
        live = {}
        for snapshot in current.values():
            live = combine(live, snapshot)
        # 老记录没有来源：只把「老合计减去现在看得到的」这份余量记作 legacy
        sources["legacy"] = drop_empty_perf(combine(kept, live, subtract=True))
    for source, snapshot in current.items():
        # Codex / Claude 的日志只追加不改写：仍在盘上的来源以本轮为准，可以变小或清零
        authoritative = ((tool in ("codex", "codex_reserve")
                          and snapshot.get("_accounting_version", 0) >= CODEX_ACCOUNTING_VERSION)
                         or (tool == "claude"
                             and snapshot.get("_accounting_version", 0) >= CLAUDE_ACCOUNTING_VERSION))
        if authoritative or source_preferred(snapshot, sources.get(source)):
            sources[source] = snapshot
    # 余量已被完整重建时，不再留按 token 计价的成本（修早期聚合→人民币迁移留下的孤儿美元）
    if (tool == "deepseek_harness" and "legacy" in sources and current
            and any(day.get("cost_cny", 0) > 0 for day in current.values())
            and token_sum(kept, tool) > 0 and token_sum(sources["legacy"], tool) == 0):
        legacy = sources["legacy"] = dict(sources["legacy"])
        legacy["cost"] = 0.0
        legacy["cost_cny"] = 0.0
        legacy["models"] = {}
    if tool == "codex" and "legacy" in sources:
        sources["legacy"] = codex_legacy_day(sources["legacy"])
    result = {}
    for snapshot in sources.values():
        result = combine(result, snapshot)
    result["_sources"] = sources
    return result


def source_id(identity):
    return hashlib.sha256(str(identity).encode()).hexdigest()


def reprice_unpriced(day, tool, book):
    """某天（连同各来源）：没有公开价的模型成本清零，查得到价的按 token 重算；当天合计按差额调整。
    Pi 的日志自带真实成本，只补原来是 0 的。"""
    models = day.get("models")
    if isinstance(models, dict):
        for name, usage in models.items():
            if not isinstance(usage, dict):
                continue
            old = float(usage.get("cost", 0) or 0)
            price_id = book.pricing_id(name)
            if not price_id:
                new = 0.0
            elif old > 0 and tool == "pi":
                continue
            else:
                price = book.price(price_id)
                out = usage.get("out", 0) + (usage.get("reason", 0) if tool == "qwencode" else 0)
                new = (usage.get("in", 0) * price["in"] + out * price["out"]
                       + usage.get("cr", 0) * price["cache_read"]
                       + usage.get("cw", 0) * price["cache_write"]) / 1e6
            if new != old:
                usage["cost"] = new
                day["cost"] = max(float(day.get("cost", 0) or 0) + new - old, 0.0)
    for source in (day.get("_sources") or {}).values():
        if isinstance(source, dict):
            reprice_unpriced(source, tool, book)


# ---------------------------------------------------------------- 账本本体

class Ledger:
    def __init__(self, path=None, today=None, now=None):
        self.path = os.path.abspath(path or os.path.join(paths.user_dir(), "ledger.json"))
        self._today = today
        self._now = now or time.time
        self.data = None
        self.dirty = False
        self.urgent = False
        self.readonly = False
        self.load_error = None       # 开局读不出来时的说明，对应输出里的 errors["ledger"]
        self.save_error = None

    def today(self):
        return self._today or date.today()

    # ---- 读

    def open(self):
        """载入账本。读不出来：不覆盖原文件，本轮用空账本只读，把原因留在 load_error。"""
        self.readonly = False
        self.load_error = None
        try:
            self.data = self._read_disk()
        except LedgerReadError as error:
            self.load_error = f"LedgerReadError: {error}"
            self.data = {"v": VERSION, "tools": {}}
            self.dirty = self.urgent = False
            self.readonly = True
        return self

    def _read_disk(self):
        if os.path.exists(os.path.join(os.path.dirname(self.path), "restore-pending.json")):
            raise LedgerReadError("Ledger restore unfinished; original copies preserved")
        try:
            with open(self.path, "r", encoding="utf-8") as handle:
                return parse(handle.read())
        except FileNotFoundError:
            pass
        except LedgerReadError:
            raise
        except (OSError, ValueError, RecursionError):
            raise LedgerReadError("Ledger unreadable; original preserved") from None
        # 只有账本文件不存在时，才采用本机自己的同步快照里存的账本；坏了的账本要用户明确恢复，不自愈
        adopted = self._own_snapshot_ledger()
        return adopted if adopted is not None else {"v": VERSION, "tools": {}}

    def _own_snapshot_ledger(self):
        try:
            with open(os.path.join(paths.user_dir(), "config.json"), encoding="utf-8") as handle:
                config = json.load(handle) or {}
            device = config.get("device_id")
            sync_dir = (config.get("sync_dir") or "").strip()
            if not isinstance(device, str):
                return None
            device = device.strip()
            if (not device or device in (".", "..") or len(device) > 128
                    or any(ch in "/\\\0" or ord(ch) < 32 for ch in device) or not sync_dir):
                return None
            with open(os.path.join(os.path.expanduser(sync_dir), f"{device}.json"), encoding="utf-8") as handle:
                backup = json.load(handle).get("_ledger")
            if isinstance(backup, dict) and backup.get("tools"):
                return validate(backup)
        except Exception:
            pass
        return None

    def _loaded(self):
        if self.data is None:
            self.open()
        return self.data

    # ---- 标记

    def mark_dirty(self, days=None):
        self.dirty = True
        today = self.today().isoformat()
        if days is None or any(day != today for day in days):
            self.urgent = True

    def touch(self, tool):
        """账本里要有该工具的键（暂无数据时写空占位）。"""
        try:
            tools = self._loaded().setdefault("tools", {})
            if tool not in tools:
                tools[tool] = {}
                self.mark_dirty()
        except Exception:
            pass

    def prepare_qodercli(self, tool):
        """Qoder CLI 的账本结构迁移：重建一次。"""
        data = self._loaded()
        key = f"{tool}_schema"
        if data.get(key) == QODERCLI_SCHEMA:
            return
        data.setdefault("tools", {})[tool] = {}
        data[key] = QODERCLI_SCHEMA
        self.mark_dirty()

    def prepare_unpriced(self, tool, book):
        """无单价成本迁移（只对 UNPRICED_COST_TOOLS）。其他工具（如成本是精确值的 CodeBuddy）不迁移：
        迁移标记只为这几个工具落盘，别的工具每轮都会重新“迁移”一次并把账本标脏、白写一遍。"""
        if tool not in UNPRICED_COST_TOOLS:
            return
        key = f"{tool}_unpriced_schema"
        data = self._loaded()
        if data.get(key) == UNPRICED_COST_SCHEMA:
            return
        for day in data.setdefault("tools", {}).get(tool, {}).values():
            if isinstance(day, dict):
                reprice_unpriced(day, tool, book)
        data[key] = UNPRICED_COST_SCHEMA
        self.mark_dirty()

    def unpriced_pending(self, tool):
        return self._loaded().get(f"{tool}_unpriced_schema") != UNPRICED_COST_SCHEMA

    def stored_days(self, tool):
        return self._loaded().get("tools", {}).get(tool) or {}

    # ---- 对账

    def reconcile(self, tool, live_days, source_days=None):
        """live_days={日期: 实时聚合}；source_days={来源: {日期: 该来源的贡献}}（有来源快照的工具）。
        返回 {日期: 合并后的当天}：
        - 带来源：账本里该天的来源与本轮来源逐个合并（缺席的保留、出现的替换），
        - 不带来源：实时值不小于账本值的天以实时为准并抬高账本；实时更小（日志被清）的天沿用账本；
        - 账本独有的天（日志已整体消失）原样兜底。
        纯内存操作，落盘由 flush() 统一做。"""
        data = self._loaded()
        self.touch(tool)      # 暂无数据的工具也在账本里留个空占位，表示扫描器已接入
        stored = data["tools"].setdefault(tool, {})
        changed = set()
        merged = {}
        # 日志里偶发的坏时间戳（如 2024-01-08）不入账本，免得污染永久数据
        newest = (self.today() + timedelta(days=1)).isoformat()
        if source_days is not None:
            cutoff = (self.today() - timedelta(days=SOURCES_RETAIN_DAYS)).isoformat()
            by_day = {}
            for source, days in source_days.items():
                identity = source_id(source)
                for day_key, day in days.items():
                    by_day.setdefault(day_key, {})[identity] = _normalize(day)
            for day_key in dict.fromkeys([*stored, *live_days, *by_day]):
                kept = stored.get(day_key)
                current = by_day.get(day_key, {})
                if not current:
                    value = kept if kept is not None else live_days.get(day_key, {})
                    if tool == "codex" and kept:
                        value = (merge_sources(kept, {}, tool) if "_sources" in kept else codex_legacy_day(kept))
                        if value != kept:
                            stored[day_key] = value
                            changed.add(day_key)
                    merged[day_key] = value
                    continue
                kept_sources = kept.get("_sources") if isinstance(kept, dict) else None
                if isinstance(kept_sources, dict) and all(kept_sources.get(i) == s for i, s in current.items()):
                    value = dict(kept)    # 来源一个没变：合并结果就是账本里那份
                else:
                    value = merge_sources(kept, current, tool)
                for key in ("projects", "sessions"):
                    live = live_days.get(day_key, {}).get(key)
                    if isinstance(live, (list, set)):
                        value[key] = sorted(set(value.get(key) or []) | set(live))
                merged[day_key] = value
                if "2025-01-01" <= day_key <= newest and kept != value:
                    # 过了保留期的天落盘时会裁掉 _sources，下一轮又加回来；只差这一项不算改动
                    old_day = kept is not None and day_key < cutoff and "_sources" not in kept
                    if kept is not None and same(kept, value, ("_sources",) if old_day else ()):
                        continue
                    stored[day_key] = value
                    changed.add(day_key)
            if changed:
                self.mark_dirty(changed)
            return merged
        for day_key, live in live_days.items():
            kept = stored.get(day_key)
            kept_version, live_version = record_version(kept), record_version(live)
            # OpenCode 的聚合天分不清“重新计价”和“日志被删”：全量 token 回来之前一直保留历史快照
            if tool == "opencode" and kept and token_sum(kept, tool) > token_sum(live, tool):
                merged[day_key] = kept
                continue
            if (kept and kept_version > live_version
                    or (kept and kept_version == live_version and day_total(kept) > day_total(live))):
                merged[day_key] = kept
            else:
                merged[day_key] = live
                if not ("2025-01-01" <= day_key <= newest):
                    continue
                snapshot = {k: v for k, v in live.items() if not isinstance(v, set)}
                if kept is None or not same(kept, snapshot):
                    stored[day_key] = copy.deepcopy(snapshot)
                    changed.add(day_key)
        for day_key, kept in stored.items():
            if day_key not in merged:
                merged[day_key] = kept       # 日志已整体消失的天：账本兜底
        if changed:
            self.mark_dirty(changed)
        return merged

    # ---- 写

    def flush(self):
        """把内存里的变更落盘：持锁、与磁盘最新状态逐天合并后原子写。
        写失败返回说明（输出里的 errors["ledger_write"]），其余情况返回 None。"""
        if not self.dirty or self.data is None or self.readonly:
            return None
        if not self.urgent and TODAY_FLUSH_INTERVAL > 0:
            try:
                if self._now() - os.path.getmtime(self.path) < TODAY_FLUSH_INTERVAL:
                    return None
            except OSError:
                pass
        lock_fd = None
        try:
            os.makedirs(os.path.dirname(self.path), mode=0o700, exist_ok=True)
            lock_fd = os.open(f"{self.path}.lock", os.O_CREAT | os.O_RDWR, 0o600)
            _lock(lock_fd)
        except OSError:
            if lock_fd is not None:
                os.close(lock_fd)
            return None          # 没拿到锁绝不写；保持待写，下一轮再试
        try:
            try:
                fresh = self._read_disk()
            except LedgerReadError as error:
                return f"账本写入失败,本轮历史用量未保存: LedgerReadError: {error}"
            memo = self.data
            if fresh.get("_restore_generation") != memo.get("_restore_generation"):
                self.data, self.dirty = fresh, False
                return None      # 用户确认过的恢复优先于这一轮扫描手里的旧内存
            for key, tool in _schema_keys():
                mine = int(memo.get(key, 0) or 0)
                if mine > int(fresh.get(key, 0) or 0):
                    fresh.setdefault("tools", {})[tool] = dict(memo.get("tools", {}).get(tool, {}))
                    fresh[key] = mine
            for tool, days in memo.get("tools", {}).items():
                stored = fresh["tools"].setdefault(tool, {})
                for day_key, day in days.items():
                    _merge_into_stored(stored, day_key, day, tool)
            if not self._save(fresh):
                return f"账本写入失败,本轮历史用量未保存: {self.save_error}"
            self.data, self.dirty, self.urgent = fresh, False, False
            return None
        finally:
            try:
                _unlock(lock_fd)
            except OSError:
                pass
            os.close(lock_fd)

    def _save(self, ledger):
        self.save_error = None
        tmp = None
        try:
            validate(ledger)
            self._prune_sources(ledger)
            directory = os.path.dirname(self.path)
            os.makedirs(directory, mode=0o700, exist_ok=True)
            self._rotate_backups()
            fd, tmp = tempfile.mkstemp(prefix=".ledger-", suffix=".json", dir=directory)
            with os.fdopen(fd, "w", encoding="utf-8") as handle:
                json.dump(ledger, handle, separators=(",", ":"), allow_nan=False)
                handle.flush()
                os.fsync(handle.fileno())
            os.chmod(tmp, 0o600)
            os.replace(tmp, self.path)
            return True
        except Exception as error:
            self.save_error = f"{type(error).__name__}: {error}"
            if tmp:
                try:
                    os.unlink(tmp)
                except OSError:
                    pass
            return False

    def _prune_sources(self, ledger):
        cutoff = (self.today() - timedelta(days=SOURCES_RETAIN_DAYS)).isoformat()
        for days in (ledger.get("tools") or {}).values():
            if not isinstance(days, dict):
                continue
            for day_key, day in days.items():
                if day_key < cutoff and isinstance(day, dict):
                    day.pop("_sources", None)

    def _rotate_backups(self):
        """替换前把当前可读且校验通过的旧账本轮转成 .bak.1（最新）… .bak.3；
        最新一份不到 1 小时不再轮转；备份失败不影响写盘；从不自动用备份覆盖账本。"""
        try:
            if not os.path.isfile(self.path):
                return
            now = self._now()
            newest = f"{self.path}.bak.1"
            try:
                newest_mtime = os.path.getmtime(newest)
            except OSError:
                newest_mtime = None
            if newest_mtime is not None and 0 <= now - newest_mtime < BACKUP_MIN_INTERVAL:
                return
            with open(self.path, "rb") as handle:
                raw = handle.read()
            parse(raw.decode("utf-8"))      # 损坏的账本不进备份，免得把好备份挤掉
            if newest_mtime is not None:
                with open(newest, "rb") as handle:
                    if handle.read() == raw:
                        os.utime(newest, (now, now))
                        return
            for i in range(BACKUP_KEEP - 1, 0, -1):
                source = f"{self.path}.bak.{i}"
                if os.path.exists(source):
                    os.replace(source, f"{self.path}.bak.{i + 1}")
            fd, tmp = tempfile.mkstemp(prefix=".ledger-bak-", suffix=".json", dir=os.path.dirname(self.path))
            try:
                with os.fdopen(fd, "wb") as handle:
                    handle.write(raw)
                os.chmod(tmp, 0o600)
                os.replace(tmp, newest)
            except Exception:
                try:
                    os.unlink(tmp)
                except OSError:
                    pass
                raise
        except Exception:
            return


def _schema_keys():
    return [(f"{tool}_schema", tool) for tool in QODERCLI_TOOLS] + \
           [(f"{tool}_unpriced_schema", tool) for tool in UNPRICED_COST_TOOLS]


def _merge_into_stored(stored, day_key, day, tool):
    """把内存里的一天并进磁盘上的最新状态（别的进程可能刚写过）。"""
    kept = stored.get(day_key)
    if tool == "codex" and kept and record_version(day) > record_version(kept):
        stored[day_key] = day     # 归属口径升级可能让 Codex 合计变小：整天替换，免得余量被重新造出来
    elif day.get("_sources") is not None:
        stored[day_key] = merge_sources(kept, day["_sources"], tool)
        for key in ("projects", "sessions"):
            if isinstance(day.get(key), list):
                stored[day_key][key] = sorted(set(stored[day_key].get(key) or []) | set(day[key]))
    elif tool == "opencode" and kept and token_sum(kept, tool) > token_sum(day, tool):
        return                    # 并发写入的历史快照也要保住
    elif tool == "codex" and kept and "_sources" not in kept:
        stored[day_key] = codex_legacy_day(day if source_preferred(day, kept) else kept)
    elif (kept is None or record_version(day) > record_version(kept)
          or (record_version(day) == record_version(kept) and day_total(day) >= day_total(kept))):
        stored[day_key] = day     # 总量相同也写：模型名规范化、补字段这类更新要能落盘


def _lock(fd):
    import fcntl
    deadline = time.monotonic() + LOCK_WAIT_SECONDS
    delay = 0.02
    while True:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return
        except (BlockingIOError, InterruptedError):
            if time.monotonic() >= deadline:
                raise OSError("timed out waiting for lock") from None
            time.sleep(delay)
            delay = min(delay * 2, 0.25)


def _unlock(fd):
    import fcntl
    fcntl.flock(fd, fcntl.LOCK_UN)


# ---------------------------------------------------------------- 本轮采集用的账本

_active = None


def activate(ledger):
    global _active
    _active = ledger
    return ledger


def deactivate():
    global _active
    _active = None


def active():
    return _active


def reconcile(tool, live_days, source_days=None):
    """没有激活账本时原样返回实时数据。"""
    if _active is None:
        return live_days
    return _active.reconcile(tool, live_days, source_days)
