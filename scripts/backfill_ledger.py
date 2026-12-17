#! /usr/bin/env python3
"""用 ~/.tokei/sync 的 git 提交历史，补全 Claude 的逐日用量账本。

同步快照每小时提交一次，快照里 claude.ranges.today / yesterday 带着当天完整的
Token 和分模型明细，逐个提交翻出来就能还原每一天（同一天取总量最大的那份）。
提交历史覆盖不到的更早日子，用历史峰值快照的累计量减去已还原的部分，得到「残差」，
再按该快照 _dashboard.daily 里每天的成本占比摊回去，模型构成按同期整体比例拆。

用法：
  python3 scripts/backfill_ledger.py <设备>.json            只预览，不写任何文件
  python3 scripts/backfill_ledger.py <设备>.json --apply    合并进本机 ~/.tokei/ledger.json
  python3 scripts/backfill_ledger.py <设备>.json --out 文件  导出成账本文件，拿去其他设备用"""
import fcntl
import json, os, subprocess, sys
import tempfile
import time
from datetime import datetime, timedelta

SYNC_REPO = os.path.expanduser("~/.tokei/sync")
LEDGER_PATH = os.path.expanduser("~/.tokei/ledger.json")
USAGE_KEYS = ("in", "out", "cr", "cw")


def day_total(day):
    return sum(float(day.get(k, 0) or 0) for k in USAGE_KEYS)


def claude_ranges(snapshot):
    return (snapshot.get("claude") or {}).get("ranges") or {}


def read_ledger_for_merge(path):
    """账本不存在才从空账本起步；文件在但读不出来就返回错误，绝不覆盖原件。"""
    try:
        with open(path, encoding="utf-8") as handle:
            ledger = json.load(handle)
    except FileNotFoundError:
        return {"v": 1, "tools": {}}, None
    except (OSError, ValueError) as error:
        return None, f"{type(error).__name__}: {error}"
    if (not isinstance(ledger, dict) or ledger.get("v") != 1
            or not isinstance(ledger.get("tools", {}), dict)):
        return None, "账本格式不认识"
    return ledger, None


def show_at_commit(rev, path):
    shown = subprocess.run(["git", "-C", SYNC_REPO, "show", f"{rev}:{path}"],
                           capture_output=True, text=True)
    try:
        parsed = json.loads(shown.stdout) if shown.returncode == 0 else None
    except ValueError:
        parsed = None
    return parsed


def extract_range(snapshot, key):
    """取出快照里某个范围的 Token / 成本 / 分模型明细；没有用量返回 None。"""
    block = claude_ranges(snapshot).get(key) or {}
    if day_total(block) > 0:
        day = {k: int(block.get(k, 0) or 0) for k in USAGE_KEYS}
        day["cost"] = float(block.get("cost", 0) or 0)
        per_model = {}
        for item in block.get("models") or []:
            name = item.get("name")
            if not name:
                continue
            per_model[name] = {k: int(item.get(k, 0) or 0) for k in USAGE_KEYS}
            per_model[name]["cost"] = float(item.get("cost", 0) or 0)
        if per_model:
            day["models"] = per_model
        return day
    return None


def list_commits(device_file):
    """该设备文件的所有提交，从旧到新：[(哈希, 时间戳)]。"""
    log = subprocess.run(
        ["git", "-C", SYNC_REPO, "log", "--reverse", "--format=%H %ct", "--", device_file],
        capture_output=True, text=True).stdout
    pairs = [line.split() for line in log.splitlines()]
    return [(rev, int(stamp)) for rev, stamp in (p for p in pairs if len(p) == 2)]


