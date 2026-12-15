"""把各工具的结果组装成一份输出 JSON；某个工具出错不影响其他工具。"""

import time

from .. import VERSION
from .pricing import PriceBook
from .timeutil import Ranges


def collect(scanners, tools, cache_dir=None, with_days=False, now=None):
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
    return result
