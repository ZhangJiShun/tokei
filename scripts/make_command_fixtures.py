#!/usr/bin/env python3
"""生成查询命令的脱敏样本（tests/collector/fixtures/commands/）：一份虚构的各工具用量，
连同旧脚本在同一份数据上的输出（expected.json）。只在开发时用——样本入库后，测试不再依赖旧脚本。

做法：先按旧脚本扫描缓存的形状造一份虚构数据（覆盖本机没有真实数据的工具），让旧脚本的各个命令函数读它出结果；
再把同一份数据按新采集器的形状（各工具逐日表 + 第 2 节的 hours/projects 附加字段）存成 inputs.json。
用法：python3 scripts/make_command_fixtures.py
"""

import copy
import importlib.util
import json
import os
import sys
from datetime import date

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, REPO)
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import collector_compare_commands as commands  # noqa: E402

OUT = os.path.join(REPO, "tests", "collector", "fixtures", "commands")
TODAY = date(2026, 12, 15)
PERIODS = ("all", "1d", "7d", "30d", "365d")


def hours(*pairs):
    row = [0] * 24
    for hour, amount in pairs:
        row[hour] = amount
    return row


def day(inp, out, cr=0, cw=0, reason=0, cost=0.0, models=None, hour_values=None, **extra):
    row = {"in": inp, "out": out, "cr": cr, "cw": cw, "reason": reason, "cost": cost}
    if models:
        row["models"] = models
    if hour_values:
        row["hours"] = hour_values
    row.update(extra)
    return row


def model(inp, out, cr=0, cw=0, reason=0, cost=0.0, **extra):
    return dict({"in": inp, "out": out, "cr": cr, "cw": cw, "reason": reason, "cost": cost}, **extra)


