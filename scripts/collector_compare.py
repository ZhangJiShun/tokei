#!/usr/bin/env python3
"""在本机真实日志上分别跑旧采集脚本 usage.30s.py 和新采集器 collector/，逐字段比较 Claude、Codex 的结果。

用法：
    python3 scripts/collector_compare.py            # 两边都冷启动跑一遍，打印对比
    python3 scripts/collector_compare.py --keep 目录  # 同时把两边的原始输出留在这个目录

比较内容：今天 / 昨天 / 本周 / 上周 / 本月 / 今年 / 全部 七个范围的全部字段（token、成本、会话数、
模型行、速度统计），逐日逐模型明细，以及由逐日明细算出的近 7 天 / 近 30 天合计。

两边读同一份日志快照：会话日志一直在被写（包括正在用的会话），先后跑两次读到的内容不同，
所以先用 APFS 克隆（cp -c，瞬间完成、不占额外空间）把 ~/.claude/projects、~/.codex/sessions、
~/.codex/archived_sessions 和价格文件拷进临时 HOME，两边都把 HOME 指向它。

两边互不干扰：
- 旧脚本在子进程里以模块方式载入，扫描缓存放临时目录；账本（日志被清理后保留历史的那份记录）
  换成临时空文件，并截下它“对账前”的逐日数据——新采集器这一批不做账本，比的是现存日志算出的数；
  其他工具的扫描、联网查额度、账户信息都关掉。
- 新采集器用临时缓存目录冷启动，再用同一缓存热启动跑一遍，热启动结果也必须一致。
浮点成本因相加顺序可能有 1e-12 量级的尾差，单列统计；超过 1e-9（相对）算不同。
数值相等但一边是 0、一边是 0.0 的也单列（旧脚本账本合并时 `0.0 or 0` 会把 0.0 变成整数 0）。

额度来源另走一条路（--quotas）：额度是联网实时数据，两次请求结果会变，所以不读线上，而是让新旧两边
对 tests/collector/fixtures/quotas/ 下录好的样本各算一遍（时间冻结、请求和命令按样本应答），
逐字段比较返回值、发出的请求、跑过的命令和写下的状态文件。做法见 tests/collector/quota_replay.py。
    python3 scripts/collector_compare.py --quotas                 # 全部样本
    python3 scripts/collector_compare.py --quotas zed             # 只比某个来源
    python3 scripts/collector_compare.py --quotas --write-golden  # 同时把旧脚本结果写成 expected.json
"""

import argparse
import copy
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
from datetime import date, timedelta

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OLD_SCRIPT = os.path.join(REPO, "usage.30s.py")
TOOLS = ("claude", "codex")
RANGES = ("today", "yesterday", "week", "last_week", "month", "year", "all")
# 只在旧脚本账本里有用、这一批不输出的逐日字段
OLD_ONLY_DAY_FIELDS = {"projects", "hours", "model_hours"}
REL_TOL = 1e-9
SNAPSHOT_DIRS = (os.path.join(".claude", "projects"), os.path.join(".codex", "sessions"),
                 os.path.join(".codex", "archived_sessions"))
SNAPSHOT_FILES = tuple(os.path.join(".tokei", name) for name in
                       ("pricing.json", "pricing_overrides.json", "pricing_official.json"))


# ---------------------------------------------------------------- 子进程：跑旧脚本

def run_old(out_path, work_dir):
    os.environ["TOKEI_CACHE_DIR"] = os.path.join(work_dir, "old-cache")
    os.environ["TOKEI_NO_SCAN_MEMO"] = "1"
    os.environ["TOKEI_CODEX_LIVE_QUOTA"] = "0"
    spec = importlib.util.spec_from_file_location("tokei_old_collector", OLD_SCRIPT)
    old = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(old)

    old._LEDGER_FILE = os.path.join(work_dir, "ledger.json")
    old._LEDGER_CACHE.update(data=None, dirty=False, urgent=False, readonly=False)
    captured = {}

    def capture_live_days(tool, live_days, source_days=None):
        captured[tool] = copy.deepcopy(live_days)
        return live_days

    old.ledger_reconcile = capture_live_days
    core_seen = {}
    real_core = old._codex_core_scan_tracked

    def capture_core(*args, **kwargs):
        core = real_core(*args, **kwargs)
        core_seen["core"] = core
        return core

    old._codex_core_scan_tracked = capture_core
    old._codex_account_info = lambda *args, **kwargs: None
    old._write_configured_sync_snapshot = lambda *args, **kwargs: None

    def disabled(*args, **kwargs):
        raise RuntimeError("disabled for comparison")

    for name in dir(old):
        if name.startswith("scan_") and name not in ("scan_claude", "scan_codex") and callable(getattr(old, name)):
            setattr(old, name, disabled)

    result = old.compute(local_only=True)
    errors = {k: v for k, v in (result.get("errors") or {}).items() if k in TOOLS}
    payload = {
        "today": old.range_bounds()["today"].date().isoformat(),
        "errors": errors,
        "claude": {"ranges": result["claude"]["ranges"], "days": captured.get("claude", {}),
                   "session_name": result["claude"]["session_name"],
                   "session_total": result["claude"]["session_total"]},
        "codex": {"ranges": result["codex"]["ranges"],
                  "reserve_ranges": result["codex"]["reserve_ranges"],
                  "days": captured.get("codex", {}), "reserve_days": captured.get("codex_reserve", {})},
    }
    core = core_seen.get("core") or {}

    def reading(limits_key, ts_key):
        return [core.get(ts_key), core.get(limits_key)] if core.get(ts_key) else None

    payload["codex_quota_inputs"] = {
        "limits": {slot: value for slot, value in (
            ("codex", reading("latest_limits", "latest_ts")), ("any", reading("g_limits", "g_ts")),
            ("reserve", reading("reserve_limits", "reserve_ts"))) if value},
        "days": {"main": core.get("days", {}), "reserve": core.get("reserve_days", {})},
    }
    with open(out_path, "w", encoding="utf-8") as handle:
        json.dump(payload, handle, ensure_ascii=False, default=sorted)


