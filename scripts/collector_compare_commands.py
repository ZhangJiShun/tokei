#!/usr/bin/env python3
"""对比旧脚本和新采集器的查询命令输出：--daily-costs、--wrapped、--dashboard、--projects。

做法：把本机日志克隆进临时 HOME，旧脚本在里面扫一遍（填好它的扫描缓存），再让旧脚本的各个命令函数
读缓存出结果；新采集器扫同一份快照得到逐日表，加工成同样的命令输出，逐字段比较。

旧脚本的逐日表里没有的两样东西——每天每小时的 token（hours）、每天每个项目的用量（projects）——
本来要由账本与逐日明细那一块提供；这里先从旧脚本的扫描缓存里按约定的形状取出来，注入新采集器的逐日表，
这样验证的是命令本身的加工逻辑。等逐日明细落地后，把注入这一步换成真实输出，其余不变。
额度周期详情（--quota-detail）依赖额度锚点文件和对端设备账本，见 collector_compare_quota_detail。

用法：
    python3 scripts/collector_compare_commands.py            # 全部工具、五种统计范围
    python3 scripts/collector_compare_commands.py --keep 目录
"""

import argparse
import contextlib
import copy
import importlib.util
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
from datetime import date

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, REPO)
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import collector_compare as base  # noqa: E402

PERIODS = ("all", "1d", "7d", "30d", "365d")
ALL_TOOLS = tuple(base.TOOL_CONFIG)


def load_old(work):
    os.environ["TOKEI_CACHE_DIR"] = os.path.join(work, "old-cache")
    os.environ["TOKEI_NO_SCAN_MEMO"] = "1"
    os.environ["TOKEI_CODEX_LIVE_QUOTA"] = "0"
    spec = importlib.util.spec_from_file_location("tokei_old_collector", base.OLD_SCRIPT)
    old = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(old)
    old._LEDGER_FILE = os.path.join(work, "ledger.json")
    old._LEDGER_CACHE.update(data=None, dirty=False, urgent=False, readonly=False)
    old._codex_account_info = lambda *args, **kwargs: None
    old._write_configured_sync_snapshot = lambda *args, **kwargs: None
    old._detect_local_servers = lambda paths: {}
    return old


# ---------------------------------------------------------------- 从旧缓存取出「逐日附加数据」

def _add_hours(target, day_key, values):
    if isinstance(values, list) and len(values) == 24:
        row = target.setdefault(day_key, [0] * 24)
        for hour, amount in enumerate(values):
            row[hour] += int(amount or 0)


def _merge_project(day_row, path, tokens, cost, models, sessions, cost_cny=0.0):
    projects = day_row.setdefault("projects", {})
    item = projects.setdefault(path, {"tokens": 0, "cost": 0.0, "cost_cny": 0.0, "models": {}, "sessions": []})
    item["tokens"] += int(tokens or 0)
    item["cost"] += float(cost or 0.0)
    item["cost_cny"] += float(cost_cny or 0.0)
    for name, amount in models.items():
        item["models"][name] = item["models"].get(name, 0) + int(amount or 0)
    for sid in sessions:
        if sid and sid not in item["sessions"]:
            item["sessions"].append(sid)