def scenario():
    h = hours((2, 500), (9, 4000), (14, 3000))
    cache = {
        "claude": {
            "/logs/claude/a.jsonl": {
                "proj": "/work/alpha",
                "days": {"2026-12-14": {"in": 100, "out": 900, "cr": 5000, "cw": 200, "cost": 1.25,
                                         "models": {"claude-opus-5-5": {"in": 100, "out": 900, "cr": 5000, "cw": 200, "cost": 1.25}}},
                         "2026-12-15": {"in": 40, "out": 300, "cr": 2000, "cw": 50, "cost": 0.5,
                                         "models": {"claude-sonnet-5-5": {"in": 40, "out": 300, "cr": 2000, "cw": 50, "cost": 0.5}}}},
                "day_hours": {"2026-12-14": hours((9, 6200)), "2026-12-15": hours((10, 2390))}},
            "/logs/claude/b.jsonl": {
                "proj": "",
                "days": {"2026-12-15": {"in": 10, "out": 50, "cr": 0, "cw": 0, "cost": 0.1,
                                         "models": {"claude-haiku-5-5": {"in": 10, "out": 50, "cr": 0, "cw": 0, "cost": 0.1}}}},
                "day_hours": {"2026-12-15": hours((23, 60))}},
        },
        "pi": {"/logs/pi/1.jsonl": {"proj": "/work/beta", "days": {"2026-12-13": day(10, 20, 30, 0, 5, 0.3, {"pi-model": model(10, 20, 30, 0, 5, 0.3)}, h)}}},
        "prime_agent": {"/logs/prime/1.jsonl": {"proj": "/work/beta", "days": {"2026-12-13": day(1, 2, 3, 4, 5, 0.04, {"prime-m": model(1, 2, 3, 4, 5, 0.04)}, h)}}},
        "kimicode": {"/logs/kimi/1": {"proj": "/work/gamma", "sid": "kimi-1",
                                       "days": {"2026-12-12": day(200, 80, 10, 0, 7, 0.0, {"kimi-k3": model(200, 80, 10, 0, 7)}, h)}},
                     "/logs/kimi/2": {"proj": "", "sid": "kimi-2",
                                      "days": {"2026-12-12": day(20, 8, 1, 0, 0, 0.0, {"kimi-k3": model(20, 8, 1)})}}},
        "musecode": {"/logs/muse/1": {"proj": "/work/gamma", "sid": "muse-1",
                                       "days": {"2026-12-11": day(30, 60, 5, 6, 99, 0.7, {"muse-1": model(30, 60, 5, 6, 99, 0.7)}, h)}}},
        "cmdcode": {"/logs/cmd/1": {"proj": "/work/delta", "sid": "cmd-1",
                                     "days": {"2026-12-10": day(5, 6, 7, 8, 9, 0.2, {"cmd-x": model(5, 6, 7, 8, 9, 0.2)}, h)}}},
        "hermes": {"/db/hermes": {"days": {"2026-12-09": day(11, 12, 13, 14, 15, 0.05, {"hermes-4": model(11, 12, 13, 14, 15, 0.05)}, h,
                                           projects={"/work/alpha": {"tokens": 65, "cost": 0.05, "models": {"hermes-4": 65}, "sessions": ["hs-1", "hs-2"]}})}}},
        "opencode": {"/db/opencode": {"days": {"2026-12-08": day(100, 200, 300, 0, 10, 0.9, {"mimo-v2.5-pro": model(100, 200, 300, 0, 10, 0.9, cost_cny=3.5)}, h,
                                              cost_cny=3.5,
                                              projects={"/work/epsilon": {"tokens": 610, "cost": 0.9, "models": {"mimo-v2.5-pro": 610}, "sessions": ["oc-1"]}})}}},
        "zcode": {"/db/zcode": {"days": {"2026-12-07": day(1, 2, 3, 0, 0, 0.01, {"glm-5.3": model(1, 2, 3, 0, 0, 0.01)}, h)}}},
        "mimocode": {"/db/mimo": {"days": {"2026-12-07": day(4, 5, 6, 7, 0, 0.02, {"claude-opus-5-5": model(4, 5, 6, 7, 0, 0.02)}, h,
                                           projects={"/work/epsilon": {"tokens": 22, "cost": 0.02, "models": {"claude-opus-5-5": 22}, "sessions": ["mm-1"]}})}}},
        "devin": {"/db/devin": {"days": {"2026-12-06": day(8, 9, 10, 0, 0, 0.03, {"devin-m": model(8, 9, 10, 0, 0, 0.03)}, h,
                                          projects={"/work/zeta": {"tokens": 27, "cost": 0.03, "models": {"devin-m": 27}, "sessions": ["dv-1", "dv-2"]}})}}},
        "minimax": {"/db/minimax": {"days": {"2026-12-06": day(2, 2, 2, 0, 0, 0.001, {"minimax-m3": model(2, 2, 2, 0, 0, 0.001)}, h)}}},
        "copilot": {"/db/copilot": {"canonical_days": {"2026-12-05": {"projects": {"/work/zeta": {"tokens": 99, "cost": 0.4, "models": {"gpt-5.5": 99}, "sessions": ["cp-1"]}}}}}},
        "workbuddy": {"/logs/wb/1": {"proj": "/work/eta", "sid": "wb-1", "records": [
            {"ts": 1, "date": "2026-12-04", "hour": 9, "in": 100, "out": 50, "cr": 10, "cw": 0, "reason": 0, "cost": 0.5, "credits": 1.5, "model": "DeepSeek-V4.1-Flash", "dedup": "r1", "session": "wb-s1"},
            {"ts": 2, "date": "2026-12-04", "hour": 10, "in": 10, "out": 5, "cr": 0, "cw": 0, "reason": 0, "cost": 0.05, "credits": 0.25, "model": "DeepSeek-V4.1-Flash", "dedup": "r2", "session": "wb-s2"}]}},
        "workbuddy_ai": {"/logs/wbai/1": {"proj": "", "sid": "wa-1", "records": [
            {"ts": 3, "date": "2026-12-04", "hour": 3, "in": 7, "out": 8, "cr": 0, "cw": 0, "reason": 0, "cost": 0.07, "credits": 0.0, "model": "gpt-5.5", "dedup": "w1", "session": "wa-s1"}]}},
        "codebuddy": {"/logs/cb/1": {"proj": "/work/theta", "sid": "cb-1", "records": [
            {"ts": 4, "date": "2026-12-03", "hour": 21, "in": 70, "out": 80, "cr": 0, "cw": 0, "reason": 0, "cost": 0.0, "credits": 3.25, "model": "glm-5.1", "dedup": "c1", "session": "cb-s1"}]}},
        "deepseek_harness": {"/logs/dsh/1": {"proj": "/work/theta", "sid": "dsh-1", "records": [
            {"ts": 5, "date": "2026-12-02", "hour": 8, "in": 1000, "out": 100, "cr": 5000, "cw": 0, "reason": 20, "cost": 0.75, "cost_cny": 5.4, "model": "deepseek-flash", "turn": 1, "step": 1}]}},
        "qwencode": {"entries": [
            {"date": "2026-12-01", "hour": 11, "in": 300, "out": 40, "cr": 20, "reason": 5, "cost": 0.12, "models": {"qwen3-coder": model(300, 40, 20, 0, 5, 0.12)}},
            {"date": "2026-12-01", "hour": 12, "in": 30, "out": 4, "cr": 2, "reason": 0, "cost": 0.012, "models": {"qwen3-coder": model(30, 4, 2, 0, 0, 0.012)}}]},
        "openclaw": {"_selected_days": {"2026-11-30": day(9, 8, 7, 6, 5, 0.09, {"claw-m": model(9, 8, 7, 6, 5, 0.09)}, h)}},
        "qoder": {"/qw/1": {"model": "qoder-work-m", "days": {"2026-11-29": {"in": 500, "out": 100, "hours": h}}}},
        "qoder_ide": {"/qi/1": {"model": "qoder-ide-m", "days": {"2026-11-29": {"in": 800, "out": 120, "cached": 300, "hours": h}}}},
        "qodercli": {"_usage_days": {"2026-11-28": {"in": 60, "out": 30, "cr": 20, "cw": 10, "hours": h,
                                                     "models": {"qcli-m": {"in": 60, "out": 30, "cr": 20, "cw": 10}}}}},
        "qodercli_cn": {"_usage_days": {"2026-11-28": {"in": 6, "out": 3, "cr": 2, "cw": 1, "hours": h,
                                                        "models": {"qcn-m": {"in": 6, "out": 3, "cr": 2, "cw": 1}}}}},
        "_gemini_dashboard_days": {"2026-12-14": {"in": 5000, "out": 400, "cached": 3000, "thoughts": 100, "cost": 0.8, "hours": h,
                                                   "models": {"gemini-4-hydrogen-tiered-high": {"in": 5000, "out": 400, "cached": 3000, "thoughts": 100, "cost": 0.8}}}},
        "_grok_dashboard_days": {"2026-12-14": {"in": 700, "out": 70, "cr": 7000, "cw": 0, "reason": 7, "cost": 0.6, "hours": h,
                                                 "models": {"grok-4.7-build": {"in": 700, "out": 70, "cr": 7000, "cw": 0, "reason": 7, "cost": 0.6}},
                                                 "projects": {"/work/iota": {"tokens": 7777, "cost": 0.6, "models": {"grok-4.7-build": 7777}, "sessions": ["gk-1"]}}}},
        "grok": {"/logs/grok/1": {"project": "/work/iota", "date": "2026-12-14", "sid": "gk-1"},
                 "/logs/grok/2": {"project": "/work/kappa", "date": "2026-12-01", "sid": "gk-2"}},
        "_cursor_provider_days": {"2026-12-13": {"tokens": 1000, "cost": 0.0, "models": {"cursor-auto": {"in": 600, "out": 400, "cost": 0.0, "tokens": 1000}}}},
        "_zai_provider_days": {"2026-12-12": {"tokens": 500, "cost": 0.0, "models": {"glm-5.1": {"in": 300, "out": 200, "cost": 0.0}}}},
    }
    cache["_grok_bot_provider_days"] = {"2026-12-13": {"tokens": 300, "cost": 0.0, "models": {"grok-bot-m": {"in": 200, "out": 100, "cost": 0.0, "tokens": 300}}}}
    # 账本：日志已被清理的历史天（含 Codex，本样本没有实时 Codex 日志）、项目名归档、带人民币的 DeepSeek Harness
    ledger = {"v": 1, "tools": {
        "codex": {"2026-11-20": {"in": 900000, "cached": 800000, "out": 20000, "reason": 100, "cost": 4.5, "hours": h,
                                  "models": {"gpt-6.1-terra": {"in": 100000, "out": 20000, "cr": 800000, "cw": 0, "reason": 100, "cost": 4.5}}}},
        "claude": {"2026-11-20": {"in": 10, "out": 20, "cr": 30, "cw": 40, "cost": 2.0, "projects": ["Old Project", "Another One"]},
                   "2026-12-15": {"in": 1, "out": 1, "cr": 1, "cw": 1, "cost": 0.01}},
        "copilot": {"2026-12-05": {"out": 777, "reason": 3, "cost": 0.4}},
        "codebuddy": {"2026-12-03": {"in": 70, "out": 80, "credits": 3.5, "cost": 0.0}},
        "deepseek_harness": {"2026-10-20": {"in": 10, "out": 5, "cr": 100, "cost": 0.3, "cost_cny": 2.16,
                                             "models": {"deepseek-flash": {"in": 10, "out": 5, "cr": 100, "cost": 0.3, "cost_cny": 2.16}}}},
        "qodercli": {"2026-11-27": {"in": 5, "out": 5, "cr": 5, "cw": 5}},
        "qoder_ide": {"2026-11-29": {"in": 900, "out": 150}},
    }}
    return cache, ledger