def new_codex_quota_inputs(cache_dir):
    """新采集器给 Codex 额度的中间数据（日志里最新的额度读数、逐日逐小时用量）；输出里不带，只能在进程内取。"""
    sys.path.insert(0, REPO)
    from collector.core.pricing import PriceBook
    from collector.core.timeutil import Ranges
    from collector.tools import codex

    return codex.scan(PriceBook(), Ranges(), cache_dir=cache_dir).get("_quota_inputs") or {}


def compare_codex_quota_inputs(old, new):
    """旧脚本没有小时分布的日子（老账本条目）按整天算；新的一律有，所以只在旧的有 hours 时比 hours。"""
    old_days = {name: {day: dict(values) for day, values in days.items()}
                for name, days in (old.get("days") or {}).items()}
    new_days = {name: {day: {k: v for k, v in values.items() if k != "hours" or "hours" in old_days.get(name, {}).get(day, {})}
                       for day, values in days.items() if values.get("in") or values.get("out") or day in old_days.get(name, {})}
                for name, days in (new.get("days") or {}).items()}
    diff = Diff()
    diff.compare(old.get("limits") or {}, new.get("limits") or {}, "codex额度读数")
    diff.compare(old_days, new_days, "codex额度逐日")
    print(f"\n== codex 额度中间数据（日志里的额度读数、逐日逐小时用量）==")
    for slot in ("codex", "any", "reserve"):
        a, b = (old.get("limits") or {}).get(slot), (new.get("limits") or {}).get(slot)
        print(f"  {slot:<8} 旧 {a[0] if a else '无'} / 新 {b[0] if b else '无'}")
    print(f"  逐日 主账 {len(old_days.get('main', {}))} 天、Reserve {len(old_days.get('reserve', {}))} 天；"
          f"字段相同 {diff.exact}，不同 {len(diff.problems)}")
    for line in diff.problems[:20]:
        print(f"    ✗ {line}")
    return not diff.problems


# ---------------------------------------------------------------- 子进程：跑新采集器

def run_new(out_path, cache_dir, entry):
    command = [sys.executable] + entry + ["--tools", ",".join(TOOLS), "--with-days",
                                          "--cache-dir", cache_dir]
    with open(out_path, "w", encoding="utf-8") as handle:
        subprocess.run(command, check=True, stdout=handle, cwd=REPO)
    with open(out_path, "r", encoding="utf-8") as handle:
        data = json.load(handle)
    data["today"] = data.get("_meta", {}).get("today")
    return data


# ---------------------------------------------------------------- 比较

class Diff:
    def __init__(self):
        self.exact = 0
        self.float_tail = 0
        self.type_only = 0
        self.max_float = 0.0
        self.problems = []

    def compare(self, old, new, where):
        if isinstance(old, dict) and isinstance(new, dict):
            for key in sorted(set(old) | set(new), key=str):
                if key not in new:
                    self.problems.append(f"{where}.{key}: 新采集器缺这一项（旧值 {_short(old[key])}）")
                elif key not in old:
                    self.problems.append(f"{where}.{key}: 新采集器多出这一项（新值 {_short(new[key])}）")
                else:
                    self.compare(old[key], new[key], f"{where}.{key}")
            return
        if isinstance(old, list) and isinstance(new, list):
            if len(old) != len(new):
                self.problems.append(f"{where}: 条数不同 旧 {len(old)} / 新 {len(new)}")
            for index, (a, b) in enumerate(zip(old, new)):
                self.compare(a, b, f"{where}[{index}]")
            return
        if old == new and type(old) is type(new):
            self.exact += 1
            return
        numbers = (int, float)
        if (isinstance(old, numbers) and isinstance(new, numbers)
                and not isinstance(old, bool) and not isinstance(new, bool)):
            if old == new:
                self.type_only += 1
                return
            gap = abs(old - new)
            if gap <= REL_TOL * max(1.0, abs(old), abs(new)):
                self.float_tail += 1
                self.max_float = max(self.max_float, gap)
                return
        self.problems.append(f"{where}: 旧 {_short(old)} / 新 {_short(new)}")


