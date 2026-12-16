"""价格维护：更新价格目录、核对 OpenAI 官方价、给未知模型估价、后台定期核价。

规格见 docs/collector-spec/shell-sync-pricing.md 第 3 节。联网只去两个官方来源（OpenRouter 公共目录、OpenAI 官方文档）。
"""

import glob
import hashlib
import json
import math
import os
import re
import subprocess
import sys
import tempfile
import time
from datetime import datetime

from .core import paths, price_data
from .core.pricing import PriceBook, valid_price

CATALOG_URL = "https://openrouter.ai/api/v1/models"
OPENAI_URL = price_data.OPENAI_PRICING_SOURCE
OPENAI_HOST = "developers.openai.com"
CATALOG_MAX_BYTES = 10 * 1024 * 1024
OPENAI_MAX_BYTES = 2 * 1024 * 1024
REFRESH_INTERVAL = 24 * 3600
RETRY_INTERVAL = 3600
NEW_MODEL_INTERVAL = 300
SCHEDULE_WINDOW = (-300, 600)   # 距上次排队 -5 分钟 ~ +10 分钟之内不重复启动
TIERS = ("max", "plus", "flash", "lite", "turbo", "pro", "mini")
PRICE_KEYS = ("in", "out", "cache_read", "cache_write")


# ---------------------------------------------------------------- 文件

def state_path():
    return os.path.join(paths.user_dir(), "pricing_update_state.json")


def official_path():
    return os.path.join(paths.user_dir(), "pricing_official.json")


def user_file(name):
    return os.path.join(paths.user_dir(), name)


def writable_file(name):
    """用户目录里已有就写它；没有时，随采集器带的那份在可写的开发目录里就写它，否则写用户目录。"""
    user = user_file(name)
    bundled = os.path.join(paths.bundle_dir(), name)
    if os.path.isfile(user):
        return user
    if os.path.isfile(bundled) and ".app/" not in bundled and os.access(os.path.dirname(bundled), os.W_OK):
        return bundled
    return user


def load_json(path, default):
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    except Exception:
        return default


def write_json(path, data, indent=None):
    directory = os.path.dirname(path)
    os.makedirs(directory, exist_ok=True)
    fd, temp = tempfile.mkstemp(prefix=".tmp-", suffix=".json", dir=directory)
    try:
        try:
            os.fchmod(fd, 0o600)
        except (AttributeError, OSError):
            pass
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            if indent:
                json.dump(data, handle, ensure_ascii=False, indent=indent)
            else:
                json.dump(data, handle, ensure_ascii=False, separators=(",", ":"))
            handle.flush()
            try:
                os.fsync(handle.fileno())
            except OSError:
                pass
        os.replace(temp, path)
    except BaseException:
        try:
            os.remove(temp)
        except OSError:
            pass
        raise


def lock():
    """价格下载用的非阻塞排它锁；别的进程持有时返回 None。"""
    path = state_path() + ".lock"
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
    try:
        if os.name == "nt":
            import msvcrt
            if os.fstat(fd).st_size == 0:
                os.write(fd, b"\0")
            os.lseek(fd, 0, os.SEEK_SET)
            msvcrt.locking(fd, msvcrt.LK_NBLCK, 1)
        else:
            import fcntl
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return fd
    except OSError:
        os.close(fd)
        return None


def unlock(fd):
    try:
        if os.name == "nt":
            import msvcrt
            os.lseek(fd, 0, os.SEEK_SET)
            msvcrt.locking(fd, msvcrt.LK_UNLCK, 1)
        else:
            import fcntl
            fcntl.flock(fd, fcntl.LOCK_UN)
    finally:
        os.close(fd)


# ---------------------------------------------------------------- 联网