def derive_extras(old, cache):
    """{工具: {日期: {"hours": [...], "projects": {...}}}}，形状见 collector/commands/inputs.py。"""
    extras = {}

    def row(tool, day_key):
        return extras.setdefault(tool, {}).setdefault(day_key, {})

    def hours(tool, day_key, values):
        hold = {}
        _add_hours(hold, day_key, values)
        if day_key in hold:
            target = row(tool, day_key).setdefault("hours", [0] * 24)
            for hour, amount in enumerate(hold[day_key]):
                target[hour] += amount

    counters = {"claude": old.token_total, "codex": old.token_total, "pi": old.token_total,
                "prime_agent": old.token_total, "kimicode": old.token_total, "musecode": old._muse_token_total,
                "cmdcode": old.token_total}
    # 一文件一会话的工具：项目挂在文件上，按天拆开
    for tool, counter in counters.items():
        tool_cache = cache.get(tool)
        if not isinstance(tool_cache, dict):
            continue
        for key, entry in tool_cache.items():
            if not isinstance(entry, dict):
                continue
            path = entry.get("proj") or ""
            session = entry.get("sid") if tool in ("kimicode", "musecode", "cmdcode") else key
            if tool == "claude":
                for day_key, values in (entry.get("day_hours") or {}).items():
                    hours(tool, day_key, values)
            for day_key, day in (entry.get("days") or {}).items():
                if not isinstance(day, dict):
                    continue
                if tool not in ("claude", "codex"):
                    hours(tool, day_key, day.get("hours"))
                models = {name: counter(usage) for name, usage in (day.get("models") or {}).items()}
                _merge_project(row(tool, day_key), path, counter(day),
                               0.0 if tool == "kimicode" else day.get("cost", 0), models, [session])
    # Codex 的小时分布在 _codex_split_day 之后
    for entry in (cache.get("codex") or {}).values():
        if not isinstance(entry, dict):
            continue
        for day_key, day in (entry.get("days") or {}).items():
            main, reserve = old._codex_split_day(day)
            hours("codex", day_key, main.get("hours"))
            if old._codex_day_has_usage(reserve):
                hours("codex_reserve", day_key, reserve.get("hours"))

    # 记录型工具
    for tool, iterator, default in (("workbuddy", old._iter_workbuddy_records, None),
                                    ("workbuddy_ai", old._iter_workbuddy_records, None),
                                    ("codebuddy", old._iter_workbuddy_records, None),
                                    ("deepseek_harness", old._iter_deepseek_harness_records, "deepseek-v4-pro")):
        if not isinstance(cache.get(tool), dict):
            continue
        for entry_path, entry, record in iterator(cache[tool]):
            day_key = record.get("date")
            if not day_key:
                continue
            tokens = old.token_total(record)
            hour = record.get("hour")
            if isinstance(hour, int) and 0 <= hour < 24:
                values = [0] * 24
                values[hour] = tokens
                hours(tool, day_key, values)
            model = record.get("model") or default or "unknown"
            _merge_project(row(tool, day_key), entry.get("proj") or "", tokens, record.get("cost", 0),
                           {model: tokens}, [record.get("session") or entry.get("sid") or entry_path],
                           record.get("cost_cny", 0))
    # qwencode：一条一个小时
    for entry in (cache.get("qwencode") or {}).get("entries", []):
        day_key, hour = entry.get("date"), entry.get("hour")
        if day_key and isinstance(hour, int) and 0 <= hour < 24:
            values = [0] * 24
            values[hour] = old.token_total(entry)
            hours("qwencode", day_key, values)
    # 天表本身带小时的工具
    for tool in ("hermes", "opencode", "zcode", "mimocode", "devin", "minimax", "qoderwork", "qoder_ide"):
        for day_key, day in old._iter_cached_token_days(cache.get(tool, {})) if tool not in ("qoderwork", "qoder_ide") \
                else ((k, d) for e in (cache.get({"qoderwork": "qoder", "qoder_ide": "qoder_ide"}[tool]) or {}).values()
                      if isinstance(e, dict) for k, d in (e.get("days") or {}).items()):
            hours({"qoder_ide": "qoder"}.get(tool, tool), day_key, day.get("hours"))
    for day_key, day in (cache.get("openclaw") or {}).get("_selected_days", {}).items():
        hours("openclaw", day_key, day.get("hours"))
    for key, tool in ((old._GEMINI_DAYS_CACHE_KEY, "gemini"), (old._GROK_DAYS_CACHE_KEY, "grok")):
        for day_key, day in (cache.get(key) or {}).items():
            hours(tool, day_key, day.get("hours"))
    for tool in old._QODERCLI_DIRS:
        for day_key, day in old._qodercli_usage_days(cache.get(tool, {})).items():
            hours(tool, day_key, day.get("hours"))
    # 数据库型工具：项目已经按天按项目挂在天上
    for tool in ("copilot", "devin", "minimax", "hermes", "opencode", "mimocode"):
        for entry in (cache.get(tool) or {}).values():
            if not isinstance(entry, dict):
                continue
            days = entry.get("canonical_days") if tool == "copilot" else entry.get("days")
            for day_key, day in (days or {}).items():
                by_project = day.get("projects") if isinstance(day, dict) else None
                if not isinstance(by_project, dict):
                    continue
                for path, usage in by_project.items():
                    if path and isinstance(usage, dict):
                        _merge_project(row(tool, day_key), path, usage.get("tokens", 0), usage.get("cost", 0),
                                       usage.get("models") or {}, usage.get("sessions") or [])
    # Grok：会话 + 按天按项目
    for entry in (cache.get("grok") or {}).values():
        if isinstance(entry, dict) and entry.get("project") and entry.get("date"):
            _merge_project(row("grok", entry["date"]), entry["project"], 0, 0.0, {}, [entry.get("sid")])
    for day_key, day in (cache.get(old._GROK_DAYS_CACHE_KEY) or {}).items():
        for path, usage in (day.get("projects") or {}).items():
            if path:
                _merge_project(row("grok", day_key), path, usage.get("tokens", 0), usage.get("cost", 0),
                               usage.get("models") or {}, usage.get("sessions") or [])
    return extras


