#!/usr/bin/env python3
"""Read-only ledger structure check. An explicit path is always required.

No collector import, network, recovery, lock creation or writes. Diagnostics use
ordinal locations so projects, source IDs and account labels are not printed.
Date gaps and large counters are warnings, not proof of data loss.
"""
import argparse
from collections import Counter
from datetime import date
import json
import math
from pathlib import Path
import sys

TOKEN_FIELDS = {"in", "out", "cr", "cw", "reason", "cached", "thoughts", "tokens", "est"}
COUNTERS = TOKEN_FIELDS | {"calls", "tools", "turns", "messages", "usage_calls", "duration", "sub_agents"}
MONEY = {"cost", "cost_cny", "credits"}


def check(path, max_bytes=128 * 1024 * 1024, large_value=10**12):
    issues = []
    stats = {"tools": 0, "days": 0, "sources": 0, "bytes": 0}

    def report(code, location="root", severity="error"):
        issues.append({"code": code, "location": location, "severity": severity})

    def pairs(items):
        obj = {}
        for key, value in items:
            if key in obj:
                report("duplicate_json_key")
            obj[key] = value
        return obj

    def reject_constant(_):
        raise ValueError("non-finite JSON number")

    def finite_float(value):
        parsed = float(value)
        if not math.isfinite(parsed):
            raise ValueError("non-finite JSON number")
        return parsed

    if type(max_bytes) is not int or not 0 < max_bytes <= 1024 * 1024 * 1024:
        report("invalid_size_limit")
        return {"stats": stats, "issues": issues}
    try:
        # Bounded read also catches growth after stat, and accepts ordinary files only.
        path = Path(path)
        if not path.is_file():
            raise OSError("not a file")
        with path.open("rb") as stream:
            raw = stream.read(max_bytes + 1)
        stats["bytes"] = len(raw)
        if len(raw) > max_bytes:
            report("size_limit")
            return {"stats": stats, "issues": issues}
        ledger = json.loads(raw, object_pairs_hook=pairs, parse_constant=reject_constant,
                            parse_float=finite_float)
    except (ValueError, UnicodeError, RecursionError):
        report("invalid_json")
        return {"stats": stats, "issues": issues}
    except OSError:
        report("unreadable_file")
        return {"stats": stats, "issues": issues}

    if not isinstance(ledger, dict):
        report("invalid_root")
        return {"stats": stats, "issues": issues}
    if type(ledger.get("v")) is not int or ledger["v"] != 1:
        report("unsupported_schema")
    tools = ledger.get("tools")
    if not isinstance(tools, dict):
        report("invalid_tools")
        return {"stats": stats, "issues": issues}
    for key, value in ledger.items():
        if key.endswith("_schema") and (type(value) is not int or value < 0):
            report("invalid_migration_version")
    if "_restore_generation" in ledger and not isinstance(ledger["_restore_generation"], str):
        report("invalid_restore_generation")

    def number(value, location, integral=False):
        if type(value) not in (int, float) or (type(value) is float and not math.isfinite(value)):
            report("invalid_number", location)
        elif value < 0:
            report("negative_value", location)
        elif integral and int(value) != value:
            report("fractional_counter", location)
        elif value > large_value:
            report("large_value", location, "warning")

    def project_bucket(bucket, location):
        if not isinstance(bucket, dict):
            report("invalid_project_bucket", location)
            return
        for name, item in bucket.items():
            if name == "sessions":
                if not isinstance(item, list) or any(not isinstance(x, str) for x in item):
                    report("invalid_session_list", location + ".sessions")
                elif len(set(item)) != len(item):
                    report("duplicate_session", location + ".sessions")
            elif name == "models":
                if not isinstance(item, dict):
                    report("invalid_models", location + ".models")
                else:
                    for idx, count in enumerate(item.values()):
                        number(count, location + f".models[{idx}]")
            else:
                metric_loc = location + "." + (name if name in COUNTERS | MONEY else "metadata")
                number(item, metric_loc)

    def record(row, location, tool, source=False):
        if not isinstance(row, dict):
            report("invalid_record", location)
            return
        for field, value in row.items():
            loc = location + "." + (field if field in COUNTERS | MONEY else "metadata")
            if field in COUNTERS | MONEY:
                number(value, loc, field in COUNTERS and field != "duration")
            elif field in ("sessions", "usage_sessions"):
                if isinstance(value, list):
                    if any(not isinstance(x, str) for x in value):
                        report("invalid_session_list", location)
                    elif len(set(value)) != len(value):
                        report("duplicate_session", location)
                else:
                    number(value, location + f".{field}", True)
            elif field == "projects":
                if isinstance(value, dict):
                    for idx, bucket in enumerate(value.values()):
                        project_bucket(bucket, location + f".projects[{idx}]")
                elif not isinstance(value, list) or any(not isinstance(x, str) for x in value):
                    report("invalid_project_list", location)
                elif len(set(value)) != len(value):
                    report("duplicate_project", location)
            elif field == "hours":
                if not isinstance(value, list) or len(value) != 24:
                    report("invalid_hours", location)
                else:
                    for h, amount in enumerate(value):
                        number(amount, location + f".hours[{h}]", True)
            elif field == "model_hours":
                if not isinstance(value, dict):
                    report("invalid_model_hours", location)
                else:
                    for m, buckets in enumerate(value.values()):
                        loc = location + f".model_hours[{m}]"
                        if not isinstance(buckets, list) or len(buckets) != 24:
                            report("invalid_hours", loc)
                        else:
                            for h, amount in enumerate(buckets):
                                number(amount, loc + f"[{h}]", True)
            elif field == "models":
                if not isinstance(value, dict):
                    report("invalid_models", location)
                else:
                    for m, model_row in enumerate(value.values()):
                        record(model_row, location + f".models[{m}]", tool, True)
            elif field == "_sources":
                if source or not isinstance(value, dict):
                    report("invalid_sources", location)
                else:
                    stats["sources"] += len(value)
                    for s, source_row in enumerate(value.values()):
                        record(source_row, location + f".sources[{s}]", tool, True)
            elif field.endswith("_version"):
                number(value, location + ".version", True)
            elif type(value) in (int, float):
                number(value, loc)
        if tool in ("codex", "codex_reserve", "gemini", "qoder_ide"):
            # Ledger input includes cached; ranges output has a different schema.
            if all(type(row.get(k, 0)) in (int, float) for k in ("cached", "in")):
                if row.get("cached", 0) > row.get("in", 0):
                    report("cached_exceeds_input", location)
        if tool in ("codex", "codex_reserve", "openclaw", "musecode"):
            if all(type(row.get(k, 0)) in (int, float) for k in ("reason", "out")):
                if row.get("reason", 0) > row.get("out", 0):
                    report("reason_exceeds_output", location)

    for t, (tool, days) in enumerate(tools.items()):
        stats["tools"] += 1
        location = f"tools[{t}]"
        if not isinstance(days, dict):
            report("invalid_days", location)
            continue
        dates = []
        for d, (key, row) in enumerate(days.items()):
            loc = location + f".days[{d}]"
            stats["days"] += 1
            try:
                parsed = date.fromisoformat(key)
                if parsed.isoformat() != key:
                    raise ValueError()
                dates.append(parsed)
                if parsed > date.today():
                    report("future_date", loc, "warning")
            except (TypeError, ValueError):
                report("invalid_date", loc)
            record(row, loc, tool)
        dates.sort()
        if any((b - a).days > 1 for a, b in zip(dates, dates[1:])):
            report("date_gaps_activity_may_be_absent", location, "warning")
    return {"stats": stats, "issues": issues}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("ledger", help="Explicit ledger path; never defaults to ~/.tokei")
    parser.add_argument("--json", action="store_true", help="Output diagnostics without stored data")
    parser.add_argument("--max-mib", type=int, default=128)
    args = parser.parse_args(argv)
    if not 0 < args.max_mib <= 1024:
        parser.error("--max-mib must be between 1 and 1024")
    result = check(args.ledger, max_bytes=args.max_mib * 1024 * 1024)
    result["counts"] = dict(Counter(issue["severity"] for issue in result["issues"]))
    if args.json:
        print(json.dumps(result, ensure_ascii=False))
    else:
        print(json.dumps({"stats": result["stats"], "counts": result["counts"]}))
        for issue in result["issues"]:
            print(f"{issue['severity']}: {issue['code']} at {issue['location']}")
    return 1 if result["counts"].get("error") else 0


if __name__ == "__main__":
    sys.exit(main())
