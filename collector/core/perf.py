"""输出速度与首字延迟的统计。

每个模型一份累加值：o 输出 token、g 生成秒数、n 样本数、th 首字延迟直方图（细分桶）。
平均速度 = o ÷ g；首字延迟取直方图中位数。
"""

import math

MIN_OUTPUT = 20          # 输出太少的请求，时间基本花在网络和排队上，速度没有意义
MAX_TOKENS_PER_SECOND = 3000.0
MAX_SECONDS = 1800.0     # 单个请求超过半小时，多半是中途挂起或时间戳错位
MAX_FIRST_TOKEN = 120.0
BUCKET_BASE = 0.05       # 0 号桶是 [0, 0.05)，第 k 桶是 [0.05×1.05^(k-1), 0.05×1.05^k)
BUCKET_RATIO = 1.05
# 早期数据里首字延迟存的是粗分桶 "t"，按桶中点折进细分桶
LEGACY_EDGES = (0.2, 0.4, 0.6, 0.8, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0, 3.5, 4.0,
                5.0, 6.0, 8.0, 10.0, 15.0, 20.0, 30.0, 45.0, 60.0, 120.0)


def bucket_of(seconds):
    if seconds < BUCKET_BASE:
        return 0
    return int(math.floor(math.log(seconds / BUCKET_BASE) / math.log(BUCKET_RATIO))) + 1


def bucket_bounds(bucket):
    if bucket <= 0:
        return 0.0, BUCKET_BASE
    return BUCKET_BASE * BUCKET_RATIO ** (bucket - 1), BUCKET_BASE * BUCKET_RATIO ** bucket


def add_sample(perf, model, out_tokens, seconds, first_token=None, *, includes_wait=False,
               samples=1, estimated=False):
    """记一次请求；不可信的样本（太短、太慢、太快）丢掉，返回是否记上。

    includes_wait：秒数从发出请求算起、含首字等待（记进 en）；
    samples：这段时间里其实是几次请求（只拿得到合计时）；estimated：秒数是推算的（记进 estimated）。
    """
    try:
        out = int(out_tokens or 0)
        gen = float(seconds or 0)
    except (TypeError, ValueError, OverflowError):
        return False
    if samples < 1 or out < MIN_OUTPUT or not 0.2 < gen <= MAX_SECONDS or out / gen > MAX_TOKENS_PER_SECOND:
        return False
    stats = perf.setdefault(model or "unknown", {"o": 0, "g": 0.0, "n": 0})
    stats["o"] += out
    stats["g"] = round(stats["g"] + gen, 3)
    stats["n"] += samples
    if includes_wait:
        stats["en"] = stats.get("en", 0) + samples
    if estimated:
        stats["estimated"] = stats.get("estimated", 0) + samples
    try:
        first = float(first_token) if first_token is not None else None
    except (TypeError, ValueError):
        first = None
    if first is not None and 0 <= first <= MAX_FIRST_TOKEN:
        hist = stats.setdefault("th", {})
        bucket = str(bucket_of(first))
        hist[bucket] = hist.get(bucket, 0) + 1
    return True


def merge(target, source):
    """把 source 的各模型累加值加进 target。"""
    for model, stats in (source or {}).items():
        if not isinstance(stats, dict):
            continue
        into = target.setdefault(model, {"o": 0, "g": 0.0, "n": 0})
        into["o"] += int(stats.get("o", 0) or 0)
        into["g"] = round(into["g"] + float(stats.get("g", 0) or 0), 3)
        into["n"] += int(stats.get("n", 0) or 0)
        for field in ("en", "estimated"):
            if stats.get(field):
                into[field] = int(into.get(field, 0) or 0) + int(stats[field])
        for key in ("th", "t"):
            for bucket, count in (stats.get(key) or {}).items():
                hist = into.setdefault(key, {})
                hist[bucket] = hist.get(bucket, 0) + count
    return target


def _histogram(stats):
    hist = {int(b): int(c or 0) for b, c in (stats.get("th") or {}).items() if int(c or 0) > 0}
    room = int(stats.get("n", 0) or 0) - sum(hist.values())
    for bucket, count in sorted((stats.get("t") or {}).items(), key=lambda item: int(item[0])):
        count = min(int(count or 0), room)
        if count <= 0:
            continue
        index = int(bucket)
        low = LEGACY_EDGES[index - 1] if 0 < index <= len(LEGACY_EDGES) else 0.0
        fine = bucket_of((low + LEGACY_EDGES[min(index, len(LEGACY_EDGES) - 1)]) / 2)
        hist[fine] = hist.get(fine, 0) + count
        room -= count
    return hist


def _median(hist):
    buckets = sorted((b, c) for b, c in hist.items() if c > 0)
    total = sum(c for _, c in buckets)
    if not total:
        return None

    def at_rank(rank):
        seen = 0
        for bucket, count in buckets:
            if seen + count >= rank:
                low, high = bucket_bounds(bucket)
                return low + (high - low) * ((rank - seen - 0.5) / count)
            seen += count

    # 偶数个样本取中间两个的平均；奇数时两次取同一个
    return round((at_rank((total + 1) // 2) + at_rank((total + 2) // 2)) / 2, 2)


def _row(stats):
    if not stats or not stats.get("g"):
        return None
    hist = _histogram(stats)
    row = {"tps": round(stats["o"] / stats["g"], 1), "ttft": _median(hist),
           "n": stats["n"], "o": stats["o"], "g": round(stats["g"], 3),
           "tn": sum(hist.values()), "th": {str(b): hist[b] for b in sorted(hist)},
           "en": min(int(stats.get("en", 0) or 0), stats["n"])}
    if stats.get("estimated"):
        row["estimated"] = min(int(stats["estimated"]), stats["n"])
    return row


def summary(perf, display_name):
    """{tps, ttft, n, o, g, tn, th, en, models: {展示名: 同结构}}；没有样本返回 None。"""
    total, by_name = {}, {}
    for model, stats in (perf or {}).items():
        merge(total, {"*": stats})
        merge(by_name, {display_name(model): stats})
    overall = _row(total.get("*"))
    if not overall:
        return None
    overall["models"] = {name: row for name, row in
                         ((name, _row(stats)) for name, stats in by_name.items()) if row}
    return overall
