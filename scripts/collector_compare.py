#!/usr/bin/env python3
"""在本机真实日志上分别跑旧采集脚本 usage.30s.py 和新采集器 collector/，逐字段比较各工具的结果。

用法：
    python3 scripts/collector_compare.py            # 两边都冷启动跑一遍，打印对比（默认 Claude、Codex）
    python3 scripts/collector_compare.py --tools gemini,grok   # 指定要比的工具
    python3 scripts/collector_compare.py --keep 目录  # 同时把两边的原始输出留在这个目录

比较内容：今天 / 昨天 / 本周 / 上周 / 本月 / 今年 / 全部 七个范围的全部字段（token、成本、会话数、
模型行、速度统计），逐日逐模型明细，以及由逐日明细算出的近 7 天 / 近 30 天合计。

两边读同一份日志快照：会话日志一直在被写（包括正在用的会话），先后跑两次读到的内容不同，
所以先用 APFS 克隆（cp -c，瞬间完成、不占额外空间）把要比的工具的日志目录（见 TOOL_CONFIG 的 snapshot）
和价格文件拷进临时 HOME，两边都把 HOME 指向它。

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
import time
from datetime import date, datetime, timedelta

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OLD_SCRIPT = os.path.join(REPO, "usage.30s.py")
DEFAULT_TOOLS = ("claude", "codex")
RANGES = ("today", "yesterday", "week", "last_week", "month", "year", "all")
# 只在旧脚本账本里有用、新采集器不输出的逐日字段（另外 "_" 开头的是旧脚本账本的口径版本号，也不比）
OLD_ONLY_DAY_FIELDS = set()
REL_TOL = 1e-9
_TOKENS = ("in", "out", "cr", "cw", "reason", "cost")
# 每个工具：旧脚本里的扫描函数、账本里的名字、要克隆进快照的目录和文件（相对 HOME）、
# 输出里除 ranges 以外要比的字段、近 7/30 天合计的字段
TOOL_CONFIG = {
    "claude": {"scan": ("scan_claude",), "ledger": "claude",
               "snapshot": (os.path.join(".claude", "projects"),),
               "extras": ("session_name", "session_total"),
               "rolling": ("in", "out", "cr", "cw", "cost")},
    "codex": {"scan": ("scan_codex",), "ledger": "codex",
              "snapshot": (os.path.join(".codex", "sessions"), os.path.join(".codex", "archived_sessions")),
              "extras": (), "rolling": ("in", "cached", "out", "reason", "cost")},
    "gemini": {"scan": ("scan_gemini",), "ledger": "gemini",
               "snapshot": (os.path.join(".gemini", "tmp"),
                            os.path.join(".gemini", "antigravity-cli", "conversations"),
                            os.path.join(".gemini", "antigravity", "conversations"),
                            os.path.join(".gemini", "antigravity-ide", "conversations"),
                            os.path.join(".gemini", "gemini-cli", "conversations"),
                            os.path.join(".t3", "userdata", "providers", "antigravity")),
               "extras": (), "rolling": ("in", "out", "cached", "thoughts", "cost")},
    "grok": {"scan": ("scan_grok",), "ledger": "grok",
             "snapshot": (os.path.join(".grok", "sessions"), os.path.join(".grok", "logs"),
                          os.path.join(".grok", "agent-host", "sessions"),
                          os.path.join(".grok", "agent-host-daemon", "sessions")),
             "extras": ("model",), "rolling": _TOKENS + ("calls",)},
    "qoderwork": {"scan": ("scan_qoder",), "ledger": "qoderwork",
                  "snapshot": (os.path.join("Library", "Application Support", "QoderWork", "data"),),
                  "extras": ("model",), "rolling": ("in", "out", "calls")},
    "qoder": {"scan": ("scan_qoder_ide",), "ledger": "qoder_ide",
              "snapshot": (os.path.join("Library", "Application Support", "Qoder", "SharedClientCache"),),
              "extras": ("model",), "rolling": ("in", "out", "cached", "calls")},
    "qodercli": {"scan": ("scan_qodercli",), "ledger": "qodercli",
                 "snapshot": (os.path.join(".qoder", "projects"),),
                 "extras": ("model",), "rolling": ("in", "out", "cr", "cw", "credits", "calls")},
    "qodercli_cn": {"scan": ("scan_qodercli",), "ledger": "qodercli_cn",
                    "snapshot": (os.path.join(".qoder-cn", "projects"),),
                    "extras": ("model",), "rolling": ("in", "out", "cr", "cw", "credits", "calls")},
    "opencode": {"scan": ("scan_opencode",), "ledger": "opencode",
                 "snapshot": (os.path.join(".local", "share", "opencode"),),
                 "extras": (), "rolling": _TOKENS + ("cost_cny",)},
    "copilot": {"scan": ("scan_copilot",), "ledger": "copilot", "snapshot": (".copilot",),
                "extras": (), "rolling": ("out", "reason", "credits")},
    "kimicode": {"scan": ("scan_kimicode",), "ledger": "kimicode",
                 "snapshot": (".kimi-code", ".kimi"), "extras": (), "rolling": _TOKENS},
    "qwencode": {"scan": ("scan_qwencode",), "ledger": "qwencode", "snapshot": (".qwen",),
                 "extras": (), "rolling": _TOKENS},
    # 第 4 批
    "hermes": {"scan": ("scan_hermes",), "ledger": "hermes", "snapshot": (".hermes",),
               "extras": (), "rolling": _TOKENS},
    "openclaw": {"scan": ("scan_openclaw",), "ledger": "openclaw", "snapshot": (".openclaw",),
                 "extras": (), "rolling": _TOKENS},
    "pi": {"scan": ("scan_pi",), "ledger": "pi", "snapshot": (os.path.join(".pi", "agent"),
                                                             os.path.join(".omp", "agent", "sessions")),
           "extras": (), "rolling": _TOKENS},
    "prime_agent": {"scan": ("scan_prime_agent",), "ledger": "prime_agent",
                    "snapshot": (os.path.join(".prime", "agent"),), "extras": (), "rolling": _TOKENS},
    "workbuddy": {"scan": ("scan_workbuddy",), "ledger": "workbuddy",
                  "snapshot": (os.path.join(".workbuddy", "projects"), os.path.join(".workbuddy", "logs")),
                  "extras": (), "rolling": _TOKENS + ("credits",)},
    "workbuddy_ai": {"scan": ("scan_workbuddy_ai",), "ledger": "workbuddy_ai",
                     "snapshot": (os.path.join(".workbuddy-ai", "projects"), os.path.join(".workbuddy-ai", "logs")),
                     "extras": (), "rolling": _TOKENS + ("credits",)},
    "codebuddy": {"scan": ("scan_codebuddy",), "ledger": "codebuddy",
                  "snapshot": (os.path.join(".codebuddy", "projects"), os.path.join(".codebuddy", "logs")),
                  "extras": (), "rolling": _TOKENS + ("credits",)},
    # Grok Bot 只有活动数（没有 token），旧脚本不进账本：只比七个范围，不比逐日
    "grok_bot": {"scan": ("scan_grok_bot",), "ledger": None,
                 "snapshot": (os.path.join("Library", "Application Support", "Grok Bot", "sand-client-persistence"),),
                 "extras": (), "rolling": ()},
    # 豆包 Work 只有会话数；整个输出（ranges、source、updated、quota）都比
    "doubaowork": {"scan": ("scan_doubaowork",), "ledger": "doubaowork",
                   "snapshot": (os.path.join("Library", "Application Support", "DoubaoWork"),),
                   "extras": ("source", "updated", "quota"), "rolling": ()},
    "deepseek_harness": {"scan": ("scan_deepseek_harness",), "ledger": "deepseek_harness",
                         "snapshot": (os.path.join(".dsh", "sessions"), os.path.join(".tokei", "cache", "dsh-sessions")),
                         "extras": (), "rolling": _TOKENS + ("cost_cny",)},
    "zcode": {"scan": ("scan_zcode",), "ledger": "zcode", "snapshot": (os.path.join(".zcode", "cli", "db"),),
              "extras": (), "rolling": _TOKENS},
    "mimocode": {"scan": ("scan_mimocode",), "ledger": "mimocode",
                 "snapshot": (os.path.join("Library", "Application Support", "mimocode"),
                              os.path.join(".local", "share", "mimocode")),
                 "extras": (), "rolling": _TOKENS},
    "devin": {"scan": ("scan_devin",), "ledger": "devin",
              "snapshot": (os.path.join(".local", "share", "devin"), os.path.join("Library", "Application Support", "devin")),
              "extras": (), "rolling": _TOKENS},
    "minimax": {"scan": ("scan_minimax",), "ledger": "minimax", "snapshot": (os.path.join(".minimax", "v2"),),
                "extras": (), "rolling": _TOKENS},
    "musecode": {"scan": ("scan_musecode",), "ledger": "musecode",
                 "snapshot": (os.path.join(".local", "share", "muse"),), "extras": (), "rolling": _TOKENS},
    "cmdcode": {"scan": ("scan_cmdcode",), "ledger": "cmdcode", "snapshot": (".commandcode",),
                "extras": (), "rolling": _TOKENS},
}
SNAPSHOT_FILES = tuple(os.path.join(".tokei", name) for name in
                       ("pricing.json", "pricing_overrides.json", "pricing_official.json", "config.json",
                        "doubaowork_quota_cache.json"))
# 这些环境变量会把工具的日志目录指到快照外面，对比时清掉
_DIR_ENV = ("TOKEI_CODEX_DIR", "TOKEI_CODEX_ARCHIVED_DIR", "TOKEI_HOME", "TOKEI_GEMINI_DIR",
            "TOKEI_ANTIGRAVITY_DIR", "GROK_HOME", "TOKEI_QODER_DB", "TOKEI_QODER_IDE_DB",
            "TOKEI_QODERCLI_DIR", "TOKEI_QODERCLI_CN_DIR", "OPENCODE_DATA_DIR", "TOKEI_OPENCODE_DATA_DIR",
            "TOKEI_OPENCODE_DIR", "XDG_DATA_HOME", "XDG_CONFIG_HOME", "TOKEI_COPILOT_DIR",
            "TOKEI_COPILOT_CLI_DIR", "COPILOT_HOME", "GITHUB_COPILOT_HOME", "TOKEI_COPILOT_HOME",
            "TOKEI_KIMI_DIR", "KIMI_CODE_HOME", "KIMI_SHARE_DIR", "QWEN_HOME", "QWEN_RUNTIME_DIR",
            "TOKEI_CODEBUDDY_DIR", "TOKEI_GROK_BOT_DIR", "TOKEI_DOUBAOWORK_DIR", "TOKEI_DSH_DECOMPRESSED_DIR",
            "TOKEI_DSH_DIR", "TOKEI_ZCODE_DB", "TOKEI_MIMOCODE_DB", "MIMOCODE_HOME", "OPENCLAW_STATE_DIR",
            "TOKEI_OPENCLAW_DB", "TOKEI_DEVIN_SUPPORT", "TOKEI_DEVIN_CLI_DB", "TOKEI_MINIMAX_DB",
            "PI_CODING_AGENT_DIR", "PI_CODING_AGENT_SESSION_DIR", "OMP_CODING_AGENT_SESSION_DIR",
            "PRIME_AGENT_CODING_AGENT_DIR", "PRIME_AGENT_SESSION_DIR", "PRIME_AGENT_CODING_AGENT_SESSION_DIR",
            "TOKEI_PRIME_AGENT_SESSION_DIR", "TOKEI_MUSE_DIR", "TOKEI_CMDCODE_DIR", "XDG_STATE_HOME")


# ---------------------------------------------------------------- 子进程：跑旧脚本

def run_old(out_path, work_dir, tools):
    os.environ["TOKEI_CACHE_DIR"] = os.path.join(work_dir, "old-cache")
    os.environ["TOKEI_NO_SCAN_MEMO"] = "1"
    os.environ["TOKEI_CODEX_LIVE_QUOTA"] = "0"
    spec = importlib.util.spec_from_file_location("tokei_old_collector", OLD_SCRIPT)
    old = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(old)

    scenario = os.environ.get("TOKEI_COMPARE_LEDGER") == "1"
    old._LEDGER_FILE = os.path.join(work_dir, "old-ledger.json" if scenario else "ledger.json")
    old._LEDGER_CACHE.update(data=None, dirty=False, urgent=False, readonly=False)
    captured = {}

    def capture_live_days(tool, live_days, source_days=None):
        captured[tool] = copy.deepcopy(live_days)
        return live_days

    if not scenario:
        old.ledger_reconcile = capture_live_days
    core_seen = {}
    real_core = old._codex_core_scan_tracked

    def capture_core(*args, **kwargs):
        core = real_core(*args, **kwargs)
        core_seen["core"] = core
        return core

    old._codex_core_scan_tracked = capture_core
    dashboard_days = {}
    real_dashboard = old._cache_dashboard_days

    def capture_dashboard(cache, key, days):
        dashboard_days[key] = copy.deepcopy(days)
        return real_dashboard(cache, key, days)

    old._cache_dashboard_days = capture_dashboard
    old._codex_account_info = lambda *args, **kwargs: None
    old._write_configured_sync_snapshot = lambda *args, **kwargs: None

    def disabled(*args, **kwargs):
        raise RuntimeError("disabled for comparison")

    enabled = {name for tool in tools for name in TOOL_CONFIG[tool]["scan"]}
    for name in dir(old):
        if name.startswith("scan_") and name not in enabled and callable(getattr(old, name)):
            setattr(old, name, disabled)

    result = old.compute(local_only=True)
    # 旧脚本把出错的工具记在 "_errors" 里
    errors = {k: v for k, v in (result.get("_errors") or {}).items()
              if k in tools or k in (TOOL_CONFIG[t]["ledger"] for t in tools)}
    payload = {"today": old.range_bounds()["today"].date().isoformat(), "errors": errors}
    for tool in tools:
        config = TOOL_CONFIG[tool]
        part = {"ranges": result[tool]["ranges"]}
        if scenario:
            if tool == "codex":
                part["reserve_ranges"] = result["codex"]["reserve_ranges"]
            payload[tool] = part
            continue
        if config["ledger"]:
            part["days"] = captured.get(config["ledger"], {})
            if tool == "grok" and dashboard_days.get(old._GROK_DAYS_CACHE_KEY):
                # Grok 逐日里带项目分桶（统计页用），账本入口那份去掉了：比统计页缓存收到的完整版
                part["days"] = dashboard_days[old._GROK_DAYS_CACHE_KEY]
        for field in config["extras"]:
            part[field] = result[tool].get(field)
        if tool == "codex":
            part["reserve_ranges"] = result["codex"]["reserve_ranges"]
            part["reserve_days"] = captured.get("codex_reserve", {})
        payload[tool] = part
    if "codex" in tools:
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

def run_new(out_path, cache_dir, entry, tools, ledger_file=None):
    command = [sys.executable] + entry + ["--tools", ",".join(tools), "--with-days",
                                          "--cache-dir", cache_dir]
    command += ["--ledger-file", ledger_file] if ledger_file else ["--no-ledger"]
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


# 有意不同：旧脚本逐日表里这些字段没有（Claude 的 hours）或是占位（WorkBuddy 系列的 hours 全为 0），
# 真实小时分布只在旧扫描缓存或账本来源快照里；新采集器直接填真值（统计页作息图用），不比
NEW_FILLS_DAY_FIELDS = {"claude": {"hours"}, "workbuddy": {"hours"}, "workbuddy_ai": {"hours"},
                        "codebuddy": {"hours"}}


def _clean_days(days, tool=None):
    skip = OLD_ONLY_DAY_FIELDS | NEW_FILLS_DAY_FIELDS.get(tool, set())
    return {day: {k: v for k, v in values.items() if k not in skip}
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
        if section in old:   # 不进账本的工具（ledger 为 None）没有逐日可比
            diff.compare(_clean_days(old[section], tool), _clean_days(new.get(section, {}), tool),
                         f"{tool}.{section}")
    for field in TOOL_CONFIG[tool]["extras"]:
        diff.compare(old.get(field), new.get(field), f"{tool}.{field}")
    fields = TOOL_CONFIG[tool]["rolling"]
    windows = {}
    for span in ((7, 30) if fields and "days" in old else ()):
        a = rolling(old.get("days", {}), today, span, fields)
        b = rolling(new.get("days", {}), today, span, fields)
        diff.compare(a, b, f"{tool}.近{span}天")
        windows[span] = (a, b)
    return diff, windows


def _tokens(totals):
    return sum(v for k, v in totals.items()
               if k in ("in", "out", "cr", "cw", "cached", "reason", "thoughts"))


def report(old_all, new_all, warm_all, tools):
    ok = True
    today = old_all["today"]
    print(f"对比日期：{today}（本机时区）")
    if new_all["today"] != today:
        print(f"⚠ 两边跑的日期不同（新：{new_all['today']}），请重跑")
        return False
    for tool in tools:
        print(f"\n== {tool} ==")
        if old_all["errors"].get(tool) or new_all.get("errors", {}).get(tool):
            print(f"  出错：旧 {old_all['errors'].get(tool)} / 新 {new_all.get('errors', {}).get(tool)}")
            ok = False
            continue
        old, new = old_all[tool], new_all[tool]
        diff, windows = compare_tool(tool, old, new, today)
        for key in ("today", "week", "month", "all"):
            a, b = old["ranges"][key], new["ranges"][key]
            fields = ("in", "out", "cr", "cw", "cached", "reason", "thoughts")
            tokens_a = sum(a.get(k, 0) for k in fields)
            tokens_b = sum(b.get(k, 0) for k in fields)
            print(f"  {key:<6} token 旧 {tokens_a:>15,} 新 {tokens_b:>15,}   "
                  f"成本 旧 ${a.get('cost', 0):>12,.4f} 新 ${b.get('cost', 0):>12,.4f}")
        for span, (a, b) in windows.items():
            print(f"  近{span:<2}天 token 旧 {_tokens(a):>15,} 新 {_tokens(b):>15,}   "
                  f"成本 旧 ${a.get('cost', 0):>12,.4f} 新 ${b.get('cost', 0):>12,.4f}")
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


def make_snapshot(home, tools):
    """把日志和价格文件克隆进临时 HOME（保留修改时间，“当前会话”按修改时间挑）。"""
    real_home = os.path.expanduser("~")
    for relative in dict.fromkeys(r for tool in tools for r in TOOL_CONFIG[tool]["snapshot"]):
        source = os.path.join(real_home, relative)
        if os.path.exists(source):
            target = os.path.join(home, relative)
            os.makedirs(os.path.dirname(target), exist_ok=True)
            subprocess.run(["cp", "-cRp", source, target], check=True)
    for relative in SNAPSHOT_FILES:
        source = os.path.join(real_home, relative)
        if os.path.isfile(source):
            os.makedirs(os.path.dirname(os.path.join(home, relative)), exist_ok=True)
            shutil.copy2(source, os.path.join(home, relative))


def drop_old_logs(home, cutoff):
    """模拟工具清理旧日志：把修改时间早于 cutoff（YYYY-MM-DD）的日志文件删掉（数据库不动）。"""
    limit = datetime.strptime(cutoff, "%Y-%m-%d").timestamp()
    dropped = 0
    for root, _dirs, names in os.walk(home):
        for name in names:
            if name.endswith((".jsonl", ".json", ".log")) and "/.tokei" not in root:
                path = os.path.join(root, name)
                if os.path.getmtime(path) < limit:
                    os.unlink(path)
                    dropped += 1
    return dropped


def ledger_part(ledger, tools):
    names = {TOOL_CONFIG[t]["ledger"] for t in tools if TOOL_CONFIG[t]["ledger"]}
    if "codex" in tools:
        names.add("codex_reserve")
    result = {"tools": {n: ledger.get("tools", {}).get(n) for n in names}}
    for key, value in ledger.items():
        if key.endswith("_schema") and any(key.startswith(n) for n in names):
            result[key] = value
    return result


def canonical_models(value):
    """模型行同成本时的先后，旧脚本取决于字典遍历顺序（每次运行不同），比较前统一按（成本降序、名字）排。"""
    if isinstance(value, dict):
        return {k: (sorted((canonical_models(r) for r in v), key=lambda r: (-(r.get("cost") or 0), str(r.get("name"))))
                    if k == "models" and isinstance(v, list) and all(isinstance(r, dict) for r in v)
                    else canonical_models(v)) for k, v in value.items()}
    return value


def run_scenario(args, tools, work):
    """账本场景：拿同一份账本当起点，（可选）删掉部分旧日志，新旧各跑一次，比较各范围的结果和写回的账本。"""
    seed = os.path.abspath(args.ledger_seed)
    old_ledger, new_ledger = os.path.join(work, "old-ledger.json"), os.path.join(work, "new-ledger.json")
    for target in (old_ledger, new_ledger):
        shutil.copyfile(seed, target)
        # 账本文件够旧：只有今天变了时也立刻写盘（旧脚本 10 分钟内不重写）
        os.utime(target, (time.time() - 86400, time.time() - 86400))
    if args.drop_before:
        print(f"模拟清理：删掉 {args.drop_before} 之前的日志 {drop_old_logs(os.environ['HOME'], args.drop_before)} 个")
    old_out = os.path.join(work, "old.json")
    env = dict(os.environ, TOKEI_COMPARE_LEDGER="1")
    subprocess.run([sys.executable, os.path.abspath(__file__), "--run-old", old_out, work,
                    "--tools", ",".join(tools)], check=True, cwd=REPO, env=env)
    entry = [os.path.abspath(args.pyz)] if args.pyz else ["-m", "collector"]
    cache = os.path.join(work, "new-cache")
    new = run_new(os.path.join(work, "new.json"), cache, entry, tools, ledger_file=new_ledger)
    with open(new_ledger, "rb") as handle:
        first_bytes = handle.read()
    warm = run_new(os.path.join(work, "new-warm.json"), cache, entry, tools, ledger_file=new_ledger)
    with open(old_out, "r", encoding="utf-8") as handle:
        old = json.load(handle)
    with open(old_ledger, "r", encoding="utf-8") as handle:
        old_ledger_data = json.load(handle)
    with open(new_ledger, "r", encoding="utf-8") as handle:
        new_ledger_data = json.load(handle)
    with open(seed, "r", encoding="utf-8") as handle:
        seed_data = json.load(handle)
    ok = True
    print(f"对比日期：{old['today']}；起点账本 {seed}")
    for tool in tools:
        diff = Diff()
        for section in ("ranges", "reserve_ranges"):
            if section in old[tool]:
                diff.compare(canonical_models(old[tool][section]), canonical_models(new[tool].get(section)),
                             f"{tool}.{section}")
        warm_diff = Diff()
        warm_diff.compare(new[tool].get("ranges"), warm[tool].get("ranges"), f"{tool}(热缓存)")
        a = old[tool]["ranges"]["all"]
        b = new[tool]["ranges"]["all"]
        print(f"  {tool:<18} 全部 token 旧 {_tokens(a):>15,} 新 {_tokens(b):>15,}  成本 旧 ${a.get('cost', 0):>10,.2f} "
              f"新 ${b.get('cost', 0):>10,.2f}  范围字段不同 {len(diff.problems)}，热缓存不同 {len(warm_diff.problems)}")
        for line in (diff.problems + warm_diff.problems)[:15]:
            print(f"      ✗ {line}")
        ok = ok and not diff.problems and not warm_diff.problems
    ledger_diff = Diff()
    ledger_diff.compare(ledger_part(old_ledger_data, tools), ledger_part(new_ledger_data, tools), "账本")
    shrunk = Diff()
    seed_part, after = ledger_part(seed_data, tools), ledger_part(new_ledger_data, tools)
    changed_days = sum(1 for n, days in after["tools"].items() for d, v in (days or {}).items()
                       if (seed_part["tools"].get(n) or {}).get(d) != v)
    print(f"写回的账本：字段相同 {ledger_diff.exact}（0/0.0 写法 {ledger_diff.type_only}，浮点尾差 {ledger_diff.float_tail}），"
          f"不同 {len(ledger_diff.problems)}；相对起点有变化的天数 {changed_days}")
    for line in ledger_diff.problems[:40]:
        print(f"      ✗ {line}")
    ok = ok and not ledger_diff.problems
    with open(new_ledger, "rb") as handle:
        stable = handle.read() == first_bytes
    print("再跑一遍（热缓存）账本文件：" + ("没有变化" if stable else "又被改写了（两次之间有差异）"))
    print("\n账本场景结论：" + ("零差异 ✓" if ok else "有差异 ✗"))
    if args.keep:
        os.makedirs(args.keep, exist_ok=True)
        for name in ("old.json", "new.json", "old-ledger.json", "new-ledger.json"):
            shutil.copy2(os.path.join(work, name), os.path.join(args.keep, name))
    return 0 if ok else 1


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
    parser.add_argument("--home", help="把这个目录当 HOME（本机没有数据的工具用样本目录对比），先克隆一份再跑")
    parser.add_argument("--tools", default=",".join(DEFAULT_TOOLS),
                        help=f"要比的工具，逗号分隔（默认 %(default)s；可选 {','.join(TOOL_CONFIG)}）")
    parser.add_argument("--ledger-seed", metavar="账本文件",
                        help="账本场景：以这份账本为起点，新旧各跑一次，比较结果和写回的账本")
    parser.add_argument("--drop-before", metavar="YYYY-MM-DD",
                        help="与 --ledger-seed 一起用：先把修改时间早于这天的日志文件删掉（模拟工具清理旧日志）")
    parser.add_argument("--run-old", nargs=2, metavar=("OUT", "WORK"), help=argparse.SUPPRESS)
    args = parser.parse_args()
    tools = [t.strip() for t in args.tools.split(",") if t.strip()]
    unknown = [t for t in tools if t not in TOOL_CONFIG]
    if unknown:
        parser.error(f"不认识的工具：{', '.join(unknown)}")
    if args.run_old:
        run_old(*args.run_old, tools)
        return 0
    if args.quotas is not None:
        return compare_quotas(args.quotas, args.write_golden)

    work = tempfile.mkdtemp(prefix="tokei-compare-")
    try:
        if args.home:
            home = os.path.join(work, "home")
            subprocess.run(["cp", "-cRp", os.path.abspath(args.home), home], check=True)
            os.environ["HOME"] = home
            for name in _DIR_ENV:
                os.environ.pop(name, None)
        elif not args.live:
            home = os.path.join(work, "home")
            make_snapshot(home, tools)
            os.environ["HOME"] = home
            for name in _DIR_ENV:
                os.environ.pop(name, None)
        if args.ledger_seed:
            return run_scenario(args, tools, work)
        old_out = os.path.join(work, "old.json")
        subprocess.run([sys.executable, os.path.abspath(__file__), "--run-old", old_out, work,
                        "--tools", ",".join(tools)], check=True, cwd=REPO)
        entry = [os.path.abspath(args.pyz)] if args.pyz else ["-m", "collector"]
        cache = os.path.join(work, "new-cache")
        new = run_new(os.path.join(work, "new.json"), cache, entry, tools)
        warm = run_new(os.path.join(work, "new-warm.json"), cache, entry, tools)
        with open(old_out, "r", encoding="utf-8") as handle:
            old = json.load(handle)
        ok = report(old, new, warm, tools)
        if "codex" in tools:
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