def freeze(old):
    class Date(date):
        @classmethod
        def today(cls):
            return cls(TODAY.year, TODAY.month, TODAY.day)

    old.date = Date


def run_old(old, cache):
    outputs = {"daily": {}, "wrapped": {}, "dashboard": {}}
    old._load_dashboard_cache = lambda: cache
    old._grok_bot_export_path = lambda: None
    old._grok_bot_provider_days_cache_key = lambda: "_grok_bot_provider_days"
    for period in PERIODS:
        outputs["daily"][period] = old.build_daily_costs(period, refresh=False, _cache=cache)
        outputs["wrapped"][period] = old.build_wrapped(period, refresh=False, _cache=cache)
        outputs["dashboard"][period] = {**outputs["daily"][period], "wrapped": outputs["wrapped"][period]}
    import contextlib
    import io
    buffer = io.StringIO()
    with contextlib.redirect_stdout(buffer):
        old.projects()
    outputs["projects"] = json.loads(buffer.getvalue())
    return outputs


def merge_into(target, source):
    for key, value in source.items():
        if key in ("projects", "hours"):
            continue
        if isinstance(value, dict):
            merge_into(target.setdefault(key, {}), value)
        elif isinstance(value, (int, float)) and not isinstance(value, bool):
            target[key] = target.get(key, 0) + value
        elif key not in target:
            target[key] = value


