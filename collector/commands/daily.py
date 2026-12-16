"""统计页的按天、按模型成本表（`--daily-costs`）。规格见 docs/collector-spec/commands.md 第 2 节。"""

from datetime import timedelta

from ..core.models import display_name
from .inputs import LEDGER_NAMES, LEDGER_TOKEN_FIELDS, TOKEN_FIELDS, token_total

_ZERO_FIELDS = ("c_in", "c_out", "c_cr", "c_cw", "x_in", "x_out", "x_cached", "x_reason",
                "xr_in", "xr_out", "xr_cached", "xr_reason", "p_in", "p_out", "p_cr", "p_cw", "p_reason",
                "pa_in", "pa_out", "pa_cr", "pa_cw", "pa_reason", "w_in", "w_out", "w_cr", "w_cw",
                "wa_in", "wa_out", "wa_cr", "wa_cw", "cb_in", "cb_out", "cb_cr", "cb_cw",
                "d_in", "d_out", "d_cr", "d_cw", "d_reason", "q_in", "q_out", "q_cr", "q_reason",
                "g_in", "g_out", "g_cr", "g_cw", "g_reason", "tokens", "sessions")
_COST_COLUMNS = ("claude", "codex", "codex_reserve", "gemini", "grok", "zcode", "mimocode", "devin", "minimax",
                 "pi", "workbuddy", "workbuddy_ai", "codebuddy", "deepseek_harness", "opencode", "qwencode",
                 "kimicode", "musecode", "cmdcode", "copilot", "prime_agent", "hermes", "openclaw")
# 账本里这些工具的成本列参与「取较大值」合并
_LEDGER_COST_COLUMNS = frozenset((
    "claude", "codex", "codex_reserve", "gemini", "grok", "hermes", "openclaw", "zcode", "mimocode", "devin",
    "minimax", "pi", "workbuddy", "workbuddy_ai", "codebuddy", "deepseek_harness", "opencode", "qwencode",
    "musecode", "cmdcode", "copilot"))
_PROVIDER_FIELDS = ("in", "out", "cr", "cw", "reason")


def period_cutoff(period, today):
    if period == "1d":
        return today.isoformat()
    if period == "7d":
        return (today - timedelta(days=today.weekday())).isoformat()
    if period == "30d":
        return today.replace(day=1).isoformat()
    if period == "365d":
        return today.replace(month=1, day=1).isoformat()
    return None


def number(value, default=0):
    """旧脚本的 day.get(key, 0)：缺省按 0；这里额外挡掉非数字，避免一条坏数据拖垮整页。"""
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return default
    return value


def gemini_tokens(day):
    input_total = int(number(day.get("in")))
    cached = min(int(number(day.get("cached"))), input_total)
    return max(input_total - cached, 0) + cached + int(number(day.get("out"))) + int(number(day.get("thoughts")))


def muse_tokens(usage):
    return sum(number(usage.get(key)) for key in ("in", "out", "cr", "cw"))


def openclaw_tokens(usage):
    return sum(number(usage.get(key)) for key in ("in", "out", "cr", "cw"))


def ledger_day_total(day):
    return sum(float(v) for k, v in day.items()
               if isinstance(v, (int, float)) and not isinstance(v, bool)
               and k not in ("cost", "cost_cny") and not k.startswith("_"))


def ledger_token_sum(day, tool=None):
    total = 0
    for field in LEDGER_TOKEN_FIELDS:
        if tool in ("codex", "codex_reserve", "openclaw", "musecode") and field == "reason":
            continue
        value = day.get(field)
        if isinstance(value, (int, float)) and not isinstance(value, bool):
            total += int(value)
    return total


def codex_days(inputs, reserve=False):
    """Codex 主账 / Reserve 的逐日表：账本里更完整的那天取账本。"""
    live = dict(inputs.days("codex", "reserve_days" if reserve else "days"))
    for day_key, kept in inputs.ledger("codex_reserve" if reserve else "codex").items():
        if not isinstance(kept, dict):
            continue
        if day_key not in live or ledger_day_total(kept) >= ledger_day_total(live[day_key]):
            live[day_key] = kept
    return live


