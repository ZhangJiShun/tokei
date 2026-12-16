"""回顾页（`--wrapped`）与统计页的合并输出（`--dashboard`）。规格见 docs/collector-spec/commands.md 第 3、4 节。"""

import os
from datetime import date

from ..core.models import display_name
from .daily import (build_daily_costs, cny_breakdown, codex_days, gemini_tokens, ledger_token_sum, muse_tokens,
                    number, openclaw_tokens, period_cutoff)
from .inputs import token_total

# (工具名, 模型后缀, 记 token 的函数, 记成本, 项目名缺省值)；顺序与旧脚本一致
_PLAIN = (
    ("hermes", "Hermes", token_total, True, None),
    ("openclaw", "OpenClaw", openclaw_tokens, True, None),
    ("opencode", "OpenCode", token_total, True, None),
    ("zcode", "ZCode", token_total, True, None),
    ("mimocode", "MiMoCode", token_total, True, None),
    ("devin", "Devin", token_total, True, None),
    ("minimax", "MiniMax Code", token_total, True, None),
    ("qwencode", "Qwen Code", token_total, True, None),
    ("kimicode", "Kimi Code", token_total, False, "Kimi Code"),
    ("musecode", "Muse Code", muse_tokens, True, "Muse Code"),
    ("cmdcode", "Command Code", token_total, True, "Command Code"),
    ("pi", "Pi", token_total, True, None),
    ("prime_agent", "Prime Agent", token_total, True, None),
    ("workbuddy", "WorkBuddy", token_total, True, "WorkBuddy"),
    ("workbuddy_ai", "WorkBuddy Intl.", token_total, True, "WorkBuddy Intl."),
    ("codebuddy", "CodeBuddy", token_total, True, "CodeBuddy"),
    ("deepseek_harness", "DeepSeek Harness", token_total, True, "DeepSeek Harness"),
)
# 进「项目排行」（proj_tok）的工具：其余工具的项目只在每日项目名里出现
_PROJECT_RANKED = {"claude", "kimicode", "musecode", "cmdcode", "workbuddy", "workbuddy_ai", "codebuddy",
                   "deepseek_harness"}
_PROJECT_COST = {"claude", "musecode", "cmdcode", "workbuddy", "workbuddy_ai", "codebuddy", "deepseek_harness"}
# 项目足迹和每日项目名读哪些工具的 projects（顺序即项目足迹的遍历顺序）
PROJECT_TOOLS = ("claude", "codex", "pi", "prime_agent", "kimicode", "musecode", "cmdcode", "workbuddy",
                 "workbuddy_ai", "codebuddy", "deepseek_harness", "copilot", "devin", "minimax", "hermes",
                 "opencode", "mimocode", "grok")
_QODER = (("qoderwork", "QoderWork"), ("qoder", "Qoder"), ("qodercli", "Qoder CLI"), ("qodercli_cn", "Qoder CN"))


def streak_info(dates, today):
    if not dates:
        return 0, 0
    ordered = sorted(date.fromisoformat(x) for x in dates)
    longest = run = 1
    for i in range(1, len(ordered)):
        run = run + 1 if (ordered[i] - ordered[i - 1]).days == 1 else 1
        longest = max(longest, run)
    current = 0
    if (today - ordered[-1]).days <= 1:
        current = 1
        for i in range(len(ordered) - 1, 0, -1):
            if (ordered[i] - ordered[i - 1]).days == 1:
                current += 1
            else:
                break
    return longest, current


def project_name(path, fallback):
    return os.path.basename((path or "").rstrip("/")) or fallback


def project_day_names(inputs, tools):
    """{日期: {项目名}}：回顾页每日项目与项目足迹同源（只算有项目路径的）。"""
    names = {}
    for tool in tools:
        for day_key, day in inputs.project_days(tool):
            for path in (day.get("projects") or {}):
                if path and path != "?":
                    names.setdefault(day_key, set()).add(project_name(path, path))
    return names


