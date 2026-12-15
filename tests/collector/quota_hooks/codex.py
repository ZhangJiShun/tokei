"""Codex 额度样本的替换：日志读数不扫真实日志，由样本的 codex_logs 直接给出，新旧两边输入相同。

codex_logs 就是新采集器 collector/tools/codex.py 产出的 _quota_inputs：
    {"limits": {"codex" | "any" | "reserve": [时间, rate_limits]},
     "days": {"main" | "reserve": {日期: {"in", "out", "hours"}}}}
没有 codex_logs 的样本表示这一轮没有 Codex 用量结果（新的 ctx.tools 里没有 codex，旧的日志扫描为空）。
local_only 为真时两边都按“只用本机”跑。

旧的一边挂 _codex_quota_case()：照旧脚本 _compute_locked 里 Codex 那一段（scan_codex 的额度部分、
_codex_quota_values、重置卡、账号），按新模块 fetch() 返回值的形状输出（identity 是放进
quota_identity["codex"] 的账户指纹）。
"""

import copy


def _blank_ranges():
    return {key: {"in": 0, "cached": 0, "out": 0, "reason": 0, "cost": 0.0, "sessions": set(), "models": {}}
            for key in ("today", "yesterday", "week", "last_week", "month", "year", "all")}


def _answer_with_url():
    """旧代码读完响应会核对最终地址必须是 https://chatgpt.com（防跳转），回放的应答默认地址为空：
    补上请求地址（只在跑旧脚本的子进程里生效）。"""
    import urllib.request

    answer = urllib.request.OpenerDirector.open

    def open_with_url(self, fullurl, data=None, timeout=None):
        response = answer(self, fullurl, data, timeout)
        url = fullurl if isinstance(fullurl, str) else fullurl.full_url
        response.geturl = lambda: url
        return response

    urllib.request.OpenerDirector.open = open_with_url


def patch_old(old, case):
    logs = case.get("codex_logs") or {}
    limits = logs.get("limits") or {}
    days = logs.get("days") or {}

    def slot(name):
        kept = limits.get(name) or [None, None]
        return kept[0], kept[1]

    latest_ts, latest = slot("codex")
    any_ts, any_limits = slot("any")
    reserve_ts, reserve = slot("reserve")
    core = {"B": _blank_ranges(), "RB": _blank_ranges(),
            "days": days.get("main") or {}, "reserve_days": days.get("reserve") or {},
            "latest_limits": latest, "plan_type": (latest or {}).get("plan_type"), "latest_ts": latest_ts,
            "reserve_limits": reserve, "reserve_ts": reserve_ts, "g_limits": any_limits, "g_ts": any_ts,
            "cur_total": None}
    _answer_with_url()
    old._codex_core_scan_tracked = lambda bounds, cache: copy.deepcopy(core)
    old.ledger_touch = lambda tool: None
    local_only = bool(case.get("local_only"))

    def run():
        errors = {}
        cx = old.scan_codex(None, {}, local_only=local_only)
        quota = old._codex_quota_values(cx["limits"], consumed=cx.get("limits_consumed"),
                                        updated_at=cx.get("limits_updated"))
        cards = {} if local_only else (old._safe_scan(
            "codex_reset_cards", old.fetch_codex_reset_cards, lambda: {}, errors) or {})
        value = {
            "reserve_quota": cx.get("reserve_quota"),
            "p5": quota["p5"], "pw": quota["pw"], "r5": quota["r5"], "rw": quota["rw"],
            "q_updated": cx.get("limits_updated"),
            "p5_stale": quota["p5_stale"], "pw_stale": quota["pw_stale"],
            "plan": cx["plan"],
            "account": old._codex_account_info(local_only=local_only),
            "reset_cards": cards if cards.get("count", 0) > 0 else None,
            "identity": cx.get("quota_identity"),
        }
        if cx.get("auth_expired"):
            value["auth_expired"] = True
        if errors:
            value["_errors"] = errors
        return value

    old._codex_quota_case = run


def patch_new(ctx, case):
    # 只改 ctx 上的属性，不用还原
    if "codex_logs" in case:
        ctx.tools = {"codex": {"_quota_inputs": copy.deepcopy(case["codex_logs"])}}
    else:
        ctx.tools = {}
    ctx.local_only = bool(case.get("local_only"))