def cny_breakdown(inputs, cutoff=None):
    """只算原生人民币：DeepSeek Harness 和 OpenCode，账本里带 cost_cny 的天优先。"""
    by_tool = {"deepseek_harness": {}, "opencode": {}}
    for tool in by_tool:
        for day_key, day in inputs.days(tool).items():
            amounts = by_tool[tool].setdefault(day_key, {})
            for model, usage in (day.get("models") or {}).items():
                amounts[model] = amounts.get(model, 0.0) + usage.get("cost_cny", 0.0)
        for day_key, record in inputs.ledger(tool).items():
            if isinstance(record, dict) and "cost_cny" in record:
                by_tool[tool][day_key] = {model: usage.get("cost_cny", 0.0)
                                          for model, usage in (record.get("models") or {}).items()}
    daily, models, daily_tools = {}, {}, {}
    for tool, days in by_tool.items():
        for day_key, amounts in days.items():
            if cutoff and day_key < cutoff:
                continue
            daily[day_key] = daily.get(day_key, 0.0) + sum(amounts.values())
            daily_tools.setdefault(day_key, {})[tool] = sum(amounts.values())
            for model, amount in amounts.items():
                key = (tool, display_name(model))
                models[key] = models.get(key, 0.0) + amount
    return daily, models, daily_tools


class _Builder:
    def __init__(self, inputs, cutoff):
        self.inputs = inputs
        self.cutoff = cutoff
        self.days = {}
        self.models = {}
        self.live_tokens = {}

    def day(self, day_key):
        if day_key not in self.days:
            row = {column: 0.0 for column in _COST_COLUMNS}
            row.update({field: 0 for field in _ZERO_FIELDS})
            row["cb_credits"] = 0.0
            self.days[day_key] = row
        return self.days[day_key]

    def keep(self, day_key):
        return not (self.cutoff and day_key < self.cutoff)

    def add_tokens(self, row, day_key, tool, amount):
        row["tokens"] += amount
        per_tool = self.live_tokens.setdefault(day_key, {})
        per_tool[tool] = per_tool.get(tool, 0) + amount

    def model(self, name, tool, extra=()):
        row = self.models.get(name)
        if row is None:
            row = {"cost": 0.0, "in": 0, "out": 0, "cr": 0, "cw": 0, "reason": 0, "tool": tool}
            for key in extra:
                row[key] = 0.0
            self.models[name] = row
        return row

    def add_model_usage(self, name, tool, usage, fields=TOKEN_FIELDS, cost=True):
        row = self.model(name, tool)
        if cost:
            row["cost"] += usage.get("cost", 0)
        for field in fields:
            row[field] += usage.get(field, 0)

    def standard(self, days, tool, suffix, counter=token_total, cost=True, fields=TOKEN_FIELDS):
        for day_key, day in days.items():
            if not self.keep(day_key):
                continue
            row = self.day(day_key)
            if cost:
                row[tool] += day.get("cost", 0)
            self.add_tokens(row, day_key, tool, counter(day))
            for model_name, usage in (day.get("models") or {}).items():
                name = f"{display_name(model_name)} ({suffix})" if suffix else display_name(model_name)
                self.add_model_usage(name, tool, usage, fields, cost)


def _prefixed(builder, days, tool, prefix, suffix, with_reason, counter=token_total, credits=False):
    for day_key, day in days.items():
        if not builder.keep(day_key):
            continue
        row = builder.day(day_key)
        row[tool] += day.get("cost", 0)
        for field in ("in", "out", "cr", "cw") + (("reason",) if with_reason else ()):
            row[f"{prefix}_{field}"] += day.get(field, 0)
        if credits:
            row["cb_credits"] += day.get("credits", 0)
        builder.add_tokens(row, day_key, tool, counter(day))
        for model_name, usage in (day.get("models") or {}).items():
            name = f"{display_name(model_name)} ({suffix})"
            row_model = builder.model(name, tool, extra=("credits",))
            row_model["cost"] += usage.get("cost", 0)
            for field in TOKEN_FIELDS:
                row_model[field] += usage.get(field, 0)
            row_model["credits"] += usage.get("credits", 0)