def new_days(old, cache):
    """旧缓存形状 → 新采集器各工具逐日表（只含用量，不含 hours / projects）。"""
    tools = {}

    def entry_days(name, key="days"):
        merged = {}
        for entry in (cache.get(name) or {}).values():
            if isinstance(entry, dict):
                for day_key, value in (entry.get(key) or {}).items():
                    merge_into(merged.setdefault(day_key, {}), copy.deepcopy(value))
        return merged

    for name in ("claude", "pi", "prime_agent", "kimicode", "musecode", "cmdcode", "hermes", "opencode", "zcode",
                 "mimocode", "devin", "minimax"):
        tools[name] = {"days": entry_days(name)}
    for name in ("workbuddy", "workbuddy_ai", "codebuddy", "deepseek_harness"):
        days = {}
        for _path, _entry, record in (old._iter_workbuddy_records if name != "deepseek_harness"
                                      else old._iter_deepseek_harness_records)(cache[name]):
            row = days.setdefault(record["date"], {})
            usage = {k: record.get(k, 0) for k in ("in", "out", "cr", "cw", "reason", "cost", "credits", "cost_cny")}
            merge_into(row, usage)
            merge_into(row.setdefault("models", {}).setdefault(record["model"], {}), usage)
        tools[name] = {"days": days}
    days = {}
    for entry in cache["qwencode"]["entries"]:
        merge_into(days.setdefault(entry["date"], {}), {k: entry.get(k, 0) for k in ("in", "out", "cr", "reason", "cost")})
        merge_into(days[entry["date"]].setdefault("models", {}), copy.deepcopy(entry["models"]))
    tools["qwencode"] = {"days": days}
    tools["openclaw"] = {"days": copy.deepcopy(cache["openclaw"]["_selected_days"])}
    qoder = next(iter(cache["qoder"].values()))
    tools["qoderwork"] = {"days": entry_days("qoder"), "model": qoder["model"]}
    tools["qoder"] = {"days": entry_days("qoder_ide"), "model": next(iter(cache["qoder_ide"].values()))["model"]}
    tools["qodercli"] = {"days": copy.deepcopy(cache["qodercli"]["_usage_days"])}
    tools["qodercli_cn"] = {"days": copy.deepcopy(cache["qodercli_cn"]["_usage_days"])}
    tools["gemini"] = {"days": copy.deepcopy(cache["_gemini_dashboard_days"])}
    tools["grok"] = {"days": copy.deepcopy(cache["_grok_dashboard_days"])}
    tools["copilot"] = {"days": {}}
    tools["codex"] = {"days": {}, "reserve_days": {}}
    return tools