def _fetch(url, limit, timeout, headers=None, host=None):
    import urllib.request
    from urllib.parse import urlsplit
    host = host or urlsplit(url).hostname

    class SameHostOnly(urllib.request.HTTPRedirectHandler):
        """跳转只许去同一个主机的 https，请求不会发到别处。"""

        def redirect_request(self, req, fp, code, msg, headers, newurl):
            target = urlsplit(newurl)
            if target.scheme != "https" or target.hostname != host:
                raise ValueError("unexpected pricing source redirect")
            return super().redirect_request(req, fp, code, msg, headers, newurl)

    request = urllib.request.Request(url, headers=headers or {})
    with urllib.request.build_opener(SameHostOnly).open(request, timeout=timeout) as response:
        if urlsplit(response.geturl()).hostname != host:
            raise ValueError("unexpected pricing source redirect")
        raw = response.read(limit + 1)
    if len(raw) > limit:
        raise ValueError("pricing source is too large")
    return raw


def per_million(prices, key):
    try:
        value = round(float(prices.get(key) or 0) * 1e6, 6)
    except (TypeError, ValueError):
        return 0.0
    return value if valid_price(value) else 0.0


def catalog_models(items):
    """OpenRouter 目录 → {模型 ID: {in, out, cache_read, cache_write, name?, canonical_slug?, owned_by?}}。"""
    models = {}
    for item in items:
        if not isinstance(item, dict) or not isinstance(item.get("id"), str):
            continue
        prices = item.get("pricing")
        if not isinstance(prices, dict):
            continue
        pin, pout = per_million(prices, "prompt"), per_million(prices, "completion")
        if not pin and not pout:
            continue   # 免费或路由占位，没有价
        entry = {"in": pin, "out": pout, "cache_read": per_million(prices, "input_cache_read"),
                 "cache_write": per_million(prices, "input_cache_write")}
        for field in ("name", "canonical_slug", "owned_by"):
            text = item.get(field)
            if isinstance(text, str) and text.strip():
                entry[field] = text.strip()
        models[item["id"]] = entry
    return models


def update_catalog(fetch=None, now=None):
    """更新 pricing.json；成功返回要打印的一行，失败抛异常（保留旧文件）。"""
    raw = (fetch or (lambda: _fetch(CATALOG_URL, CATALOG_MAX_BYTES, 30)))()
    items = json.loads(raw)["data"]
    if not isinstance(items, list) or not items:
        raise ValueError("empty pricing catalog")
    models = catalog_models(items)
    if not models:
        raise ValueError("no valid prices in catalog")
    active = len(models)
    target = writable_file("pricing.json")
    old = load_json(target, {})
    old_models = old.get("models") if isinstance(old, dict) else None
    retained = 0
    for model, entry in (old_models.items() if isinstance(old_models, dict) else ()):
        if model not in models and isinstance(entry, dict):
            models[model] = dict(entry, retired=True)
            retained += 1
    stamp = (now or datetime.now()).astimezone().strftime("%Y-%m-%d %H:%M:%S%z")
    write_json(target, {"_meta": {"source": "openrouter/api/v1/models", "updated_at": stamp,
                                  "count": len(models), "active_count": active, "retained_count": retained},
                        "models": models})
    if retained:
        return f"已更新 {active} 个在线模型，保留 {retained} 个历史模型 → {target}"
    return f"已更新 {active} 个在线模型 → {target}"


def _dollars(text):
    match = re.fullmatch(r"\$([\d,]+(?:\.\d+)?)", text.strip())
    if not match:
        return None
    value = float(match.group(1).replace(",", ""))
    return value if valid_price(value) else None


def _optional_dollars(text):
    """“-”“—”表示没有这一项（0）；写了别的但解析不了返回 None。"""
    return 0.0 if text in ("-", "—") else _dollars(text)


def _context_threshold(text):
    # 旧写法「Short context: ≤272K input tokens」；2026-12 起「Use **Short** for up to 272,000 input tokens」
    match = (re.search(r"Short context:\s*≤\s*([\d.,]+)\s*([KM]?)\s+input tokens", text)
             or re.search(r"Use \**Short\** for up to\s*([\d.,]+)\s*([KM]?)\s+input tokens", text))
    if not match:
        return None
    return int(float(match.group(1).replace(",", "")) * {"": 1, "K": 1000, "M": 1_000_000}[match.group(2)])


