"""Kimi 额度样本的额外替换。

1. 旧脚本没有单独的 scan 函数：fetch_kimi_live_limits() 返回 (limits, plan, fetched_at)，再由 _compute_locked
   读缓存里的令牌指纹、算 p5/pw 等字段。这里给旧模块挂一个无参包装 tokei_kimi_quota，照 _compute_locked
   的取法拼出和新模块 fetch 一样形状的字典（没有读数时为空字典）。
2. 旧脚本拿 res.geturl() 判断有没有被跳转；回放的应答没有地址，这里补上请求的地址（没跳转）。
"""