# ---------------------------------------------------------------- 额度周期详情

TZ = "Asia/Shanghai"   # 周期边界落在半天，结果和时区有关，样本和测试都钉死时区


def quota_scenario():
    from datetime import datetime, timedelta
    import time as _time
    os.environ["TZ"] = TZ
    _time.tzset()
    now = int(datetime(2026, 12, 15, 12, 0).timestamp())
    week = 7 * 86400
    codex_reset = now + 2 * 86400 + 3 * 3600
    claude_reset = now + 86400 + 5400
    org_a, org_b = "aaaaaaaa-0000-4000-8000-000000000001", "bbbbbbbb-0000-4000-8000-000000000002"
    anchors = {"anchors": {
        "codex": [{"reset": codex_reset - k * week, "first_seen": codex_reset - k * week - week, "last_seen": codex_reset - k * week - 60,
                   "max_used": [40.0, 88.0, 5.0, 61.0][k], "window": "week", "confirmed_reset": True} for k in range(4)],
        "grok": [{"reset": now + 20 * 86400, "first_seen": now - 5 * 86400, "last_seen": now - 100, "max_used": 12.0, "window": "month"}],
        f"claude@{org_a}": [{"reset": claude_reset - k * week, "first_seen": claude_reset - (k + 1) * week, "last_seen": claude_reset - k * week - 30,
                              "max_used": [30.0, 70.0, 2.5][k], "window": "week", "confirmed_reset": True} for k in range(3)],
        f"claude@{org_b}": [{"reset": claude_reset + 3600 - k * week, "first_seen": claude_reset - (k + 1) * week, "last_seen": claude_reset - k * week - 30,
                              "max_used": [10.0, 3.0][k], "window": "week", "confirmed_reset": True} for k in range(2)]}}
    days = [(datetime(2026, 11, 20) + timedelta(days=i)).date().isoformat() for i in range(27)]
    spread = [10, 20, 30, 40, 50, 60, 70, 80, 90, 100, 90, 80, 70, 60, 50, 40, 30, 20, 10, 0, 0, 5, 15, 25, 35, 45, 55]
    codex_days = {d: {"in": 1000 * (i + 1), "cached": 600 * (i + 1), "out": 100 * (i + 1), "reason": 5, "cost": round(0.5 * (i + 1), 4),
                      "hours": [(i + 1) * 40 + h for h in range(24)]} for i, d in enumerate(days)}
    claude_days = {d: {"in": 10 * (i + 1), "out": 20 * (i + 1), "cr": 300 * (i + 1), "cw": 40 * (i + 1), "cost": round(0.3 * (i + 1), 4)}
                   for i, d in enumerate(days)}
    grok_days = {d: {"in": 100, "out": 50, "cr": 400, "reason": 10, "cost": 0.05, "tokens": 600} for d in days[10:]}
    wb_days = {d: {"in": 100, "out": 50, "cr": 0, "cw": 0, "credits": 1.25, "cost": 0.01} for d in days[12:]}
    peer_codex = {d: {"in": 500 * (i + 1), "cached": 100, "out": 50 * (i + 1), "cost": round(0.2 * (i + 1), 4)} for i, d in enumerate(days[5:])}
    peer = {"_device": "Air", "_ledger": {"tools": {"codex": peer_codex, "claude": claude_days}},
            "_quota_anchors": {"codex": [{"reset": codex_reset - 5 * week, "first_seen": codex_reset - 6 * week, "last_seen": codex_reset - 5 * week - 9,
                                          "max_used": 33.0, "window": "week", "confirmed_reset": True}]},
            "codex": {"pw": 51.0, "rw": codex_reset + 20, "q_updated": now - 600},
            "grok": {"pct": 14.0, "reset": now + 20 * 86400 + 5, "window": "month", "q_updated": now - 300}}
    payload = {"claude": {"q7": 31.0, "q7_reset": claude_reset, "q_updated": now - 120,
                          "accounts": [{"org": org_a, "number": 1, "q7": 31.0, "q7_reset": claude_reset, "q_updated": now - 120},
                                       {"org": org_b, "number": 2, "q7": 11.0, "q7_reset": claude_reset + 3600, "q_updated": now - 4000}]},
               "codex": {"pw": 62.5, "rw": codex_reset + 10, "q_updated": now - 60},
               "grok": {"window": "month", "pct": 13.0, "reset": now + 20 * 86400 + 2, "stale": False, "q_updated": now - 90}}
    history = {"version": 1, "points": [
        {"timestamp": codex_reset - week + 3600 * k, "codexWeekRemaining": 100 - (40 + k)} for k in range(1, 4)]
        + [{"timestamp": claude_reset - week + 7200, "claudeWeekRemaining": 25.0, "claudeOrg": org_a}]}
    accounts_file = {"accounts": {org_a: {"number": 1, "q7": 31.0, "q7Reset": claude_reset, "updated": now - 120},
                                  org_b: {"number": 2, "q7": 11.0, "q7Reset": claude_reset + 3600, "updated": now - 4000}},
                     "timeline": [{"t": now - 10 * 86400, "org": org_a}, {"t": now - 4 * 86400, "org": org_b}, {"t": now - 2 * 86400, "org": org_a}]}
    claude_paths = ["/logs/claude/s1.jsonl", "/logs/claude/s2.jsonl", "/logs/claude/s2/subagents/x.jsonl", "/logs/claude/s3.jsonl"]

    def day_of(ts):
        return datetime.fromtimestamp(ts).date().isoformat()

    claude_events = []
    for k in range(400):
        ts = now - k * 3 * 3600 - 17
        claude_events.append([ts, day_of(ts), 100 + k, round(0.01 * (1 + k % 7), 4), claude_paths[k % 4]])
    codex_events = []
    for k in range(400):
        ts = now - k * 3 * 3600 - 5
        codex_events.append([ts, day_of(ts), 50 + 3 * k, round(0.002 * (1 + k % 5), 4)])
    return {"now": now, "anchors": anchors, "history": history, "accounts_file": accounts_file, "payload": payload,
            "ledger": {"v": 1, "tools": {"codex": codex_days, "claude": claude_days, "grok": grok_days, "workbuddy": wb_days}},
            "config": {"device_id": "me", "sync_dir": "SYNC"}, "peers": {"Air.json": peer, "me.json": {"_device": "me", "_ledger": {"tools": {"codex": codex_days}}}},
            "file_orgs": {claude_paths[0]: [org_a], claude_paths[1]: [org_b], claude_paths[2]: [], claude_paths[3]: [org_a, org_b]},
            "claude_events": claude_events, "codex_events": codex_events}


