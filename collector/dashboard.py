"""同步快照里的 `_dashboard`：别的设备的统计页、回顾页靠它显示这台设备的数据。

形状和旧脚本一致：{"daily": 全部日子的逐日成本, "wrapped": {"all","1d","7d","30d","365d": 回顾数据}}。
`sync.Sources.dashboard()` 按名字找这里的 `sync_dashboard`。
"""

from .commands import inputs, wrapped
from .commands.daily import build_daily_costs

PERIODS = ("all", "1d", "7d", "30d", "365d")


def sync_dashboard(cache_dir=None):
    from .tools import SCANNERS

    data = inputs.gather(SCANNERS, list(SCANNERS), cache_dir)
    return {"daily": build_daily_costs(data, "all").get("daily", []),
            "wrapped": {period: wrapped.build_wrapped(data, period) for period in PERIODS}}