class _State:
    def __init__(self, cutoff):
        self.cutoff = cutoff
        self.hours = [0] * 24
        self.weekday = [0] * 7
        self.day_tokens = {}
        self.day_cost = {}
        self.proj_tok = {}
        self.proj_cny = {}
        self.day_projs = {}
        self.model_tok = {}
        self.all_day_hours = set()

    def keep(self, day_key):
        return not (self.cutoff and day_key < self.cutoff)

    def add_hours(self, day_key, values):
        if not isinstance(values, list) or len(values) != 24:
            return
        for hour, amount in enumerate(values):
            amount = int(amount or 0)
            self.hours[hour] += amount
            if amount:
                self.all_day_hours.add(f"{day_key}:{hour}")

    def add_day(self, day_key, tokens, cost=None):
        self.day_tokens[day_key] = self.day_tokens.get(day_key, 0) + tokens
        if cost is not None:
            self.day_cost[day_key] = self.day_cost.get(day_key, 0.0) + cost
        self.weekday[date.fromisoformat(day_key).weekday()] += tokens

    def add_model(self, name, tokens):
        self.model_tok[name] = self.model_tok.get(name, 0) + tokens

    def add_projects(self, tool, day_key, day, counter, fallback, with_cost):
        """项目排行与每日项目名：同一天可能有多个项目，没有项目路径的归到工具的缺省名下。"""
        if tool not in _PROJECT_RANKED:
            return
        for path, usage in (day.get("projects") or {}).items():
            name = project_name(path, fallback or "?")
            entry = self.proj_tok.setdefault(name, [0, 0.0])
            entry[0] += int(number(usage.get("tokens")))
            if with_cost:
                entry[1] += number(usage.get("cost"))
            if tool == "deepseek_harness":
                self.proj_cny[name] = self.proj_cny.get(name, 0.0) + number(usage.get("cost_cny"))
            self.day_projs.setdefault(day_key, set()).add(name)


def build_wrapped(inputs, period="all"):
    cutoff = period_cutoff(period, inputs.today)
    s = _State(cutoff)

    for day_key, day in inputs.days("claude").items():
        if not s.keep(day_key):
            continue
        s.add_hours(day_key, day.get("hours"))
        tokens = token_total(day)
        s.add_day(day_key, tokens, day.get("cost", 0))
        s.add_projects("claude", day_key, day, token_total, "?", True)
        for model, usage in (day.get("models") or {}).items():
            s.add_model(display_name(model), token_total(usage))

    for reserve, suffix in ((False, "Codex"), (True, "Codex Reserve")):
        for day_key, day in codex_days(inputs, reserve).items():
            if not s.keep(day_key):
                continue
            s.add_day(day_key, day.get("in", 0) + day.get("out", 0), day.get("cost", 0))
            s.add_hours(day_key, day.get("hours"))
            for model, usage in (day.get("models") or {}).items():
                s.add_model(f"{display_name(model)} ({suffix})",
                            usage.get("in", 0) + usage.get("cr", 0) + usage.get("out", 0))

    for day_key, day in inputs.days("gemini").items():
        if not s.keep(day_key):
            continue
        s.add_day(day_key, gemini_tokens(day), day.get("cost", 0))
        s.add_hours(day_key, day.get("hours"))
        for model, usage in (day.get("models") or {}).items():
            s.add_model(f"{display_name(model)} (Gemini)", gemini_tokens(usage))

    for day_key, day in inputs.days("grok").items():
        if not s.keep(day_key):
            continue
        s.add_day(day_key, token_total(day), day.get("cost", 0))
        s.add_hours(day_key, day.get("hours"))
        for model, usage in (day.get("models") or {}).items():
            s.add_model(f"{display_name(model)} (Grok Build)", token_total(usage))

    for tool, suffix, counter, with_cost, fallback in _PLAIN:
        for day_key, day in inputs.days(tool).items():
            if not s.keep(day_key):
                continue
            tokens = counter(day)
            s.add_day(day_key, tokens, day.get("cost", 0) if with_cost else None)
            s.add_hours(day_key, day.get("hours"))
            s.add_projects(tool, day_key, day, counter, fallback, tool in _PROJECT_COST)
            for model, usage in (day.get("models") or {}).items():
                s.add_model(f"{display_name(model)} ({suffix})", counter(usage))

    for tool, label in _QODER:
        for day_key, day in inputs.days(tool).items():
            if not s.keep(day_key):
                continue
            if tool in ("qoderwork", "qoder"):
                tokens = day.get("in", 0) + day.get("out", 0)
                names = {tool: display_name(inputs.tools[tool].get("model") or label) + f" ({label})"}
                models = names
            else:
                tokens = token_total(day)
                models = None
            s.add_day(day_key, tokens)
            s.add_hours(day_key, day.get("hours"))
            if models:
                s.add_model(models[tool], tokens)
            else:
                for model, usage in (day.get("models") or {}).items():
                    s.add_model(f"{display_name(model)} ({label})", token_total(usage))

    # 每日项目名与项目足迹同源，再并上账本里归档的项目名
    for day_key, names in project_day_names(inputs, PROJECT_TOOLS).items():
        if s.keep(day_key) and names:
            s.day_projs.setdefault(day_key, set()).update(names)

    ledger_tokens, ledger_cost = {}, {}
    for tool, tool_days in inputs.ledger_tools.items():
        if not isinstance(tool_days, dict):
            continue
        for day_key, day in tool_days.items():
            if not isinstance(day, dict) or not s.keep(day_key):
                continue
            tokens = ledger_token_sum(day, tool)
            if tokens:
                ledger_tokens[day_key] = ledger_tokens.get(day_key, 0) + tokens
            cost = day.get("cost")
            if isinstance(cost, (int, float)) and not isinstance(cost, bool) and cost > 0:
                ledger_cost[day_key] = ledger_cost.get(day_key, 0.0) + float(cost)
            projects = day.get("projects")
            if isinstance(projects, list):
                names = {p for p in projects if isinstance(p, str) and p}
                if names:
                    s.day_projs.setdefault(day_key, set()).update(names)
    for day_key, tokens in ledger_tokens.items():
        s.day_tokens[day_key] = max(s.day_tokens.get(day_key, 0), tokens)
    for day_key, cost in ledger_cost.items():
        s.day_cost[day_key] = max(s.day_cost.get(day_key, 0.0), cost)
    return _summarize(s, inputs, period, cutoff)