def write_quota_state(root, scenario):
    """把样本摆成 ~/.tokei 的样子（root 当 HOME）。返回 .tokei 目录。"""
    state = os.path.join(root, ".tokei")
    sync = os.path.join(state, "sync")
    os.makedirs(sync, exist_ok=True)
    for name, value in (("quota_cycles.json", scenario["anchors"]), ("quota_history.json", scenario["history"]),
                        ("claude_accounts.json", scenario["accounts_file"]),
                        ("config.json", dict(scenario["config"], sync_dir=sync))):
        with open(os.path.join(state, name), "w", encoding="utf-8") as handle:
            json.dump(value, handle)
    for name, value in scenario["peers"].items():
        with open(os.path.join(sync, name), "w", encoding="utf-8") as handle:
            json.dump(value, handle)
    return state


def make_quota_fixture(work):
    import time as _time
    scenario = quota_scenario()
    root = os.path.join(work, "quota-home")
    state = write_quota_state(root, scenario)
    os.environ["HOME"] = root
    old = commands.load_old(root)
    now = scenario["now"]

    class Frozen(old.datetime):
        @classmethod
        def now(cls, tz=None):
            moment = old.datetime.fromtimestamp(now)
            return moment.astimezone(tz) if tz else moment

    old.datetime = Frozen
    old._load_ledger = lambda: copy.deepcopy(scenario["ledger"])
    paths = list(scenario["file_orgs"])
    old._quota_detail_inputs = lambda: (copy.deepcopy(scenario["payload"]), {"claude": {p: {} for p in paths}})
    old._claude_file_orgs = lambda found, cache_path=None: {p: v for p, v in scenario["file_orgs"].items() if p in found}
    old._quota_claude_events = lambda cache=None, with_path=False: [tuple(e) if with_path else tuple(e[:4]) for e in scenario["claude_events"]]
    old._quota_codex_events = lambda spans, cache=None: [tuple(e) for e in scenario["codex_events"]]
    expected = old.build_quota_detail()
    with open(os.path.join(state, "quota_cycles.json"), encoding="utf-8") as handle:
        anchors_after = json.load(handle)
    scenario_out = {k: v for k, v in scenario.items()}
    return scenario_out, {"detail": expected, "anchors_after": anchors_after}


