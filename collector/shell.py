"""命令行外壳：`--json`（App 读的输出格式）、同步快照、价格维护、Grok Bot 导入的分发。

规格见 docs/collector-spec/shell-sync-pricing.md。`__main__.py` 只在最前面调一次 `dispatch`，
返回 None 表示不是这里的命令，继续走原来的参数解析。
"""

import contextlib
import json
import os
import sys
import tempfile

from . import grok_bot_import, pricing_update, sync
from . import quotas as quota_sources
from .core import paths
from .core.output import collect
from .quotas.context import Context

PROVIDER_KEY_NAMES = ("SUB2API_API_KEY", "Z_AI_API_KEY", "TOKEI_MINIMAX_API_KEY")
PROVIDER_KEYS_LIMIT = 64 * 1024
# 旧脚本里扫描出错的键名与输出键不同的只有这一个
LEGACY_ERROR_KEYS = {"qoder": "qoder_ide"}
# 缺了整份数据都不收的工具（Model.swift 的 Usage.init）
REQUIRED_TOOLS = ("claude", "codex", "gemini", "grok", "hermes", "openclaw", "opencode")


# ---------------------------------------------------------------- 供应商密钥

def read_provider_keys(stdin=None, env=None, platform=None):
    """供应商密钥从标准输入传入（只在 TOKEI_HOST=tauri 的 Linux 上、且 TOKEI_PROVIDER_KEYS_STDIN=1）。

    返回要覆盖进额度环境的 {键名: 值}，只认三个键名的字符串值；读不到、超过 64 KB、不是 JSON 对象都返回空。
    读完就把开关从环境里去掉，子进程不再继承。
    """
    env = os.environ if env is None else env
    platform = sys.platform if platform is None else platform
    if not (platform.startswith("linux") and env.get("TOKEI_HOST") == "tauri"):
        return {}
    if env.pop("TOKEI_PROVIDER_KEYS_STDIN", None) != "1":
        return {}
    try:
        data = (stdin or sys.stdin.buffer).read(PROVIDER_KEYS_LIMIT + 1)
        if len(data) > PROVIDER_KEYS_LIMIT:
            return {}
        keys = dict(json.loads(data))
    except (AttributeError, OSError, TypeError, ValueError):
        return {}
    return {name: keys[name] for name in PROVIDER_KEY_NAMES if isinstance(keys.get(name), str)}


# ---------------------------------------------------------------- 输出外壳

def pricing_metadata():
    catalog = pricing_update.load_json(paths.price_file("pricing.json"), {})
    verified = pricing_update.load_json(pricing_update.official_path(), {})
    meta = catalog.get("_meta") if isinstance(catalog, dict) else None
    official = verified.get("_meta") if isinstance(verified, dict) else None
    meta = meta if isinstance(meta, dict) else {}
    official = official if isinstance(official, dict) else {}
    return {"updated_at": meta.get("updated_at", ""), "count": meta.get("count", 0),
            "official_source": official.get("source"),
            "official_verified_at": official.get("verified_at"),
            "official_count": official.get("count", 0)}


@contextlib.contextmanager
def _empty_home():
    """临时换成空的 HOME：同一个扫描函数在这里跑出来的就是“什么都没有”时的形状。"""
    with tempfile.TemporaryDirectory(prefix="tokei-empty-") as directory:
        saved = {key: os.environ.get(key) for key in ("HOME", "TOKEI_HOME")}
        os.environ["HOME"] = directory
        os.environ.pop("TOKEI_HOME", None)
        try:
            yield directory
        finally:
            for key, value in saved.items():
                if value is None:
                    os.environ.pop(key, None)
                else:
                    os.environ[key] = value


def empty_tool(scanner):
    """工具扫描出错时给界面的空形状；连空目录都扫不出来就只给空的区间表。"""
    from .core.timeutil import RANGE_KEYS
    try:
        with _empty_home() as directory:
            data = scanner(_book(), _ranges(), cache_dir=os.path.join(directory, "cache"))
        return {key: value for key, value in data.items() if not key.startswith("_") and not key.endswith("days")}
    except Exception:
        return {"ranges": {key: {} for key in RANGE_KEYS}}


def _book():
    from .core.pricing import PriceBook
    return PriceBook(catalog={}, overrides={}, official={})


def _ranges():
    from .core.timeutil import Ranges
    return Ranges()


