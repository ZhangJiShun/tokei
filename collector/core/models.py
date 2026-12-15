"""模型名的展示与归并：claude-opus-5-5 → Opus 5.5，同一模型的不同写法合成一行。"""

import re

_CLAUDE_FAMILIES = (("fable", "Fable"), ("opus", "Opus"), ("sonnet", "Sonnet"), ("haiku", "Haiku"))
_GPT_VARIANTS = (("astra", "Astra"), ("sol", "Sol"), ("luna", "Luna"), ("terra", "Terra"),
                 ("mini", "Mini"), ("pro", "Pro"))


def _segment(token, text):
    return re.search(rf"(?:^|[-_/ ]){token}(?:$|[-_/ ])", text) is not None


def display_name(model):
    """给人看的模型名。"""
    if not model or model == "<synthetic>":
        return "合成"
    if model == "unknown":
        return "未知"
    low = model.lower()
    for key, label in _CLAUDE_FAMILIES:
        if key in low:
            # 新写法版本在家族名之后（opus-5-5 / opus-5.5），老写法在之前（claude-3-5-sonnet）；
            # 版本段最多两位，日期不会被当成版本
            found = (re.search(rf"{key}[-_ ]?(\d{{1,2}})(?:[-.](\d{{1,2}}))?(?!\d)", low)
                     or re.search(rf"(\d{{1,2}})(?:[-.](\d{{1,2}}))?[-_ ]{key}", low))
            if not found:
                return label
            major, minor = found.group(1), found.group(2)
            return f"{label} {major}.{minor}" if minor else f"{label} {major}"
    if "gpt" in low:
        if _segment("reserve", low):
            return "Luna Reserve"
        found = re.search(r"gpt[- ]?(\d+(?:\.\d+)?)", low)
        labels = [label for token, label in _GPT_VARIANTS if _segment(token, low)]
        suffix = f" {' '.join(labels)}" if labels else ""
        return f"GPT-{found.group(1)}{suffix}" if found else "GPT"
    if "mimo" in low:
        name = model.split("/")[-1]
        parts = [p for p in re.sub(r"^mimo[- ]?v?", "", name, flags=re.I).strip().split("-") if p]
        if not parts:
            return "MiMo"
        head = ("MiMo-V" if parts[0][0].isdigit() else "MiMo-") + parts[0]
        return "-".join([head] + [p.capitalize() for p in parts[1:]])
    if low.split("/")[-1].startswith("minimax"):
        rest = model.split("/")[-1][len("minimax"):]
        parts = [p for p in re.split(r"[-\s]+", rest) if p]
        return " ".join(["MiniMax"] + [p[:1].upper() + p[1:] for p in parts])
    name = re.sub(r"[-: ](free|preview|latest)$", "", model.split("/")[-1], flags=re.I).replace("-", " ")
    return " ".join(w[:1].upper() + w[1:] if w[:1].isalpha() else w for w in name.split())


def _merge_key(model):
    """同一模型不同写法的归并键：只吸收厂商前缀有无、大小写、「.」与「-」。"""
    s = (model or "").strip().lower()
    if not s or s == "unknown" or s.startswith("group/"):
        return s
    return s.rsplit("/", 1)[-1].replace(".", "-")


def _has_provider(model):
    s = (model or "").strip()
    return "/" in s and not s.startswith("group/")


def representatives(models):
    """{原始名: 代表名}：同一归并键下优先带厂商前缀的写法，否则用最先出现的。"""
    chosen = {}
    for model in models:
        key = _merge_key(model)
        current = chosen.get(key)
        if current is None or (_has_provider(model) and not _has_provider(current)):
            chosen[key] = model
    return {model: chosen[_merge_key(model)] for model in models}


def merge_spellings(models):
    """把同一模型的不同写法合成一行，数值逐项相加。"""
    reps = representatives(models)
    merged = {}
    for model, usage in models.items():
        target = merged.setdefault(reps[model], {})
        for field, value in usage.items():
            if isinstance(value, (int, float)) and not isinstance(value, bool):
                target[field] = target.get(field, 0) + value
    return merged


def token_model_rows(models, book, price_model=None):
    """按价格表身份合并后的模型行，按成本从高到低；附单价，单价借自别的模型时用 pref 注明。"""
    canonical = {}
    for model, usage in merge_spellings(models).items():
        row = canonical.setdefault(book.identity(model), {})
        for field in ("in", "out", "cr", "cw", "reason", "cost", "cost_cny", "credits"):
            row[field] = row.get(field, 0) + usage.get(field, 0)
    rows = []
    for model_id, v in sorted(canonical.items(), key=lambda kv: -kv[1].get("cost", 0)):
        if price_model is not None:
            price_id = price_model(model_id) if model_id else None
            price_id = book.pricing_id(price_id) or price_id
        else:
            price_id = book.pricing_id(model_id) if model_id else None
        p = book.price(price_id) if price_id else {"in": 0.0, "out": 0.0, "cache_read": 0.0}
        borrowed = display_name(price_id) if price_id and book.identity(price_id) != model_id else None
        native = v.get("cost_cny")
        rows.append({"model_id": model_id, "name": display_name(model_id),
                     "in": v.get("in", 0), "out": v.get("out", 0), "cr": v.get("cr", 0),
                     "cw": v.get("cw", 0), "reason": v.get("reason", 0), "cost": v.get("cost", 0),
                     "cost_cny": v.get("cost_cny", 0), "credits": v.get("credits", 0),
                     "pin": 0 if native else p["in"], "pout": 0 if native else p["out"],
                     "pcr": 0 if native else p["cache_read"], "pref": None if native else borrowed})
    return rows