def _short(value):
    text = json.dumps(value, ensure_ascii=False, default=str)
    return text if len(text) <= 160 else text[:157] + "..."


def _clean_old_days(days):
    return {day: {k: v for k, v in values.items() if k not in OLD_ONLY_DAY_FIELDS}
            for day, values in days.items()}


def rolling(days, today, span, fields):
    start = (date.fromisoformat(today) - timedelta(days=span - 1)).isoformat()
    totals = dict.fromkeys(fields, 0)
    for day, values in days.items():
        if start <= day <= today:
            for field in fields:
                totals[field] += values.get(field, 0)
    return totals


def compare_tool(tool, old, new, today):
    diff = Diff()
    for section in ("ranges", "reserve_ranges"):
        if section in old:
            diff.compare(old[section], new.get(section), f"{tool}.{section}")
    for section in ("days", "reserve_days"):
        if section in old:
            diff.compare(_clean_old_days(old[section]), new.get(section, {}), f"{tool}.{section}")
    for field in ("session_name", "session_total"):
        if field in old:
            diff.compare(old[field], new.get(field), f"{tool}.{field}")
    fields = ("in", "out", "cr", "cw", "cost") if tool == "claude" else ("in", "cached", "out", "reason", "cost")
    windows = {}
    for span in (7, 30):
        a = rolling(old.get("days", {}), today, span, fields)
        b = rolling(new.get("days", {}), today, span, fields)
        diff.compare(a, b, f"{tool}.近{span}天")
        windows[span] = (a, b)
    return diff, windows


def _tokens(totals):
    return sum(v for k, v in totals.items() if k != "cost")


def report(old_all, new_all, warm_all):
    ok = True
    today = old_all["today"]
    print(f"对比日期：{today}（本机时区）")
    if new_all["today"] != today:
        print(f"⚠ 两边跑的日期不同（新：{new_all['today']}），请重跑")
        return False
    for tool in TOOLS:
        print(f"\n== {tool} ==")
        if old_all["errors"].get(tool) or new_all.get("errors", {}).get(tool):
            print(f"  出错：旧 {old_all['errors'].get(tool)} / 新 {new_all.get('errors', {}).get(tool)}")
            ok = False
            continue
        old, new = old_all[tool], new_all[tool]
        diff, windows = compare_tool(tool, old, new, today)
        for key in ("today", "week", "month", "all"):
            a, b = old["ranges"][key], new["ranges"][key]
            tokens_a = sum(a.get(k, 0) for k in ("in", "out", "cr", "cw", "cached"))
            tokens_b = sum(b.get(k, 0) for k in ("in", "out", "cr", "cw", "cached"))
            print(f"  {key:<6} token 旧 {tokens_a:>15,} 新 {tokens_b:>15,}   成本 旧 ${a['cost']:>12,.4f} 新 ${b['cost']:>12,.4f}")
        for span, (a, b) in windows.items():
            print(f"  近{span:<2}天 token 旧 {_tokens(a):>15,} 新 {_tokens(b):>15,}   成本 旧 ${a['cost']:>12,.4f} 新 ${b['cost']:>12,.4f}")
        print(f"  逐日 {len(old.get('days', {}))} 天；字段比较：完全相同 {diff.exact}，"
              f"仅 0/0.0 写法不同 {diff.type_only}，浮点尾差 {diff.float_tail}（最大 {diff.max_float:.3g}），"
              f"不同 {len(diff.problems)}")
        for line in diff.problems[:40]:
            print(f"    ✗ {line}")
        if len(diff.problems) > 40:
            print(f"    …… 另有 {len(diff.problems) - 40} 处")
        ok = ok and not diff.problems
        warm = Diff()
        warm.compare(new, warm_all[tool], f"{tool}(热缓存)")
        if warm.problems or warm.float_tail or warm.type_only:
            print(f"  热缓存与冷启动不一致：{len(warm.problems)} 处不同，{warm.float_tail} 处浮点尾差")
            for line in warm.problems[:10]:
                print(f"    ✗ {line}")
            ok = False
        else:
            print("  热缓存重跑：与冷启动完全一致")
    print("\n结论：" + ("零差异 ✓" if ok else "有差异 ✗"))
    return ok