def replay_commits(device_file, commits):
    """逐个提交还原每日用量；返回 (日期 → 当天数据, 累计量最大的快照信息)。"""
    days = {}
    peak = {"total": 0.0, "snapshot": None, "date": None}

    def keep_larger(date_key, candidate):
        if candidate is not None and (date_key not in days
                                      or day_total(candidate) > day_total(days[date_key])):
            days[date_key] = candidate

    for index, (rev, stamp) in enumerate(commits):
        snapshot = show_at_commit(rev, device_file)
        if not snapshot:
            continue  # 这个提交里读不出快照，跳过
        commit_day = datetime.fromtimestamp(stamp).date()
        keep_larger(commit_day.isoformat(), extract_range(snapshot, "today"))
        keep_larger((commit_day - timedelta(days=1)).isoformat(),
                    extract_range(snapshot, "yesterday"))
        ranges = claude_ranges(snapshot)
        cumulative = day_total(ranges.get("all") or ranges.get("year") or {})
        if cumulative > peak["total"]:
            peak = {"total": cumulative, "snapshot": snapshot, "date": commit_day}
        if index % 500 == 0:
            print(f"  进度 {index}/{len(commits)}")
    return days, peak


def known_days(days, export_only):
    """已经确定的天：本机应用时 = 本机账本 ∪ 还原结果；导出给别的设备时只用还原结果。"""
    try:
        if export_only:
            raise KeyError("只导出：不读本机账本")
        with open(LEDGER_PATH) as handle:
            existing = json.load(handle)["tools"].get("claude", {})
    except (OSError, ValueError, KeyError):
        existing = {}
    merged = {}
    for source in (existing, days):
        for date_key, day in source.items():
            if date_key not in merged or day_total(day) > day_total(merged[date_key]):
                merged[date_key] = day
    return merged


def spread_residual(days, peak, known):
    """把提交历史之前的用量按成本占比摊到更早的日子，写进 days。"""
    if peak["snapshot"] is None:
        return
    first_known = min(known, default=None)
    covered = sum(day_total(day) for date_key, day in known.items()
                  if date_key <= peak["date"].isoformat())
    residual = peak["total"] - covered
    if residual <= 1e6:
        return
    snapshot = peak["snapshot"]
    daily = (snapshot.get("_dashboard") or {}).get("daily") or []
    earlier = [(row["date"], float(row.get("claude", 0) or 0)) for row in daily
               if row.get("date", "") < (first_known or "9999")
               and float(row.get("claude", 0) or 0) > 0]
    cost_sum = sum(cost for _, cost in earlier)
    all_range = claude_ranges(snapshot).get("all") or {}
    field_ratio = {k: (all_range.get(k, 0) or 0) / max(peak["total"], 1) for k in USAGE_KEYS}

    rebuilt = {}
    for day in days.values():
        for name, usage in (day.get("models") or {}).items():
            bucket = rebuilt.setdefault(name, dict.fromkeys(USAGE_KEYS, 0))
            for k in USAGE_KEYS:
                bucket[k] += usage.get(k, 0)
    leftover_models = {}
    for name, usage in ((extract_range(snapshot, "all") or {}).get("models") or {}).items():
        gap = {k: max(usage.get(k, 0) - rebuilt.get(name, {}).get(k, 0), 0) for k in USAGE_KEYS}
        if sum(gap.values()) > 0:
            gap["cost"] = max(usage.get("cost", 0.0), 0.0)
            leftover_models[name] = gap

    print(f"残差(提交历史之前,{len(earlier)} 天按成本分摊): {residual/1e8:.1f}亿")
    for date_key, cost in earlier:
        share = cost / cost_sum if cost_sum else 1.0 / max(len(earlier), 1)
        entry = {k: int(residual * field_ratio[k] * share) for k in USAGE_KEYS}
        entry["cost"] = round(cost, 4)
        entry["models"] = {
            name: {**{k: int(usage[k] * share) for k in USAGE_KEYS},
                   "cost": round(usage["cost"] * share, 4)}
            for name, usage in leftover_models.items()}
        if date_key not in days or day_total(entry) > day_total(days[date_key]):
            days[date_key] = entry


