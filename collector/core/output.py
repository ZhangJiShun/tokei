"""把各工具的结果组装成一份输出 JSON；某个工具出错不影响其他工具。"""

import time

from .. import VERSION
from .pricing import PriceBook
from .timeutil import Ranges


def collect(scanners, tools, cache_dir=None, with_days=False, now=None, quotas=(), quota_context=None):
    book = PriceBook()
    ranges = Ranges(now)
    result = {"_meta": {"collector": VERSION, "generated_at": int(time.time()),
                        "today": ranges.today.isoformat()},
              "errors": {}}
    for name in tools:
        try:
            data = scanners[name](book, ranges, cache_dir=cache_dir)
        except Exception as exc:   # 一个工具的日志读坏了，其他工具照常输出
            result["errors"][name] = f"{type(exc).__name__}: {exc}"
            continue
        if not with_days:
            data = {key: value for key, value in data.items() if not key.endswith("days")}
        result[name] = data
    if quotas:
        _add_quotas(result, tools, quotas, quota_context)
    for name in tools:   # 下划线开头的是给额度查询用的中间数据，不输出
        if isinstance(result.get(name), dict):
            result[name] = {key: value for key, value in result[name].items() if not key.startswith("_")}
    return result


def _add_quotas(result, tools, quotas, ctx):
    from .. import quotas as quota_sources
    from ..quotas.context import Context

    ctx = ctx or Context()
    ctx.tools = {name: result[name] for name in tools if isinstance(result.get(name), dict)}
    result["quota_identity"] = {}
    values, errors = quota_sources.run(list(quotas), ctx)
    for name in quotas:
        quota_sources.place(result, name, values[name])
    result["errors"].update(errors)