def make_snapshot(home):
    """把日志和价格文件克隆进临时 HOME（保留修改时间，“当前会话”按修改时间挑）。"""
    real_home = os.path.expanduser("~")
    for relative in SNAPSHOT_DIRS:
        source = os.path.join(real_home, relative)
        if os.path.isdir(source):
            target = os.path.join(home, relative)
            os.makedirs(os.path.dirname(target), exist_ok=True)
            subprocess.run(["cp", "-cRp", source, target], check=True)
    for relative in SNAPSHOT_FILES:
        source = os.path.join(real_home, relative)
        if os.path.isfile(source):
            os.makedirs(os.path.dirname(os.path.join(home, relative)), exist_ok=True)
            shutil.copy2(source, os.path.join(home, relative))


def compare_quotas(source=None, write_golden=False):
    sys.path.insert(0, os.path.join(REPO, "tests", "collector"))
    sys.path.insert(0, REPO)
    import quota_replay

    dirs = quota_replay.case_dirs(source or None)
    if not dirs:
        print("没有找到额度样本")
        return 1
    failed = 0
    for case_dir in dirs:
        case = quota_replay.load_case(case_dir)
        old = quota_replay.run_old(case)
        new = quota_replay.run_new(case)
        diffs = quota_replay.differences(old, new, case["_name"])
        golden = quota_replay.load_expected(case_dir)
        golden_diffs = [] if golden is None else quota_replay.differences(golden, old, "expected→旧")
        mark = "✓" if not diffs else "✗"
        note = "" if golden is None or not golden_diffs else f"（旧脚本结果与 expected.json 有 {len(golden_diffs)} 处不同）"
        print(f"{mark} {case['_name']}：请求 {len(old['requests'])} 次、命令 {len(old['commands'])} 次、"
              f"状态文件 {len(old['state'])} 个，不同 {len(diffs)} 处{note}")
        for line in diffs[:40]:
            print(f"    ✗ {line}")
        failed += bool(diffs)
        if write_golden:
            with open(os.path.join(case_dir, "expected.json"), "w", encoding="utf-8") as handle:
                json.dump(old, handle, ensure_ascii=False, indent=1, sort_keys=True)
                handle.write("\n")
    print(f"\n结论：{len(dirs)} 份样本，" + ("全部零差异 ✓" if not failed else f"{failed} 份有差异 ✗"))
    return 0 if not failed else 1


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--quotas", nargs="?", const="", metavar="来源",
                        help="比额度来源（对录好的样本回放；可只给一个来源名）")
    parser.add_argument("--write-golden", action="store_true",
                        help="与 --quotas 一起用：把旧脚本结果写成各样本的 expected.json")
    parser.add_argument("--keep", help="把两边的原始输出留在这个目录")
    parser.add_argument("--pyz", help="用打好的 tokei-collector.pyz 跑新采集器（默认直接跑源码）")
    parser.add_argument("--live", action="store_true",
                        help="不拍快照，直接读真实日志（日志在被写时两边结果可能对不上）")
    parser.add_argument("--run-old", nargs=2, metavar=("OUT", "WORK"), help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.run_old:
        run_old(*args.run_old)
        return 0
    if args.quotas is not None:
        return compare_quotas(args.quotas, args.write_golden)

    work = tempfile.mkdtemp(prefix="tokei-compare-")
    try:
        if not args.live:
            home = os.path.join(work, "home")
            make_snapshot(home)
            os.environ["HOME"] = home
            for name in ("TOKEI_CODEX_DIR", "TOKEI_CODEX_ARCHIVED_DIR", "TOKEI_HOME"):
                os.environ.pop(name, None)
        old_out = os.path.join(work, "old.json")
        subprocess.run([sys.executable, os.path.abspath(__file__), "--run-old", old_out, work],
                       check=True, cwd=REPO)
        entry = [os.path.abspath(args.pyz)] if args.pyz else ["-m", "collector"]
        cache = os.path.join(work, "new-cache")
        new = run_new(os.path.join(work, "new.json"), cache, entry)
        warm = run_new(os.path.join(work, "new-warm.json"), cache, entry)
        with open(old_out, "r", encoding="utf-8") as handle:
            old = json.load(handle)
        ok = report(old, new, warm)
        ok = compare_codex_quota_inputs(old.get("codex_quota_inputs") or {},
                                        new_codex_quota_inputs(os.path.join(work, "inputs-cache"))) and ok
        print("\n总结论：" + ("零差异 ✓" if ok else "有差异 ✗"))
        if args.keep:
            os.makedirs(args.keep, exist_ok=True)
            for name in ("old.json", "new.json", "new-warm.json"):
                shutil.copy2(os.path.join(work, name), os.path.join(args.keep, name))
        return 0 if ok else 1
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