def build_daily_costs(inputs, period="all"):
    cutoff = period_cutoff(period, inputs.today)
    b = _Builder(inputs, cutoff)

    # Claude：四项 token，模型行没有 reason
    for day_key, day in inputs.days("claude").items():
        if not b.keep(day_key):
            continue
        row = b.day(day_key)
        row["claude"] += day.get("cost", 0)
        for field in ("in", "out", "cr", "cw"):
            row[f"c_{field}"] += day.get(field, 0)
        b.add_tokens(row, day_key, "claude", sum(day.get(f, 0) for f in ("in", "out", "cr", "cw")))
        for model_name, usage in (day.get("models") or {}).items():
            model = b.model(display_name(model_name), "claude")
            model["cost"] += usage.get("cost", 0)
            for field in ("in", "out", "cr", "cw"):
                model[field] += usage.get(field, 0)

    for reserve, tool, prefix, suffix in ((False, "codex", "x", "Codex"), (True, "codex_reserve", "xr", "Codex Reserve")):
        for day_key, day in codex_days(inputs, reserve).items():
            if not b.keep(day_key):
                continue
            row = b.day(day_key)
            row[tool] += day.get("cost", 0)
            for field in ("in", "out", "cached", "reason"):
                row[f"{prefix}_{field}"] += day.get(field, 0)
            b.add_tokens(row, day_key, tool, day.get("in", 0) + day.get("out", 0))
            for model_name, usage in (day.get("models") or {}).items():
                b.add_model_usage(f"{display_name(model_name)} ({suffix})", tool, usage)

    for day_key, day in inputs.days("gemini").items():
        if not b.keep(day_key):
            continue
        row = b.day(day_key)
        row["gemini"] += day.get("cost", 0)
        b.add_tokens(row, day_key, "gemini", gemini_tokens(day))
        for model_name, usage in (day.get("models") or {}).items():
            cached = min(int(number(usage.get("cached"))), int(number(usage.get("in"))))
            model = b.model(f"{display_name(model_name)} (Gemini)", "gemini")
            model["cost"] += usage.get("cost", 0)
            model["in"] += max(int(number(usage.get("in"))) - cached, 0)
            model["out"] += int(number(usage.get("out")))
            model["cr"] += cached
            model["reason"] += int(number(usage.get("thoughts")))

    for day_key, day in inputs.days("prime_agent").items():
        if not b.keep(day_key):
            continue
        row = b.day(day_key)
        row["prime_agent"] += day.get("cost", 0)
        for field in TOKEN_FIELDS:
            row[f"pa_{field}"] += day.get(field, 0)
        b.add_tokens(row, day_key, "prime_agent", token_total(day))
        for model_name, usage in (day.get("models") or {}).items():
            b.add_model_usage(f"{display_name(model_name)} (Prime Agent)", "prime_agent", usage)

    for day_key, day in inputs.days("grok").items():
        if not b.keep(day_key):
            continue
        row = b.day(day_key)
        row["grok"] += day.get("cost", 0)
        for field in TOKEN_FIELDS:
            row[f"g_{field}"] += day.get(field, 0)
        b.add_tokens(row, day_key, "grok", token_total(day))
        for model_name, usage in (day.get("models") or {}).items():
            model = b.model(f"{display_name(model_name)} (Grok Build)", "grok")
            model["cost"] += usage.get("cost", 0)
            for field in TOKEN_FIELDS:
                model[field] += int(number(usage.get(field)))

    for day_key, day in inputs.days("pi").items():
        if not b.keep(day_key):
            continue
        row = b.day(day_key)
        row["pi"] += day.get("cost", 0)
        for field in TOKEN_FIELDS:
            row[f"p_{field}"] += day.get(field, 0)
        b.add_tokens(row, day_key, "pi", token_total(day))
        for model_name, usage in (day.get("models") or {}).items():
            b.add_model_usage(f"{display_name(model_name)} (Pi)", "pi", usage)

    b.standard(inputs.days("opencode"), "opencode", "OpenCode")
    for tool, suffix in (("zcode", "ZCode"), ("mimocode", "MiMoCode"), ("devin", "Devin"),
                         ("minimax", "MiniMax Code")):
        b.standard(inputs.days(tool), tool, suffix)

    _prefixed(b, inputs.days("workbuddy"), "workbuddy", "w", "WorkBuddy", False)
    _prefixed(b, inputs.days("workbuddy_ai"), "workbuddy_ai", "wa", "WorkBuddy Intl.", False)
    _prefixed(b, inputs.days("codebuddy"), "codebuddy", "cb", "CodeBuddy", False, credits=True)
    _prefixed(b, inputs.days("deepseek_harness"), "deepseek_harness", "d", "DeepSeek Harness", True)

    for day_key, day in inputs.days("qwencode").items():
        if not b.keep(day_key):
            continue
        row = b.day(day_key)
        row["qwencode"] += day.get("cost", 0)
        for field in ("in", "out", "cr", "reason"):
            row[f"q_{field}"] += day.get(field, 0)
        b.add_tokens(row, day_key, "qwencode", token_total(day))
        for model_name, usage in (day.get("models") or {}).items():
            b.add_model_usage(f"{display_name(model_name)} (Qwen Code)", "qwencode", usage)

    b.standard(inputs.days("kimicode"), "kimicode", "Kimi Code", cost=False)
    b.standard(inputs.days("musecode"), "musecode", "Muse Code", counter=muse_tokens)
    b.standard(inputs.days("cmdcode"), "cmdcode", "Command Code")
    b.standard(inputs.days("hermes"), "hermes", "Hermes")
    b.standard(inputs.days("openclaw"), "openclaw", "OpenClaw", counter=openclaw_tokens)

    # Qoder 系：没有成本，只有 token
    for day_key, day in inputs.days("qoderwork").items():
        if not b.keep(day_key):
            continue
        row = b.day(day_key)
        b.add_tokens(row, day_key, "qoderwork", day.get("in", 0) + day.get("out", 0))
        model = b.model(f"{display_name(inputs.tools['qoderwork'].get('model') or 'QoderWork')} (QoderWork)",
                        "qoderwork")
        model["in"] += day.get("in", 0)
        model["out"] += day.get("out", 0)
    for day_key, day in inputs.days("qoder").items():
        if not b.keep(day_key):
            continue
        row = b.day(day_key)
        input_total, cached, output = day.get("in", 0), day.get("cached", 0), day.get("out", 0)
        b.add_tokens(row, day_key, "qoder_ide", input_total + output)
        model = b.model(f"{display_name(inputs.tools['qoder'].get('model') or 'Qoder')} (Qoder)", "qoder")
        model["in"] += max(input_total - cached, 0)
        model["out"] += output
        model["cr"] += cached
    for tool, label in (("qodercli", "Qoder CLI"), ("qodercli_cn", "Qoder CN")):
        b.standard(inputs.days(tool), tool, label, cost=False, fields=("in", "out", "cr", "cw"))

    _merge_ledger(b)
    return _output(b, inputs, cutoff)