def parse_openai_page(markdown):
    """只读官方 Standard 表（不混入 Batch / Fast 的折扣或倍数）→ {openai/<型号>: 价格}。"""
    # 标准表到下一个三级标题为止：后面紧跟的 Fast / Ultrafast 是加价表，混进来会把价格算成两倍
    start = markdown.find("### Standard pricing data")
    end = markdown.find("\n### ", start + 1) if start >= 0 else -1
    if start < 0 or end < 0:
        raise ValueError("OpenAI Standard pricing section not found")
    if not re.search(r"Prices per (?:1M|1,000,000) tokens", markdown[:start], re.IGNORECASE):
        raise ValueError("OpenAI pricing unit is not per million tokens")
    threshold = _context_threshold(markdown)
    header, models = [], {}
    for line in markdown[start:end].splitlines():
        if not line.strip().startswith("|"):
            continue
        cells = [cell.strip().strip("`") for cell in line.strip().strip("|").split("|")]
        if cells[0].lower() == "model":
            header = [re.sub(r"[^a-z0-9]", "", cell.lower()) for cell in cells]
            continue
        if not header or len(header) != len(cells):
            continue
        name = re.fullmatch(r"((?:gpt-\d|o\d)[a-z0-9.-]*)(?:\s+\([^|]+\))?", cells[0])
        if not name:
            continue
        row = dict(zip(header, cells))
        tiered = "shortcontextinput" in row
        prefix = "shortcontext" if tiered else ""
        pin, pout = _dollars(row.get(prefix + "input", "")), _dollars(row.get(prefix + "output", ""))
        if pin is None or pout is None or pin <= 0 or pout <= 0:
            continue
        cache_read = _optional_dollars(row.get(prefix + "cachedinput", ""))
        cache_write = _optional_dollars(row.get(prefix + "30mwrite", "-"))
        if cache_read is None or cache_write is None:
            continue
        price = {"in": pin, "out": pout, "cache_read": cache_read, "cache_write": cache_write}
        if tiered and _dollars(row.get("longcontextinput", "")) is not None:
            if threshold is None or not 0 < threshold <= 10_000_000:
                raise ValueError("OpenAI long-context threshold not found")
            long_out = _dollars(row.get("longcontextoutput", ""))
            long_cache = _optional_dollars(row.get("longcontextcachedinput", ""))
            if long_out is None or long_out <= 0 or long_cache is None:
                continue
            price["long_context"] = {"threshold": threshold, "in": _dollars(row["longcontextinput"]),
                                     "out": long_out, "cache_read": long_cache}
        models["openai/" + name.group(1)] = price
    if len(models) < 3:
        raise ValueError("OpenAI pricing table is incomplete")
    return models


def update_openai(fetch=None, now=None):
    """核对 OpenAI 官方价 → pricing_official.json；返回要打印的一行。"""
    raw = (fetch or (lambda: _fetch(OPENAI_URL, OPENAI_MAX_BYTES, 20, host=OPENAI_HOST, headers={
        "User-Agent": "Tokei/1.0 (public pricing check)", "Accept": "text/markdown"})))()
    fetched = parse_openai_page(raw.decode("utf-8") if isinstance(raw, bytes) else raw)
    stamp = int(now if now is not None else time.time())
    saved = load_json(official_path(), {})
    models = dict(saved.get("models")) if isinstance(saved, dict) and isinstance(saved.get("models"), dict) else {}
    for model, price in fetched.items():
        models[model] = dict(price, source=OPENAI_URL, verified_at=stamp)
    write_json(official_path(), {"_meta": {"source": OPENAI_URL, "verified_at": stamp, "count": len(fetched)},
                                 "models": models})
    return f"已核对 {len(fetched)} 个 OpenAI 官方模型价格"


# ---------------------------------------------------------------- 到期判断