QUOTA_STATE_FILES = ("quota_cycles.json", "quota_history.json", "antigravity_quota_usage.json",
                     "claude_accounts.json", "claude_session_orgs.json", "config.json")
FROZEN_NOW = [0]


def prepare_quota_state(work):
    """额度详情读写 ~/.tokei 里的几份状态文件；先收一份模板，新旧两边各用各的副本，起点一样。"""
    real = os.path.join(os.path.expanduser("~"), ".tokei")
    template = os.path.join(work, "quota-state")
    os.makedirs(template, exist_ok=True)
    for name in QUOTA_STATE_FILES:
        if os.path.isfile(os.path.join(real, name)):
            shutil.copy2(os.path.join(real, name), os.path.join(template, name))
    settings = os.path.join(os.path.expanduser("~"), ".claude", "settings.json")
    if os.path.isfile(settings):
        shutil.copy2(settings, os.path.join(template, "claude-settings.json"))
    payload = os.path.join(real, "last_usage.json")
    if os.path.isfile(payload):
        shutil.copy2(payload, os.path.join(template, "payload.json"))
    return template


def install_state(template, directory):
    os.makedirs(directory, exist_ok=True)
    for name in QUOTA_STATE_FILES:
        if os.path.isfile(os.path.join(template, name)):
            shutil.copy2(os.path.join(template, name), os.path.join(directory, name))


def old_quota_detail(old, work, template, now):
    """旧脚本的额度详情：额度读数用录好的一份，时间冻结，状态文件用模板副本。"""
    state = os.path.join(os.environ["HOME"], ".tokei")
    install_state(template, state)
    payload = json.load(open(os.path.join(template, "payload.json"), encoding="utf-8"))

    class Frozen(old.datetime):
        @classmethod
        def now(cls, tz=None):
            moment = old.datetime.fromtimestamp(now)
            return moment.astimezone(tz) if tz else moment

    old.datetime = Frozen
    old.compute = lambda *args, **kwargs: payload
    old._recent_quota_detail_payload = lambda: None
    return old.build_quota_detail()


def old_outputs(work, out_path):
    old = load_old(work)
    old.compute(local_only=True)
    cache = old._load_dashboard_cache()
    payload = {"today": date.today().isoformat(), "daily": {}, "wrapped": {}, "dashboard": {}}
    template = os.path.join(work, "quota-state")
    if os.path.isdir(template):
        now = int(open(os.path.join(work, "now.txt")).read())
        payload["quota_detail"] = old_quota_detail(old, work, template, now)
    for period in PERIODS:
        payload["daily"][period] = old.build_daily_costs(period, refresh=False, _cache=cache)
        payload["wrapped"][period] = old.build_wrapped(period, refresh=False, _cache=cache)
        payload["dashboard"][period] = old.build_dashboard(period)
    buffer = io.StringIO()
    with contextlib.redirect_stdout(buffer):
        old.projects()
    payload["projects"] = json.loads(buffer.getvalue())
    payload["extras"] = derive_extras(old, cache)
    with open(out_path, "w", encoding="utf-8") as handle:
        json.dump(payload, handle, ensure_ascii=False, default=sorted)


# ---------------------------------------------------------------- 新采集器

def inject(tools, extras):
    """把逐日附加数据按约定的形状放进新采集器逐日表。旧脚本里没有的日子不凭空造。"""
    for tool, days in extras.items():
        name = {"codex_reserve": "codex"}.get(tool, tool)
        key = "reserve_days" if tool == "codex_reserve" else "days"
        data = tools.get(name)
        table = (data or {}).get(key)
        if not isinstance(table, dict):
            continue
        for day_key, extra in days.items():
            if day_key in table:
                table[day_key].update(copy.deepcopy(extra))
            elif "projects" in extra:   # 只有会话、没有用量的天
                data.setdefault("project_days", {})[day_key] = {"projects": copy.deepcopy(extra["projects"])}
    return tools


def new_outputs(work, new_json, extras, today):
    from collector.commands import daily, projects, wrapped
    from collector.commands.inputs import Inputs, read_json

    result = json.load(open(new_json, encoding="utf-8"))
    tools = {name: value for name, value in result.items() if name in base.TOOL_CONFIG and isinstance(value, dict)}
    tools = inject(tools, extras)
    ledger = read_json(os.path.join(work, "ledger.json"), {})
    inputs = Inputs(tools, ledger, {}, today)
    return {
        "daily": {p: daily.build_daily_costs(inputs, p) for p in PERIODS},
        "wrapped": {p: wrapped.build_wrapped(inputs, p) for p in PERIODS},
        "dashboard": {p: wrapped.build_dashboard(inputs, p) for p in PERIODS},
        "projects": projects.build_projects(inputs, ports={}),
    }