def _merge_ledger(b):
    """账本是同一份数据的高水位存档：逐工具逐日取较大值，被清理的历史天由账本补回。
    成本直接与当天成本列比大小；token 只补账本超出实时的差额。绝不相加。"""
    for tool, tool_days in b.inputs.ledger_tools.items():
        if not isinstance(tool_days, dict):
            continue
        column = tool if tool in _LEDGER_COST_COLUMNS else None
        for day_key, day in tool_days.items():
            if not isinstance(day, dict) or not b.keep(day_key):
                continue
            ledger_tokens = ledger_token_sum(day, tool)
            cost = day.get("cost")
            ledger_cost = float(cost) if isinstance(cost, (int, float)) and not isinstance(cost, bool) else 0.0
            credits = day.get("credits")
            ledger_credits = (float(credits) if isinstance(credits, (int, float))
                              and not isinstance(credits, bool) else 0.0)
            if ledger_tokens <= 0 and ledger_cost <= 0 and ledger_credits <= 0:
                continue
            row = b.day(day_key)
            live = b.live_tokens.get(day_key, {}).get(tool, 0)
            if ledger_tokens > live:
                row["tokens"] += ledger_tokens - live
            if column and ledger_cost > row[column]:
                row[column] = ledger_cost
            if tool == "codebuddy" and ledger_credits > row["cb_credits"]:
                row["cb_credits"] = ledger_credits