def _recent(value, window, now):
    return (isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)
            and -300 <= now - value < window)


def refresh_due(state, unknown=(), now=None, official_known=True):
    now = time.time() if now is None else now
    state = state if isinstance(state, dict) else {}
    if _recent(state.get("last_attempt"), NEW_MODEL_INTERVAL, now):
        return False
    if state.get("errors") and _recent(state.get("last_attempt"), RETRY_INTERVAL, now):
        return False
    if any(not _recent(state.get(key), REFRESH_INTERVAL, now) for key in ("catalog_checked_at", "openai_checked_at")):
        return True
    if not official_known:
        return True
    if state.get("unknown_signature") == signature(unknown):
        return False
    return bool(set(unknown) - set(state.get("checked_models") or []))


def signature(models):
    return hashlib.sha256("\n".join(sorted(models)).encode()).hexdigest()


# ---------------------------------------------------------------- 命令

def update_prices(auto=False, out=None, err=None, sources=None, now=None):
    """`--update-prices` / `--auto-update-prices`；返回退出码。sources 供测试换掉联网部分。"""
    out, err = out or sys.stdout, err or sys.stderr
    sources = sources or {"catalog": update_catalog, "openai": update_openai}
    fd = lock()
    if auto:
        for _ in range(20):   # 排队的父进程写完状态才放锁，这里最多等 1 秒
            if fd is not None:
                break
            time.sleep(0.05)
            fd = lock()
    if fd is None:
        print("价格核对已在后台进行", file=out)
        return 0
    try:
        now_time = time.time() if now is None else now
        state = load_json(state_path(), {})
        state = state if isinstance(state, dict) else {}
        pending = state.pop("pending_models", [])
        if auto and not refresh_due(state, pending, now_time, official_known=bool(PriceBook().official)):
            state["scheduled_at"] = 0
            write_json(state_path(), state)
            return 0
        state.update(last_attempt=int(now_time), scheduled_at=0, errors=[])
        write_json(state_path(), state)
        success = False
        for name, update in sources.items():
            try:
                if name == "catalog" and auto:
                    line = _update_catalog_in_user_dir(update)
                else:
                    line = update()
                if line:
                    print(line, file=out)
                state[name + "_checked_at"] = int(time.time())
                success = True
            except Exception as error:
                state["errors"].append(name)
                if name == "catalog":
                    print(f"更新失败:{error}", file=err)
                print(f"{name} 价格核对失败，保留已有价格: {type(error).__name__}", file=err)
        state["checked_models"] = sorted(set(state.get("checked_models") or []) | set(pending))[-256:]
        state["unknown_signature"] = signature(pending)
        write_json(state_path(), state)
        return 0 if success else 1
    finally:
        unlock(fd)


def _update_catalog_in_user_dir(update):
    """后台核价只写用户目录，不改 Git 跟踪的发布基准价目表。"""
    target = user_file("pricing.json")
    if not os.path.isfile(target):
        bundled = writable_file("pricing.json")
        if os.path.isfile(bundled) and bundled != target:
            os.makedirs(os.path.dirname(target), exist_ok=True)
            import shutil
            shutil.copy2(bundled, target)
    return update()


def exact_match(book, model):
    text = (model or "").strip()
    if not text or text.lower() == "<synthetic>":
        return True
    if book.alias(text):
        return True
    normalized = book.normalize(text)
    return bool(normalized) and book.in_catalog(normalized)


def sibling_estimate(book, model):
    """同家族同档位的其他型号里，名字排序最靠后的一个的价格。"""
    low = model.lower()
    tier = next((name for name in TIERS if name in low), None)
    if not tier:
        return None
    table = {}
    table.update(book.catalog)
    table.update(book.overrides)
    families = [word for word in _FAMILY_WORDS if word in low]
    found = sorted((model_id, price) for model_id, price in table.items()
                   if tier in model_id.lower() and any(word in model_id.lower() for word in families))
    if not found:
        return None
    best_id, best = found[-1]
    return {"source": best_id, **{key: best.get(key, 0) for key in PRICE_KEYS}}


