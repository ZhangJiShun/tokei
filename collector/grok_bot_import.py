"""`--import-grok-bot-usage <账单导出.csv> <起始日>`：把 Grok Bot 的账单导出存成逐日 token 用量。

规格见 docs/collector-spec/shell-sync-pricing.md 第 4 节。存下的文件由统计页（会话 B 的统计命令）并入逐日明细。
"""

import csv
import hashlib
import json
import os
import sys
from datetime import date

from .core import paths
from .core.timeutil import parse_timestamp
from .quotas import common, grok_bot, grok_bot_helper
from .quotas.context import Context

FIELDS = {"in": "prompt-text-tokens", "out": "completion-text-tokens",
          "cr": "cached-prompt-text-tokens", "cw": "cache-write-text-tokens"}
REQUIRED = {"Billing Item ID", "Event Time", "Product", "Charge Category", "Principal ID", "Usage", "Model"}
SCOPE = "grok-bot-billing-export-v1"


def export_path(ctx):
    """当前账号的导出存放位置；额度开关没开、没有账号或没有授权标记返回 None。"""
    if not common.provider_enabled(ctx, "grok_bot"):
        return None
    account = grok_bot.active_account(ctx)
    if not account or grok_bot_helper.authorization_generation(ctx) is None:
        return None
    scope = hashlib.sha256("\0".join((SCOPE, account)).encode("utf-8")).hexdigest()
    return os.path.join(paths.user_dir(), "grok_bot_exports", scope + ".json")


def days_with_exports(ctx, days):
    """逐日表并上账单导出：同一天导出的 token 合计更大才用导出的（导出只补缺口，不叠加）；不改传入的表。"""
    merged = dict(days) if isinstance(days, dict) else {}
    path = export_path(ctx)
    exported = common.load_json(path, {}) if path else {}
    for day, row in (exported.items() if isinstance(exported, dict) else ()):
        if not isinstance(row, dict):
            continue
        current = merged.get(day)
        kept = common.usage_int(current.get("tokens")) if isinstance(current, dict) else 0
        if common.usage_int(row.get("tokens")) > kept:
            merged[day] = row
    return merged


def _count(value):
    number = common.integer(value)
    return number if number is not None and number >= 0 else 0


def _empty_counts():
    return {"in": 0, "out": 0, "cr": 0, "cw": 0, "reason": 0, "cost": 0.0, "credits": 0.0, "cost_cny": 0.0}


def _empty_day():
    return {**_empty_counts(), "models": {}, "tokens": 0, "requests": 0}


def read_export(filename, from_day, today=None):
    """CSV → {日期: {in, out, cr, cw, tokens, requests, cost, models}}。"""
    today = today or date.today()
    days, accounts, seen = {}, set(), set()
    with open(filename, newline="", encoding="utf-8-sig") as handle:
        rows = csv.DictReader(handle)
        if not REQUIRED.issubset(rows.fieldnames or ()):
            raise ValueError("Unrecognized Grok dashboard usage export")
        for row in rows:
            if row["Product"] != "grok-bot" or row["Charge Category"] != "usage":
                continue
            moment = parse_timestamp(row["Event Time"] or "")
            key = row["Billing Item ID"]
            if moment is None or moment.tzinfo is None or not key or not row["Principal ID"]:
                raise ValueError("Missing billing event timestamp or identity")
            accounts.add(row["Principal ID"])
            if len(accounts) > 1:
                raise ValueError("Choose an export for one Grok Bot account")
            day = moment.astimezone().date()
            if day < from_day or day > today or key in seen:
                continue
            seen.add(key)
            usage = json.loads(row["Usage"] or "null")
            if not isinstance(usage, dict):
                raise ValueError("Unrecognized token fields in a Grok Bot billing event")
            counts = {name: _count(usage.get(field)) for name, field in FIELDS.items()}
            total = sum(counts.values())
            if not total:
                continue
            model = row["Model"] or ""
            if not 0 < len(model) <= 200 or not model.isprintable():
                model = "unknown"
            target = days.setdefault(day.isoformat(), _empty_day())
            for name, value in counts.items():
                target[name] += value
            entry = target["models"].setdefault(model, _empty_counts())
            for name, value in counts.items():
                entry[name] += value
            target["tokens"] += total
            target["requests"] += 1
    return days


def run(argv, ctx=None, out=None, err=None, today=None):
    """argv 是 `--import-grok-bot-usage` 之后的两个参数；返回退出码。"""
    out, err = out or sys.stdout, err or sys.stderr
    ctx = ctx or Context()
    try:
        filename, start = argv[:2]
        from_day = date.fromisoformat(start)
        path = export_path(ctx)
        if path is None:
            raise ValueError("An active Grok Bot authorization is required")
        rows = read_export(filename, from_day, today)
        if not rows:
            raise ValueError("The export has no Grok Bot token records in this date range")
        os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
        with open(path + ".lock", "a+b") as lock:
            _lock(lock.fileno())
            saved = common.load_json(path, {})
            saved = dict(saved) if isinstance(saved, dict) else {}
            for day, row in rows.items():
                kept = saved.get(day)
                if row["tokens"] >= _count(kept.get("tokens") if isinstance(kept, dict) else 0):
                    saved[day] = row
            common.write_json(path, saved)
    except (OSError, ValueError, OverflowError, csv.Error) as error:
        print(f"Grok Bot import: {error}", file=err)
        return 1
    print(json.dumps({"from": min(rows), "through": max(rows), "days": len(rows),
                      "tokens": sum(row["tokens"] for row in rows.values()),
                      "events": sum(row["requests"] for row in rows.values())}), file=out)
    return 0


def _lock(fd):
    if os.name == "nt":
        import msvcrt
        msvcrt.locking(fd, msvcrt.LK_LOCK, 1)
    else:
        import fcntl
        fcntl.flock(fd, fcntl.LOCK_EX)