def _model_tokens(v):
    tool = v.get("tool")
    if tool in ("codex", "codex_reserve"):
        return v["in"] + v.get("cr", 0) + v["out"]
    if tool == "openclaw":
        return openclaw_tokens(v)
    if tool == "musecode":
        return muse_tokens(v)
    return v["in"] + v["out"] + v.get("cr", 0) + v.get("cw", 0) + v.get("reason", 0)


def _account_rows(inputs, cutoff, specs):
    aggregated = {}
    for days, tool, suffix in specs:
        for day_key, day in days.items():
            if cutoff and day_key < cutoff or not isinstance(day, dict):
                continue
            for raw_name, usage in (day.get("models") or {}).items():
                if not isinstance(usage, dict):
                    continue
                display = display_name(raw_name)
                name = f"{display} ({suffix})" if suffix else display
                model = aggregated.setdefault(name, {"name": name, "cost": 0.0, "in": 0, "out": 0, "cr": 0,
                                                     "cw": 0, "reason": 0, "tokens": 0, "tool": tool})
                parts = {field: _count(usage.get(field)) for field in _PROVIDER_FIELDS}
                model["tokens"] += _count(usage.get("tokens")) or sum(parts.values())
                for field, value in parts.items():
                    model[field] += value
                cost = _float(usage.get("cost"))
                if cost is not None and cost >= 0:
                    model["cost"] += cost
    rows = []
    for model in sorted(aggregated.values(), key=lambda item: (-item["tokens"], item["name"])):
        out_k = model["out"] / 1000 if model["out"] else 0
        rows.append({**model, "cost": round(model["cost"], 2),
                     "cost_per_k": round(model["cost"] / out_k, 3) if out_k > 0 else 0,
                     "out_ratio": round(model["out"] / model["tokens"] * 100, 1) if model["tokens"] > 0 else 0})
    return rows


def _float(value):
    if isinstance(value, bool):
        return None
    if isinstance(value, (int, float)):
        result = float(value)
    elif isinstance(value, str):
        try:
            result = float(value.strip())
        except ValueError:
            return None
    else:
        return None
    return result if result == result and result not in (float("inf"), float("-inf")) else None


def _count(value):
    number_ = _float(value)
    return int(number_) if number_ is not None and number_.is_integer() and number_ >= 0 else 0