_FAMILY_WORDS = ("fable", "opus", "sonnet", "haiku", "gpt-5", "qwen", "deepseek", "grok", "glm", "mimo", "hy3")


def update_unknown(models=None, out=None):
    """`--update-unknown`：给价格表里没有的本机模型估价，写进 pricing_overrides.json。"""
    out = out or sys.stdout
    book = PriceBook()
    names = sorted(set(models if models is not None else local_models()))
    unknown = [name for name in names if not exact_match(book, name)]
    if not unknown:
        print(json.dumps({"status": "ok", "message": "所有模型价格已匹配", "count": 0, "added": []},
                         ensure_ascii=False), file=out)
        return 0
    target = writable_file("pricing_overrides.json")
    overrides = load_json(target, None)
    if not isinstance(overrides, dict):
        overrides = {"models": {}, "aliases": {}}
    models_table = overrides.setdefault("models", {})
    aliases = overrides.setdefault("aliases", {})
    added = []
    for name in unknown:
        canonical = book.normalize(name)
        if not canonical:
            continue
        estimate = sibling_estimate(book, name)
        if estimate:
            models_table[canonical] = {key: estimate[key] for key in PRICE_KEYS}
            if name != canonical:
                aliases[name] = canonical
            added.append({"model": name, "canonical": canonical, "price": estimate,
                          "method": f"estimated from {estimate['source']}"})
        else:
            if name != canonical and canonical not in aliases:
                aliases[name] = canonical
            added.append({"model": name, "canonical": canonical, "price": None,
                          "method": "no estimate available, using fallback"})
    write_json(target, overrides, indent=2)
    print(json.dumps({"status": "ok", "count": len(added), "added": added}, ensure_ascii=False), file=out)
    return 0


# ---------------------------------------------------------------- 本机模型名

def _jsonl_values(path, marker, pick):
    try:
        with open(path, encoding="utf-8", errors="ignore") as handle:
            for line in handle:
                if marker not in line:
                    continue
                try:
                    value = pick(json.loads(line))
                except (ValueError, AttributeError, TypeError):
                    continue
                if value:
                    yield str(value)
    except OSError:
        return


def _walk(roots, pattern):
    for root in roots:
        if os.path.isdir(root):
            yield from glob.glob(os.path.join(root, "**", pattern), recursive=True)


def local_models():
    """扫本机日志里出现过的原始模型名：Claude、Gemini、Pi、WorkBuddy 三个目录、Qwen Code。"""
    from .tools import claude, gemini, pi, qwencode, workbuddy
    found = set()
    for path in _walk([claude.log_root()], "*.jsonl"):
        for name in _jsonl_values(path, '"model"', lambda o: (o.get("message") or {}).get("model")):
            if name != "<synthetic>":
                found.add(name)
    for path in gemini.session_files():
        if path.endswith(".db"):
            continue   # Antigravity 的 protobuf 数据库不解析
        if path.endswith(".json"):
            record = load_json(path, None)
            name = _gemini_model(record)
            if name:
                found.add(str(name))
            continue
        for name in _jsonl_values(path, '"model"', _gemini_model):
            found.add(name)
    for path in pi.jsonl_files(pi.session_dirs()):
        for name in _jsonl_values(path, '"usage"', lambda o: (o.get("message") or {}).get("model")
                                  if (o.get("message") or {}).get("role") == "assistant" else None):
            found.add(name)
    for tool in ("workbuddy", "workbuddy_ai", "codebuddy"):
        for path in _walk([workbuddy.project_root(tool)], "*.jsonl"):
            for name in _jsonl_values(path, '"usage"', _workbuddy_model):
                found.add(name)
    requests, summary = qwencode.sources()
    for path in requests:
        for name in _jsonl_values(path, '"model"', lambda o: o.get("model")):
            found.add(name)
    if summary:
        for record in _jsonl_values(summary, '"models"', lambda o: json.dumps(list(o["models"]))
                                    if isinstance(o.get("models"), dict) else None):
            found.update(str(name) for name in json.loads(record))
    return found