def write_atomic(ledger, target):
    folder = os.path.dirname(target)
    tmp_path = None
    try:  # 先写临时文件再整体替换，写到一半出错也不会损坏原账本
        with tempfile.NamedTemporaryFile(
                mode="w", dir=folder or ".", prefix=os.path.basename(target) + ".",
                suffix=".tmp", delete=False, encoding="utf-8") as handle:
            tmp_path = handle.name
            json.dump(ledger, handle, separators=(",", ":"))
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp_path, target)
        tmp_path = None
    finally:
        if tmp_path and os.path.exists(tmp_path):
            try:
                os.unlink(tmp_path)
            except OSError:
                pass


def lock_ledger(lock_fd):
    """5 秒内抢到账本锁返回 True，否则 False。"""
    deadline = time.monotonic() + 5.0
    delay = 0.05
    while True:
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return True
        except (BlockingIOError, InterruptedError):
            if time.monotonic() >= deadline:
                return False
            time.sleep(delay)
            delay = min(delay * 2, 0.25)


def merge_into_local_ledger(days):
    folder = os.path.dirname(LEDGER_PATH)
    if folder:
        os.makedirs(folder, mode=0o700, exist_ok=True)
    lock_fd = os.open(f"{LEDGER_PATH}.lock", os.O_CREAT | os.O_RDWR, 0o600)
    locked = False
    try:
        locked = lock_ledger(lock_fd)
        if not locked:
            print(f"获取账本锁超时({LEDGER_PATH}.lock),放弃写入", file=sys.stderr)
            return 1
        ledger, error = read_ledger_for_merge(LEDGER_PATH)
        if error:
            print(f"账本读取失败,已停止回填且未改动原文件: {error}", file=sys.stderr)
            return 1
        stored = ledger.setdefault("tools", {}).setdefault("claude", {})
        updated = 0
        for date_key, day in days.items():
            kept = stored.get(date_key)
            if kept is None or day_total(day) > day_total(kept):
                stored[date_key] = day
                updated += 1
        write_atomic(ledger, LEDGER_PATH)
        print(f"已合并进 {LEDGER_PATH}: 更新 {updated} 天")
        return 0
    finally:
        if locked:
            try:
                fcntl.flock(lock_fd, fcntl.LOCK_UN)
            except OSError:
                pass
        os.close(lock_fd)


def main():
    args = sys.argv[1:]
    if not args:
        print(__doc__)
        return 1
    device_file = args[0]
    out_path = args[args.index("--out") + 1] if "--out" in args else None

    commits = list_commits(device_file)
    if not commits:
        print(f"没有找到 {device_file} 的提交历史")
        return 1
    print(f"提交数: {len(commits)}  时间范围: "
          f"{datetime.fromtimestamp(commits[0][1]).date()} → "
          f"{datetime.fromtimestamp(commits[-1][1]).date()}")

    days, peak = replay_commits(device_file, commits)
    print(f"重建天数: {len(days)}  重建总量: {sum(day_total(d) for d in days.values())/1e8:.1f}亿")
    print(f"历史峰值累计: {peak['total']/1e8:.1f}亿 @ {peak['date']}")
    spread_residual(days, peak, known_days(days, export_only=bool(out_path)))
    print(f"回填后总量: {sum(day_total(d) for d in days.values())/1e8:.1f}亿  天数: {len(days)}")

    if out_path:
        with open(out_path, "w") as handle:
            json.dump({"v": 1, "tools": {"claude": days}}, handle, separators=(",", ":"))
        print(f"已写出: {out_path}(拷贝到目标设备 ~/.tokei/ledger.json,"
              f"若目标已有账本请先合并)")
        return 0
    if "--apply" not in args:
        print("dry-run 完成。加 --apply 合并进本机账本,或 --out <file> 导出")
        return 0
    return merge_into_local_ledger(days)


if __name__ == '__main__':
    raise SystemExit(main())
