"""额度来源：每个来源一个模块，对外只有 fetch(ctx) → 这个来源的额度字典（不可用时是空字典）。

查询都在后台线程里并发跑，整体限时 TOTAL_TIMEOUT 秒：任何一个供应商卡住都不拖住整轮采集。
某个来源出错只记进 errors，不影响其他来源和用量统计。结果按 PLACES 放进输出里与旧脚本相同的位置。
口径见 docs/collector-spec/quota-common.md。
"""

import importlib
import threading

from .context import Context

TOTAL_TIMEOUT = 30.0

# 来源名 → (模块名, 出错时 errors 里的键)
SOURCES = {
    "claude": ("claude", "claude_plan"),
    "codex": ("codex", "codex_quota"),
    "grok": ("grok", "grok_quota"),
    "qwenwork": ("qwenwork", "qwenwork_quota"),
    "kimi": ("kimi", "kimi_quota"),
    "zed": ("zed", "zed_quota"),
    "sub2api": ("sub2api", "sub2api_quota"),
    "zai": ("zai", "zai_quota"),
    "antigravity": ("antigravity", "antigravity_quota"),
    "devin": ("devin", "devin_quota"),
    "minimax": ("minimax", "minimax_quota"),
    "opencode_go": ("opencode_go", "opencode_go_quota"),
    "cursor": ("cursor", "cursor_quota"),
    "grok_bot": ("grok_bot", "grok_bot_quota"),
}

# 结果放在输出的哪里：(顶层键, 子键)；子键为 None 表示整个放在顶层键下。
# 模块自己定义 place(result, value) 的（Claude、Codex、Grok、Kimi 要拆成多个字段）以模块为准。
PLACES = {
    "qwenwork": ("qwenwork", None),
    "zed": ("zed", None),
    "sub2api": ("sub2api", None),
    "zai": ("zai", None),
    "antigravity": ("antigravity", None),
    "cursor": ("cursor", None),
    "devin": ("devin", "quota"),
    "minimax": ("minimax", "quota"),
    "opencode_go": ("opencode", "quota"),
    "grok_bot": ("grok_bot", "quota"),
}


def module(name):
    return importlib.import_module(f"{__name__}.{SOURCES[name][0]}")


def available():
    """已经写好的来源（模块存在）。"""
    names = []
    for name in SOURCES:
        try:
            module(name)
        except ImportError:
            continue
        names.append(name)
    return names


def run(names, ctx=None, timeout=TOTAL_TIMEOUT):
    """并发查询 → ({来源: 结果}, {错误键: 信息})。超时没答的来源记 TimeoutError。"""
    ctx = ctx or Context()
    outcomes = {}

    def worker(name):
        try:
            outcomes[name] = ("ok", module(name).fetch(ctx))
        except Exception as error:   # 一个供应商出错不影响其他供应商
            outcomes[name] = ("error", error)

    # 用守护线程而不是线程池：卡死的线程不会让进程在退出时一直等它
    threads = [threading.Thread(target=worker, args=(name,), daemon=True, name=f"tokei-quota-{name}")
               for name in names]
    for thread in threads:
        thread.start()
    deadline = ctx.monotonic() + timeout
    for thread in threads:
        thread.join(max(0.0, deadline - ctx.monotonic()))
    values, errors = {}, {}
    for name in names:
        error_key = SOURCES[name][1]
        outcome = outcomes.get(name)
        if outcome is None:
            errors[error_key] = f"TimeoutError: no answer within {int(timeout)}s"
            values[name] = {}
        elif outcome[0] == "error":
            errors[error_key] = f"{type(outcome[1]).__name__}: {outcome[1]}"
            values[name] = {}
        else:
            values[name] = outcome[1] if isinstance(outcome[1], dict) else {}
    return values, errors


def place(result, name, value):
    """把一个来源的结果放进输出。"""
    custom = getattr(module(name), "place", None)
    if custom is not None:
        custom(result, value)
        return
    key, sub = PLACES[name]
    if sub is None:
        result[key] = value
    else:
        target = result.get(key)
        if not isinstance(target, dict):
            target = result[key] = {}
        target[sub] = value