def _gemini_model(record):
    if not isinstance(record, dict):
        return None
    if record.get("model"):
        return record["model"]
    for message in record.get("messages") or ():
        if isinstance(message, dict) and message.get("model"):
            return message["model"]
    return None


def _workbuddy_model(record):
    provider = record.get("providerData") or (record.get("message") or {}).get("providerData") or {}
    return provider.get("requestModelName") or provider.get("requestModelId") or provider.get("model")


# ---------------------------------------------------------------- 后台核价

def unknown_models(usage):
    """今天范围里价格表没有精确匹配的模型 → 小写后的哈希集合（不落明文）。"""
    book = PriceBook()
    hashes = set()
    for tool in usage.values():
        if not isinstance(tool, dict):
            continue
        ranges = tool.get("ranges")
        today = ranges.get("today") if isinstance(ranges, dict) else None
        for model in (today.get("models") or []) if isinstance(today, dict) else []:
            if not isinstance(model, dict):
                continue
            name = model.get("model_id") or model.get("name")
            if isinstance(name, str) and not exact_match(book, name):
                hashes.add(hashlib.sha256(name.lower().encode()).hexdigest())
    return hashes


def auto_pricing_enabled(env=None):
    env = os.environ if env is None else env
    if str(env.get("TOKEI_AUTO_PRICING", "")).lower() in ("0", "false", "off"):
        return False
    config = load_json(user_file("config.json"), {})
    return not (isinstance(config, dict) and config.get("auto_pricing_enabled") is False)


def child_command():
    """后台核价子进程的命令行：打包成 .pyz 就跑 .pyz 本身，否则 python -m collector。"""
    archive = sys.argv[0] if sys.argv and sys.argv[0].endswith(".pyz") else None
    base = [sys.executable, os.path.abspath(archive)] if archive else [sys.executable, "-m", "collector"]
    return base + ["--auto-update-prices"]


def schedule_refresh(usage, launch=None, now=None):
    """完整采集结束后后台核价；不等下载、不抛异常。返回是否启动了子进程。"""
    try:
        return _schedule(usage, launch, now)
    except (OSError, TypeError, ValueError):
        return False


def _schedule(usage, launch, now):
    if not auto_pricing_enabled():
        return False
    unknown = unknown_models(usage)
    known = bool(PriceBook().official)
    if not refresh_due(load_json(state_path(), {}), unknown, now, official_known=known):
        return False
    fd = lock()
    if fd is None:
        return False
    state = {}
    try:
        state = load_json(state_path(), {})
        state = state if isinstance(state, dict) else {}
        moment = time.time() if now is None else now
        queued = state.get("scheduled_at", 0)
        if (isinstance(queued, (int, float)) and SCHEDULE_WINDOW[0] <= moment - queued < SCHEDULE_WINDOW[1]
                or not refresh_due(state, unknown, moment, official_known=known)):
            return False
        pid = (launch or _launch)()
        write_json(state_path(), dict(state, scheduled_at=moment, pending_models=sorted(unknown), pid=pid))
        return True
    except OSError:
        write_json(state_path(), dict(state, last_attempt=int(time.time()), scheduled_at=0, errors=["launch"]))
        return False
    finally:
        unlock(fd)


def _launch():
    kwargs = {}
    if os.name == "nt":
        kwargs["creationflags"] = getattr(subprocess, "CREATE_NO_WINDOW", 0)
    else:
        kwargs["start_new_session"] = True
    if not (sys.argv and sys.argv[0].endswith(".pyz")):
        # python -m collector 要在包的上一层目录里才找得到包，和当前工作目录无关
        kwargs["cwd"] = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    process = subprocess.Popen(child_command(), stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                               stderr=subprocess.DEVNULL, close_fds=True, **kwargs)
    return process.pid