def _summarize(s, inputs, period, cutoff):
    total_tokens = sum(s.day_tokens.values())
    total_cost = sum(s.day_cost.values())
    active = sorted(s.day_tokens)
    streak_max, streak_cur = streak_info(active, inputs.today)
    peak_days = [{"date": day_key, "tokens": tokens, "projects": sorted(s.day_projs.get(day_key) or ())[:3]}
                 for day_key, tokens in sorted(s.day_tokens.items(), key=lambda kv: (-kv[1], kv[0]))[:3]
                 if tokens > 0]
    busiest = ({"date": peak_days[0]["date"], "tokens": peak_days[0]["tokens"]} if peak_days
               else {"date": "", "tokens": 0})
    top_name, top_tokens = max(s.model_tok.items(), key=lambda kv: kv[1]) if s.model_tok else ("-", 0)
    projects = sorted(({"name": name, "tokens": v[0], "cost": round(v[1], 2), "cost_cny": s.proj_cny.get(name, 0)}
                       for name, v in s.proj_tok.items()), key=lambda x: -x["tokens"])[:8]
    max_projs_day = max((len(v) for v in s.day_projs.values()), default=0)
    hours_total = sum(s.hours)
    night_share = round(sum(s.hours[0:6]) / hours_total * 100, 1) if hours_total else 0.0
    achievements = _achievements(s, total_tokens, total_cost, streak_max, busiest["tokens"], max_projs_day,
                                 hours_total, night_share, active)
    return {
        "total_tokens": total_tokens,
        "total_cost": round(total_cost, 2),
        "cost_cny": sum(cny_breakdown(inputs, cutoff)[0].values()),
        "active_days": len(active),
        "streak_max": streak_max,
        "streak_cur": streak_cur,
        "busiest": busiest,
        "peak_days": peak_days,
        "day_projects": {day_key: sorted(names)[:3] for day_key, names in s.day_projs.items() if names},
        "top_model": {"name": top_name, "tokens": top_tokens},
        "hours": s.hours,
        "weekday": s.weekday,
        "projects": projects,
        "max_projs_day": max_projs_day,
        "night_share": night_share,
        "first_day": cutoff if cutoff else (active[0] if active else ""),
        "achievements": achievements,
        "period": period,
    }


