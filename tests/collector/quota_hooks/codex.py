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


def patch_new(ctx, case):
    # 只改 ctx 上的属性，不用还原
    if "codex_logs" in case:
        ctx.tools = {"codex": {"_quota_inputs": copy.deepcopy(case["codex_logs"])}}
    else:
        ctx.tools = {}
    ctx.local_only = bool(case.get("local_only"))