def _output(b, inputs, cutoff):
    days, models = b.days, b.models
    codex_total = sum(d["codex"] for d in days.values())
    if codex_total > 0 and not any(v.get("tool") == "codex" for v in models.values()):
        models["GPT-5.5 (Codex)"] = {"cost": round(codex_total, 2), "in": sum(d["x_in"] for d in days.values()),
                                     "out": sum(d["x_out"] for d in days.values()),
                                     "reason": sum(d["x_reason"] for d in days.values()), "tool": "codex"}
    reserve_total = sum(d["codex_reserve"] for d in days.values())
    if reserve_total > 0 and not any(v.get("tool") == "codex_reserve" for v in models.values()):
        models["Luna Reserve (Codex Reserve)"] = {
            "cost": round(reserve_total, 2),
            "in": sum(d["xr_in"] - d["xr_cached"] for d in days.values()),
            "out": sum(d["xr_out"] for d in days.values()), "cr": sum(d["xr_cached"] for d in days.values()),
            "reason": sum(d["xr_reason"] for d in days.values()), "tool": "codex_reserve"}

    total_columns = ("claude", "codex", "codex_reserve", "gemini", "grok", "zcode", "mimocode", "pi", "workbuddy",
                     "workbuddy_ai", "codebuddy", "deepseek_harness", "opencode", "qwencode", "kimicode",
                     "musecode", "cmdcode", "copilot", "prime_agent", "hermes", "openclaw", "devin", "minimax")
    shown = ("claude", "codex", "codex_reserve", "gemini", "grok", "hermes", "openclaw", "zcode", "mimocode",
             "devin", "minimax", "pi", "workbuddy", "workbuddy_ai", "codebuddy", "deepseek_harness", "qwencode",
             "kimicode", "musecode", "cmdcode", "copilot", "prime_agent")
    counters = ("c_in", "c_out", "c_cr", "c_cw", "x_in", "x_out", "x_cached", "x_reason", "xr_in", "xr_out",
                "xr_cached", "xr_reason", "p_in", "p_out", "p_cr", "p_cw", "p_reason", "pa_in", "pa_out", "pa_cr",
                "pa_cw", "pa_reason", "w_in", "w_out", "w_cr", "w_cw", "wa_in", "wa_out", "wa_cr", "wa_cw",
                "cb_in", "cb_out", "cb_cr", "cb_cw")
    after = ("d_in", "d_out", "d_cr", "d_cw", "d_reason", "q_in", "q_out", "q_cr", "q_reason",
             "g_in", "g_out", "g_cr", "g_cw", "g_reason")
    daily = []
    for day_key, v in sorted(days.items()):
        row = {"date": day_key}
        for column in shown:
            row[column] = round(v[column], 2)
        row["total"] = round(sum(v[column] for column in total_columns), 2)
        for column in counters:
            row[column] = v[column]
        row["cb_credits"] = round(v["cb_credits"], 3)
        for column in after:
            row[column] = v[column]
        row["tokens"] = v["tokens"]
        daily.append(row)

    model_list = []
    for name, v in sorted(models.items(), key=lambda kv: (-kv[1]["cost"], -_model_tokens(kv[1]))):
        total_tok = _model_tokens(v)
        if v["cost"] <= 0 and total_tok <= 0:
            continue
        out_k = v["out"] / 1000 if v["out"] else 0
        model_list.append({"name": name, "cost": round(v["cost"], 2), "in": v["in"], "out": v["out"],
                           "cr": v.get("cr", 0), "cw": v.get("cw", 0), "reason": v.get("reason", 0),
                           "credits": round(v.get("credits", 0), 3), "tokens": total_tok, "tool": v["tool"],
                           "cost_per_k": round(v["cost"] / out_k, 3) if out_k > 0 else 0,
                           "out_ratio": round(v["out"] / total_tok * 100, 1) if total_tok > 0 else 0})

    provider = inputs.provider_days
    if provider.get("grok_bot") is not None:
        model_list.extend(_account_rows(inputs, cutoff, ((provider.get("grok_bot") or {}, "grok_bot", None),)))
    provider_models = _account_rows(inputs, cutoff, ((provider.get("cursor") or {}, "cursor", "Cursor 账号"),
                                                     (provider.get("zai") or {}, "zai", "z.ai 账号")))

    cny_days, cny_models, cny_tools = cny_breakdown(inputs, cutoff)
    for row in daily:
        row["cost_cny"] = cny_days.get(row["date"], 0.0)
        row["cny_by_tool"] = cny_tools.get(row["date"], {})
    for model in model_list:
        model["cost_cny"] = cny_models.get((model["tool"], model["name"].rsplit(" (", 1)[0]), 0.0)
    return {"daily": daily, "models": model_list, "provider_models": provider_models}