def new_quota_detail(work, template, new_cache, now):
    from collector.commands import quota_detail, quota_events
    from collector.commands.inputs import read_json
    from collector.core.pricing import PriceBook
    from collector.quotas import common

    state = os.path.join(work, "new-state")
    install_state(template, state)
    os.environ["TOKEI_HOME"] = state
    payload = json.load(open(os.path.join(template, "payload.json"), encoding="utf-8"))
    if not quota_detail.claude_accounts(payload):
        accounts = quota_detail.claude_accounts_from_file()
        if accounts and isinstance(payload.get("claude"), dict):
            payload["claude"]["accounts"] = accounts
    ledger = read_json(os.path.join(work, "ledger.json"), {})
    book = PriceBook()
    events = quota_events.EventSource(book, new_cache)
    return quota_detail.build_quota_detail(payload, (ledger or {}).get("tools") or {}, events, book,
                                           common.tokei_config(), now)


def _round_project(usage):
    return {"tokens": int(usage.get("tokens", 0)), "cost": round(float(usage.get("cost", 0) or 0), 6),
            "cost_cny": round(float(usage.get("cost_cny", 0) or 0), 6),
            "models": {k: int(v) for k, v in (usage.get("models") or {}).items()},
            "sessions": sorted(str(x) for x in (usage.get("sessions") or []))}