def to_legacy(result, scanners=None):
    """把新采集器的输出改成 App 读的形状：`errors`→`_errors`、出错的工具补空形状、附 `_pricing`。"""
    from .tools import SCANNERS
    scanners = scanners or {}
    errors = result.pop("errors", None) or {}
    renamed = {LEGACY_ERROR_KEYS.get(key, key): value for key, value in errors.items()}
    for name, scanner in scanners.items():
        if name in errors and "ranges" not in (result.get(name) or {}):
            # 额度那一步可能已经在这个键下放了额度字段：空形状打底，额度字段盖在上面
            result[name] = {**empty_tool(SCANNERS.get(name, scanner)), **(result.get(name) or {})}
    if renamed:
        result["_errors"] = renamed
    result["_pricing"] = pricing_metadata()
    return result


def build(scanners, local_only=False, cache_dir=None, env=None, ledger=None):
    """`--json` 要输出的完整数据。local_only 时不联网：只有 Codex 额度读本机已有的读数，其余给空形状。

    和旧脚本一样每次都与历史账本对账（ledger 不给就用默认的 ~/.tokei/ledger.json）；联网那一轮顺手更新
    账号逐日用量表。扫完再记额度周期读数和 Antigravity 逐次用量（见 commands/refresh.py）。"""
    from .commands import refresh
    from .core.ledger import Ledger

    ctx = Context(env)
    ctx.local_only = local_only
    known = quota_sources.available()
    asked = [name for name in known if name == "codex"] if local_only else known
    result = collect(scanners, list(scanners), cache_dir=cache_dir, quotas=asked, quota_context=ctx,
                     ledger=ledger if ledger is not None else Ledger(), provider_days=not local_only)
    if local_only:
        result.setdefault("quota_identity", {})
        for name in known:
            if name not in asked:
                quota_sources.place(result, name, {})
    refresh.after_refresh(result, cache_dir)
    return to_legacy(result, scanners)


def _default(value):
    if isinstance(value, (set, frozenset)):
        return sorted(value)
    raise TypeError(f"not JSON serializable: {type(value).__name__}")


def run_json(args, scanners, env=None, out=None, sources=None, cache_dir=None):
    out = out or sys.stdout
    local_only = "--local-only" in args
    usage = build(scanners, local_only=local_only, cache_dir=cache_dir, env=env)
    text = json.dumps(usage, ensure_ascii=False, default=_default)   # 先序列化完，失败时不会输出半截
    out.write(text + "\n")
    try:
        out.flush()
    except (OSError, ValueError):
        pass
    if "--no-sync-snapshot" not in args:
        _write_snapshot(usage, sources)
    if not local_only:
        pricing_update.schedule_refresh(usage)
    return 0


def _write_snapshot(usage, sources):
    """快照写不了不影响输出；账本读不出来时本轮数据不完整，不写。"""
    sources = sources or sync.Sources()
    try:
        sources.ledger()
        sync.write_configured(usage, sources)
    except sync.LedgerUnreadable:
        return False
    except Exception:
        return False
    return True


def run_write_sync(scanners, env=None, sources=None, cache_dir=None):
    usage = build(scanners, local_only=False, cache_dir=cache_dir, env=env)
    return sync.write_sync(usage, sources)


# ---------------------------------------------------------------- 分发

def _option(args, name):
    """`--name 值`；没给或后面没有值返回 None。"""
    if name in args:
        index = args.index(name)
        if index + 1 < len(args):
            return args[index + 1]
    return None


def dispatch(argv=None, scanners=None, stdin=None, out=None):
    """认得的命令返回退出码；不认得返回 None。"""
    args = list(sys.argv[1:] if argv is None else argv)
    if scanners is None:
        from .tools import SCANNERS as scanners
    env = dict(os.environ)
    if "--auto-update-prices" in args:
        return pricing_update.update_prices(auto=True)
    if "--update-prices" in args:
        return pricing_update.update_prices()
    if "--update-unknown" in args:
        return pricing_update.update_unknown()
    if "--import-grok-bot-usage" in args:
        index = args.index("--import-grok-bot-usage")
        keys = read_provider_keys(stdin)
        ctx = Context({**env, **keys})
        return grok_bot_import.run(args[index + 1:index + 3], ctx=ctx)
    if "--write-sync" in args or "--json" in args:
        sync.override_config(_option(args, "--device-id"), _option(args, "--sync-dir"))
        env.update(read_provider_keys(stdin))
        env.pop("TOKEI_PROVIDER_KEYS_STDIN", None)
        if "--write-sync" in args:
            return run_write_sync(scanners, env=env)
        return run_json(args, scanners, env=env, out=out)
    return None
