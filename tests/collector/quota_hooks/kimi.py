"""Kimi 额度样本的额外替换。

1. 旧脚本没有单独的 scan 函数：fetch_kimi_live_limits() 返回 (limits, plan, fetched_at)，再由 _compute_locked
   读缓存里的令牌指纹、算 p5/pw 等字段。这里给旧模块挂一个无参包装 tokei_kimi_quota，照 _compute_locked
   的取法拼出和新模块 fetch 一样形状的字典（没有读数时为空字典）。
2. 旧脚本拿 res.geturl() 判断有没有被跳转；回放的应答没有地址，这里补上请求的地址（没跳转）。
"""


def patch_old(old, case):
    import urllib.request

    replay_open = urllib.request.OpenerDirector.open

    def open_(self, fullurl, data=None, timeout=None):
        response = replay_open(self, fullurl, data, timeout)
        url = fullurl if isinstance(fullurl, str) else fullurl.full_url
        response.geturl = lambda: url
        return response

    urllib.request.OpenerDirector.open = open_

    def tokei_kimi_quota():
        live = old.fetch_kimi_live_limits()
        if not live:
            return {}
        limits, plan, updated = live
        cache = old._load_json(old.KIMI_QUOTA_CACHE, {})
        binding = (cache.get("auth_key")
                   if cache.get("limits") == limits and cache.get("fetched_at") == updated else None)
        values = old._kimi_quota_values(limits, updated_at=updated)
        return dict(values, q_updated=int(updated) if updated else None, plan=plan, _identity=binding)

    old.tokei_kimi_quota = tokei_kimi_quota