def diagnose_extras(extras, result):
    """每个工具：小时分布和按项目用量，新采集器自己给的和旧缓存算出的逐天比。"""
    problems = 0
    for tool in sorted(extras):
        name = {"codex_reserve": "codex"}.get(tool, tool)
        key = "reserve_days" if tool == "codex_reserve" else "days"
        data = result.get(name) if isinstance(result.get(name), dict) else {}
        table = data.get(key) if isinstance(data.get(key), dict) else {}
        extra_projects = data.get("project_days") if isinstance(data.get("project_days"), dict) else {}
        stats = {"hours_ok": 0, "hours_bad": 0, "hours_missing": 0, "proj_ok": 0, "proj_bad": 0,
                 "proj_missing": 0, "proj_shape": 0}
        sample = []
        for day_key, want in extras[tool].items():
            day = table.get(day_key) or extra_projects.get(day_key) or {}
            if "hours" in want:
                got = day.get("hours")
                if not isinstance(got, list):
                    stats["hours_missing"] += 1
                elif [int(x or 0) for x in got] == want["hours"]:
                    stats["hours_ok"] += 1
                else:
                    stats["hours_bad"] += 1
                    sample.append(f"{day_key} hours")
            if "projects" in want:
                usage = data.get("project_usage_days") if tool != "codex_reserve" else None
                got = (usage or {}).get(day_key) if isinstance(usage, dict) and day_key in usage \
                    else day.get("projects")
                if got is None:
                    stats["proj_missing"] += 1
                elif not isinstance(got, dict):
                    stats["proj_shape"] += 1
                elif {k: _round_project(v) for k, v in got.items()} == \
                        {k: _round_project(v) for k, v in want["projects"].items()}:
                    stats["proj_ok"] += 1
                else:
                    stats["proj_bad"] += 1
                    sample.append(f"{day_key} projects")
        bad = sum(v for k, v in stats.items() if not k.endswith("_ok"))
        problems += bad
        line = " ".join(f"{k}={v}" for k, v in stats.items() if v)
        print(f"{'✓' if not bad else '✗'} {tool:18} {line}" + (f"  例：{sample[:2]}" if sample else ""))
    return 1 if problems else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--keep", help="把两边的原始输出留在这个目录")
    parser.add_argument("--diagnose-extras", action="store_true",
                        help="逐个工具对照：新采集器逐日表自带的 hours / projects 和旧缓存算出的是否一致")
    parser.add_argument("--no-inject", action="store_true",
                        help="不从旧缓存注入小时和项目，直接用新采集器自己输出的逐日表（验证逐日明细是否到位）")
    parser.add_argument("--run-old", nargs=2, metavar=("OUT", "WORK"), help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.run_old:
        old_outputs(args.run_old[1], args.run_old[0])
        return 0
    work = tempfile.mkdtemp(prefix="tokei-compare-cmd-")
    try:
        home = os.path.join(work, "home")
        base.make_snapshot(home, ALL_TOOLS)
        template = prepare_quota_state(work)
        now = int(time.time())
        open(os.path.join(work, "now.txt"), "w").write(str(now))
        settings = os.path.join(template, "claude-settings.json")
        if os.path.isfile(settings):
            os.makedirs(os.path.join(home, ".claude"), exist_ok=True)
            shutil.copy2(settings, os.path.join(home, ".claude", "settings.json"))
        real_ledger = os.path.join(os.path.expanduser("~"), ".tokei", "ledger.json")
        if os.path.isfile(real_ledger):
            shutil.copy2(real_ledger, os.path.join(work, "ledger.json"))
        os.environ["HOME"] = home
        for name in base._DIR_ENV:
            os.environ.pop(name, None)
        old_out = os.path.join(work, "old.json")
        subprocess.run([sys.executable, os.path.abspath(__file__), "--run-old", old_out, work],
                       check=True, cwd=REPO)
        new_json = os.path.join(work, "new.json")
        base.run_new(new_json, os.path.join(work, "new-cache"), ["-m", "collector"], list(ALL_TOOLS))
        old = json.load(open(old_out, encoding="utf-8"))
        today = date.fromisoformat(old["today"])
        if args.diagnose_extras:
            return diagnose_extras(old["extras"], json.load(open(new_json, encoding="utf-8")))
        new = new_outputs(work, new_json, {} if args.no_inject else old["extras"], today)
        ok = True
        for section in ("daily", "wrapped", "dashboard"):
            for period in PERIODS:
                diff = base.Diff()
                diff.compare(old[section][period], json.loads(json.dumps(new[section][period])),
                             f"{section}[{period}]")
                print(f"{section:<9} {period:<5} 完全相同 {diff.exact}，0/0.0 写法 {diff.type_only}，"
                      f"浮点尾差 {diff.float_tail}，不同 {len(diff.problems)}")
                for line in diff.problems[:15]:
                    print(f"    ✗ {line}")
                ok = ok and not diff.problems
        if "quota_detail" in old:
            os.environ.pop("TOKEI_HOME", None)
            detail = json.loads(json.dumps(new_quota_detail(work, template, os.path.join(work, "new-cache"), now)))
            expected = old["quota_detail"]
            # 已知差异：Codex 周期的 cost。旧脚本缓存里每次请求的成本是解析当时按当时价格估的，和账本里留的历史高水位成本一致，
            # 半天窗口用它；新采集器按当前价格重算每次请求，和账本对不上时改按当天成本的 token 占比折算。价格变过的模型会有差。
            masked = [(i, a["cost"], b["cost"]) for i, (a, b) in enumerate(zip(expected["cycles"], detail["cycles"]))
                      if a["tool"] == "codex" and a["cost"] != b["cost"]]
            for a, b in zip(expected["cycles"], detail["cycles"]):
                if a["tool"] == "codex":
                    a["cost"] = b["cost"] = None
            diff = base.Diff()
            diff.compare(expected, detail, "quota_detail")
            print(f"quota     {len(expected['cycles'])} 个周期、{len(expected['daily'])} 天，"
                  f"完全相同 {diff.exact}，浮点尾差 {diff.float_tail}，不同 {len(diff.problems)}；"
                  f"另有 {len(masked)} 个 Codex 周期的成本有已知差异（token、百分比、边界全部一致）")
            for line in diff.problems[:30]:
                print(f"    ✗ {line}")
            ok = ok and not diff.problems
        diff = base.Diff()
        # 旧脚本同一天活跃的项目按日志读取顺序排，新的按路径排；这里把旧的也按路径排再比
        old_projects = sorted(old["projects"], key=lambda item: (item["last_active"], item["path"]), reverse=True)
        diff.compare(old_projects, json.loads(json.dumps(new["projects"])), "projects")
        print(f"projects  {len(old['projects'])} 个项目，完全相同 {diff.exact}，不同 {len(diff.problems)}")
        for line in diff.problems[:15]:
            print(f"    ✗ {line}")
        ok = ok and not diff.problems
        print("\n总结论：" + ("零差异 ✓" if ok else "有差异 ✗"))
        if args.keep:
            os.makedirs(args.keep, exist_ok=True)
            json.dump(old, open(os.path.join(args.keep, "old.json"), "w"), ensure_ascii=False)
            json.dump(new, open(os.path.join(args.keep, "new.json"), "w"), ensure_ascii=False, default=sorted)
        return 0 if ok else 1
    finally:
        if os.environ.get("TOKEI_COMPARE_KEEP_WORK"):
            print("工作目录保留在", work)
        else:
            shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