def _achievements(s, total_tokens, total_cost, streak_max, busiest_tokens, max_projs_day, hours_total,
                  night_share, active):
    out = []

    def add(icon, title, desc, tint, tokens=None, template=None):
        item = {"icon": icon, "title": title, "desc": desc, "tint": tint}
        if tokens is not None and template:
            item.update({"tokens": int(tokens), "tokens_template": template})
        out.append(item)

    if total_tokens >= 1_000_000_000_000:
        add("crown.fill", "万亿先生", f"{total_tokens/1e12:.2f} 万亿 token", "gold", total_tokens, "%@ token")
    elif total_tokens >= 100_000_000_000:
        add("hexagon.fill", "千亿先生", f"{total_tokens/1e8:.0f} 亿 token", "gold", total_tokens, "%@ token")
    elif total_tokens >= 10_000_000_000:
        add("diamond.fill", "百亿先生", f"{total_tokens/1e8:.0f} 亿 token", "gold", total_tokens, "%@ token")
    elif total_tokens >= 1_000_000_000:
        add("diamond", "十亿先生", f"{total_tokens/1e8:.1f} 亿 token", "gold", total_tokens, "%@ token")

    if total_cost >= 100000:
        add("dollarsign.circle.fill", "十万刀", f"≈${int(total_cost):,}", "green")
    elif total_cost >= 10000:
        add("banknote.fill", "破万刀", f"≈${int(total_cost):,}", "green")
    elif total_cost >= 1000:
        add("banknote", "破千刀", f"≈${int(total_cost):,}", "green")

    if streak_max >= 100:
        add("flame.fill", "百日筑基", f"连续 {streak_max} 天", "coral")
    elif streak_max >= 30:
        add("flame.fill", "铁人", f"连续 {streak_max} 天", "coral")
    elif streak_max >= 7:
        add("flame.fill", "坚持", f"连续 {streak_max} 天", "coral")

    if busiest_tokens >= 1_000_000_000:
        add("bolt.fill", "爆肝日", f"单日 {busiest_tokens/1e8:.0f} 亿 token", "coral", busiest_tokens,
            "单日 %@ token")

    if max_projs_day >= 5:
        add("square.grid.3x3.fill", "多线作战", f"单日 {max_projs_day} 个项目", "blue")
    elif max_projs_day >= 3:
        add("square.grid.2x2.fill", "多面手", f"单日 {max_projs_day} 个项目", "blue")
    ranked_tokens = sum(v[0] for v in s.proj_tok.values())
    top_share = (max(v[0] for v in s.proj_tok.values()) / ranked_tokens * 100) if (s.proj_tok and ranked_tokens) else 0
    if top_share >= 50:
        add("scope", "专一", f"主项目占 {top_share:.0f}%", "blue")
    if len(s.proj_tok) >= 10:
        add("rectangle.3.group.fill", "广撒网", f"{len(s.proj_tok)} 个项目", "blue")

    if sum(1 for h in s.hours if h > 0) >= 24:
        add("clock.badge.checkmark.fill", "永动机", "24h 每个时段都有活跃", "purple")
    by_day = {}
    for item in s.all_day_hours:
        day_key, hour = item.rsplit(":", 1)
        by_day.setdefault(day_key, set()).add(int(hour))
    full_days = sorted(day_key for day_key, hours in by_day.items() if len(hours) >= 24)
    loop_streak = 0
    if full_days:
        run = 1
        for i in range(1, len(full_days)):
            if (date.fromisoformat(full_days[i]) - date.fromisoformat(full_days[i - 1])).days == 1:
                run += 1
            else:
                loop_streak = max(loop_streak, run)
                run = 1
        loop_streak = max(loop_streak, run)
    if loop_streak >= 30:
        add("repeat.circle.fill", "Loop滴神", f"连续 {loop_streak} 天 24/7", "purple")
    elif loop_streak >= 3:
        add("repeat.circle", "Loop Engineering !!", f"连续 {loop_streak} 天 24/7", "purple")
    if night_share >= 5:
        add("moon.stars.fill", "夜猫子", f"{night_share:.0f}% 在凌晨", "purple")
    morning = (sum(s.hours[5:9]) / hours_total * 100) if hours_total else 0
    if morning >= 12:
        add("sunrise.fill", "早起鸟", f"{morning:.0f}% 在清晨", "purple")
    weekday_total = sum(s.weekday)
    weekend = ((s.weekday[5] + s.weekday[6]) / weekday_total * 100) if weekday_total else 0
    if weekend >= 30:
        add("beach.umbrella.fill", "周末战士", f"周末占 {weekend:.0f}%", "purple")
    if len(active) >= 100:
        add("calendar", "元老", f"{len(active)} 天活跃", "pink")
    return out


def build_dashboard(inputs, period="all"):
    result = build_daily_costs(inputs, period)
    result["wrapped"] = build_wrapped(inputs, period)
    return result