def main():
    sys.argv = [sys.argv[0]]
    work = os.path.join(OUT, ".work")
    os.makedirs(work, exist_ok=True)
    os.environ["TOKEI_CACHE_DIR"] = os.path.join(work, "cache")
    os.environ["HOME"] = work
    old = commands.load_old(work)
    freeze(old)
    cache, ledger = scenario()
    old._LEDGER_CACHE.update(data=copy.deepcopy(ledger), dirty=False, urgent=False, readonly=True)
    expected = run_old(old, copy.deepcopy(cache))
    tools = new_days(old, cache)
    extras = commands.derive_extras(old, cache)
    commands.inject(tools, extras)
    provider = {"cursor": cache["_cursor_provider_days"], "zai": cache["_zai_provider_days"],
                "grok_bot": cache["_grok_bot_provider_days"]}
    inputs = {"today": TODAY.isoformat(), "tools": tools, "ledger": ledger, "provider_days": provider}
    quota_in, quota_out = make_quota_fixture(work)
    for name, value in (("inputs.json", inputs), ("expected.json", expected),
                        ("quota_scenario.json", quota_in), ("quota_expected.json", quota_out)):
        with open(os.path.join(OUT, name), "w", encoding="utf-8") as handle:
            json.dump(value, handle, ensure_ascii=False, indent=1, sort_keys=True, default=sorted)
            handle.write("\n")
    import shutil
    shutil.rmtree(work, ignore_errors=True)
    print("样本已生成：", OUT)


if __name__ == "__main__":
    main()
