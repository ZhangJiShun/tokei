"""命令行入口：把 `--dashboard`、`--daily-costs`、`--wrapped`、`--projects`、`--quota-detail` 接到各自的实现上。"""

import json
import os
import sys
import time

from ..core import paths
from ..core.pricing import PriceBook
from ..quotas import common
from ..tools import SCANNERS
from . import inputs, projects, quota_detail, wrapped
from .daily import build_daily_costs

FLAGS = ("dashboard", "daily_costs", "wrapped", "projects", "quota_detail")
# 额度详情复用主刷新刚写下的结果，只认这么新的
_RECENT_SECONDS = 60


def recent_payload(now=None):
    """~/.tokei/last_usage.json：一分钟内写的、三个有周额度的工具都在，就直接用。"""
    path = os.path.join(paths.user_dir(), "last_usage.json")
    try:
        with open(path, "r", encoding="utf-8") as handle:
            age = (time.time() if now is None else now) - os.fstat(handle.fileno()).st_mtime
            if -1 <= age <= _RECENT_SECONDS:
                payload = json.load(handle)
                if isinstance(payload, dict) and all(isinstance(payload.get(t), dict) for t, _ in quota_detail.QUOTA_TOOLS):
                    return payload
    except (OSError, ValueError):
        pass
    return None


def fresh_payload(cache_dir):
    """重新采一遍额度（含联网查询）；两个以上 Claude 账号读数缺失时，用账号文件补上。"""
    from ..core.output import collect
    from .. import quotas as quota_sources

    payload = collect(SCANNERS, list(SCANNERS), cache_dir=cache_dir, quotas=quota_sources.available())
    if not quota_detail.claude_accounts(payload):
        accounts = quota_detail.claude_accounts_from_file()
        if accounts and isinstance(payload.get("claude"), dict):
            payload["claude"]["accounts"] = accounts
    return payload


def run(command, period="all", cache_dir=None):
    if command == "quota_detail":
        payload = recent_payload() or fresh_payload(cache_dir)
        ledger = inputs.read_json(inputs.ledger_path(), {})
        own = ledger.get("tools") if isinstance(ledger, dict) else {}
        book = PriceBook()
        events = quota_events().EventSource(book, cache_dir)
        result = quota_detail.build_quota_detail(payload, own, events, book, common.tokei_config())
    else:
        data = inputs.gather(SCANNERS, list(SCANNERS), cache_dir)
        if command == "daily_costs":
            result = build_daily_costs(data, period)
        elif command == "wrapped":
            result = wrapped.build_wrapped(data, period)
        elif command == "dashboard":
            result = wrapped.build_dashboard(data, period)
        else:
            result = projects.build_projects(data)
    json.dump(result, sys.stdout, ensure_ascii=False)
    sys.stdout.write("\n")
    return 0


def quota_events():
    from . import quota_events as module
    return module
