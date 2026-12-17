#!/usr/bin/env python3
"""从各家官方价格页生成随安装包发布的 pricing.json。

做法：以仓库里现有的 pricing.json 为底，逐家读官方价格页，把读到的模型价格写进去；
官方页读不到的模型保留原值，并在条目里用 source 写明价格出处。

用法：
  python3 scripts/build_pricing.py                 联网读官方页，只打印和现有价格表的差异
  python3 scripts/build_pricing.py --write         同上，并写回 pricing.json
  python3 scripts/build_pricing.py --pages DIR     不联网，从 DIR 里读事先存好的页面（文件名见 SOURCES）
  python3 scripts/build_pricing.py --save-pages DIR  联网读到的页面另存一份到 DIR，方便复查

价格单位：每百万 token 美元，字段和采集器的读取代码一致（collector/core/pricing.py）：
  in 输入、out 输出、cache_read 缓存读、cache_write 缓存写（Anthropic 是 5 分钟档），
  write1h 只有 Anthropic 有（1 小时缓存写）。
只用标准库；联网只对下面列出的官方地址发 GET 请求，跳转只许留在同一个主机。
"""
import argparse
import html
import json
import os
import re
import sys
from datetime import datetime
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

from collector.pricing_update import _fetch  # noqa: E402  只读复用采集器的抓取（跳转只许同主机、限大小）

PRICING_FILE = ROOT / "pricing.json"
PRICE_FIELDS = ("in", "out", "cache_read", "cache_write", "write1h")
MAX_BYTES = 4 * 1024 * 1024
CATALOG_SOURCE = "openrouter.ai/api/v1/models"


# ---------------------------------------------------------------- 小工具

def dollars(text):
    """文字里第一个美元金额；没有返回 None。"""
    match = re.search(r"\$\s*([\d,]+(?:\.\d+)?)", text or "")
    return float(match.group(1).replace(",", "")) if match else None


def clean(text):
    text = re.sub(r"<sup>.*?</sup>", "", text or "")
    text = re.sub(r"<[^>]+>", " ", text)
    return re.sub(r"\s+", " ", html.unescape(text).replace("\\$", "$")).strip()


def md_rows(markdown):
    """Markdown 表格的每一行 → 单元格列表（去掉分隔行）。"""
    for line in markdown.splitlines():
        line = line.strip()
        if not line.startswith("|"):
            continue
        cells = [clean(cell) for cell in line.strip("|").split("|")]
        if cells and all(re.fullmatch(r":?-+:?", cell) for cell in cells if cell):
            continue
        yield cells


def section(text, start, end=None):
    begin = text.find(start)
    if begin < 0:
        raise ValueError(f"页面里找不到「{start}」，页面结构可能变了")
    stop = text.find(end, begin + len(start)) if end else -1
    return text[begin:stop if stop >= 0 else len(text)]


def require(models, minimum, vendor):
    if len(models) < minimum:
        raise ValueError(f"{vendor} 只读到 {len(models)} 个模型，少于 {minimum} 个，页面结构可能变了")
    return models


# ---------------------------------------------------------------- 各家解析

def parse_openai(text):
    """「Standard」一节（不含 Batch / Fast / Ultrafast 的折扣或加价表）。
    分长短上下文的只取短上下文那一档，长上下文加价由采集器另行处理；「-」表示没有这一项，记 0。"""
    models = {}
    header = []
    for cells in md_rows(section(text, "### Standard pricing data", "\n### ")):
        if cells[0].lower() == "model":
            header = [re.sub(r"^short context ", "", cell.lower()) for cell in cells]
            continue
        if len(cells) != len(header):
            continue
        row = dict(zip(header, cells))
        name = re.fullmatch(r"((?:gpt-\d|o\d)[a-z0-9.-]*)(?: \(.*\))?", cells[0].strip("`"))
        pin, pout = dollars(row.get("input")), dollars(row.get("output"))
        if not name or not pin or not pout:
            continue
        models["openai/" + name.group(1)] = {
            "in": pin, "out": pout, "cache_read": dollars(row.get("cached input")) or 0.0,
            "cache_write": dollars(row.get("30m write")) or 0.0}
    return require(models, 5, "OpenAI")


def anthropic_id(name):
    name = name.split(" (")[0].strip().lower()   # 去掉「（限量开放）」「（已退役）」这类说明
    match = re.fullmatch(r"claude ([a-z]+) (\d+(?:\.\d+)?)", name)
    return f"anthropic/claude-{match.group(1)}-{match.group(2)}" if match else None


def parse_anthropic(text):
    """「Model pricing」表：基础输入、5 分钟缓存写、1 小时缓存写、缓存读、输出。
    Haiku 5.5 分两行，只取 10 万 token 以内那一档（超过后 5 倍由采集器内置规则处理）。"""
    models = {}
    for cells in md_rows(section(text, "| Model | Base input tokens", "\n\n")):
        if len(cells) != 6 or cells[0] == "Model" or "over 100,000" in cells[0]:
            continue
        model = anthropic_id(cells[0])
        values = [dollars(cell) for cell in cells[1:]]
        if not model or None in values:
            continue
        pin, write5m, write1h, cache_read, pout = values
        models[model] = {"in": pin, "out": pout, "cache_read": cache_read,
                         "cache_write": write5m, "write1h": write1h}
    return require(models, 5, "Anthropic")


def _html_cells(row):
    return [clean(cell) for cell in re.findall(r"<t[hd][^>]*>(.*?)</t[hd]>", row, re.S)]


# 语音、图像、视频、嵌入这类模型按分钟、按张计价或只收输入，套不进按 token 的价格表，保留目录值
GOOGLE_SKIP = re.compile(r"tts|live|transcribe|image|banana|genie|omni|robotics|decision|embedding|lyria|veo|imagen")
SCHEDULED_CHANGES = []   # 官方页写明了日后调价的：(模型, 字段, 生效日, 新价)


def effective_dollars(cell, today, model=None, key=None):
    """付费列的价格。写了「$A 到某日为止。$B 从某日起」的，按生成当天生效的那个取。"""
    cell = re.sub(r"\$\s*[\d,.]+\s*/\s*1,000,000 tokens per hour.*", "", cell)   # 缓存存储费按小时收，不算
    amount = dollars(cell)
    for value, when in re.findall(r"\$\s*([\d,.]+)[^$]*?starting ([A-Z][a-z]+ \d{1,2}, \d{4})", cell):
        start = datetime.strptime(when, "%B %d, %Y").date()
        if start <= today:
            amount = float(value.replace(",", ""))
        elif model:
            SCHEDULED_CHANGES.append((model, key, start.isoformat(), float(value.replace(",", ""))))
    return amount


def parse_google(text, today=None):
    """每个模型一节，取「Standard」下第一张表的付费列。
    分档的价格（如 20 万 token 以内 / 以上、文字 / 音频）取第一档。
    Google 的缓存按存储时长收费，不按写入 token 收，所以不给 cache_write（保留原值）。"""
    today = today or datetime.now().date()
    models = {}
    for block in re.split(r"\n## ", text)[1:]:
        ids_line = block.split("\n\n", 2)[1] if block.count("\n\n") >= 2 else ""
        ids = [i for i in re.findall(r"`((?:gemini|gemma)-[a-z0-9.-]+)`", ids_line) if not GOOGLE_SKIP.search(i)]
        standard = block.find("\nStandard\n")
        if not ids or standard < 0:
            continue
        table = re.search(r"<table>(.*?)</table>", block[standard:], re.S)
        if not table:
            continue
        price = {}
        for row in re.findall(r"<tr>(.*?)</tr>", table.group(1), re.S):
            cells = _html_cells(row)
            if len(cells) < 3:
                continue
            label, paid = cells[0].lower(), cells[-1]
            key = ("in" if label.startswith("input price") else
                   "out" if label.startswith("output price") else
                   "cache_read" if label.startswith("context caching price") else None)
            if key and dollars(paid) is not None:
                price[key] = effective_dollars(paid, today, ids[0], key)
        if "in" in price and "out" in price:
            price.setdefault("cache_read", 0.0)
            for model in ids:
                models[f"google/{model}"] = dict(price)
    return require(models, 5, "Google")


def parse_xai(text):
    """「Text API Pricing」表；分两行的取 20 万 token 以内那一档。"""
    models = {}
    for cells in md_rows(section(text, "### Text API Pricing", "\n###")):
        if len(cells) != 5 or cells[0] == "Model" or "≥" in cells[0]:
            continue
        model = re.sub(r"\(.*?\)", "", cells[0]).strip().lower()
        pin, cache_read, pout = dollars(cells[2]), dollars(cells[3]), dollars(cells[4])
        if re.fullmatch(r"grok-[a-z0-9.-]+", model) and None not in (pin, cache_read, pout):
            models[f"x-ai/{model}"] = {"in": pin, "out": pout, "cache_read": cache_read}
    return require(models, 3, "xAI")


# 官方页脚注写明：deepseek-flash 现由 V4.1-Flash 提供，旧名 deepseek-v4-flash、
# deepseek-v4-flash-vision-exp 照 Flash 价计；deepseek-v4-pro 现在的版本是 V4-Pro-0813。
DEEPSEEK_SAME_PRICE = {
    "deepseek-flash": ("deepseek-v4.1-flash", "deepseek-v4-flash", "deepseek-v4-flash-vision-exp"),
    "deepseek-v4-pro": ("deepseek-v4-pro-0813",),
}


def parse_deepseek(text):
    """价格分高峰 / 低谷两档，这里取低谷价（一周大部分时间都是低谷）。
    DeepSeek 官方直连的账单采集器另按调用时刻分档计算，不用这里的数。"""
    header, price = [], {}
    for cells in md_rows(section(text, "## Model Details", "\n## ")):
        if cells[0] == "MODEL":
            header = [re.sub(r"\(\d+\)$", "", cell).strip().lower() for cell in cells]
            continue
        if not header or len(cells) != len(header) or not cells[0].startswith("PRICING"):
            continue
        if cells[2].upper() != "OFF-PEAK":
            continue
        kind = cells[1].upper()
        key = ("cache_read" if "CACHE HIT" in kind else "in" if "CACHE MISS" in kind else
               "out" if "OUTPUT" in kind else None)
        for name, cell in zip(header[3:], cells[3:]):
            if key and dollars(cell) is not None:
                price.setdefault(name, {})[key] = dollars(cell)
    models = {}
    for name, value in price.items():
        if {"in", "out", "cache_read"} <= set(value):
            for alias in (name,) + DEEPSEEK_SAME_PRICE.get(name, ()):
                models[f"deepseek/{alias}"] = dict(value)
    return require(models, 2, "DeepSeek")


def parse_minimax(text):
    """LLM 一节里的「Official Models」表（第三方模型那张表不算）。"""
    models = {}
    for cells in md_rows(section(text, "### Official Models", "\n###")):
        if len(cells) != 4 or cells[0] == "Model":
            continue
        model = cells[0].replace("*", "").strip().lower()
        values = [dollars(cell) for cell in cells[1:]]
        if re.fullmatch(r"minimax-[a-z0-9.-]+", model) and None not in values:
            models[f"minimax/{model}"] = {"in": values[0], "out": values[1], "cache_read": values[2]}
    return require(models, 2, "MiniMax")


# 厂商, 官方地址, 解析函数, --pages 时读的文件名
SOURCES = (
    ("OpenAI", "https://developers.openai.com/api/docs/pricing.md", parse_openai, "openai.md"),
    ("Anthropic", "https://platform.claude.com/docs/en/about-claude/pricing.md", parse_anthropic, "anthropic.md"),
    ("Google", "https://aistudio.google.com/docs/pricing.md", parse_google, "google.md"),
    ("xAI", "https://docs.grok.com/developers/models.md", parse_xai, "xai.md"),
    ("DeepSeek", "https://api-docs.deepseek.com/quick_start/pricing.md", parse_deepseek, "deepseek.md"),
    ("MiniMax", "https://platform.minimax.io/docs/guides/pricing.md", parse_minimax, "minimax.md"),
)


# ---------------------------------------------------------------- 生成与对比

def read_page(url, filename, pages_dir, save_dir):
    if pages_dir:
        return (Path(pages_dir) / filename).read_text(encoding="utf-8")
    raw = _fetch(url, MAX_BYTES, 30, headers={"User-Agent": "Tokei pricing builder (public price pages)",
                                               "Accept": "text/markdown, text/plain"})
    text = raw.decode("utf-8")
    if save_dir:
        os.makedirs(save_dir, exist_ok=True)
        (Path(save_dir) / filename).write_text(text, encoding="utf-8")
    return text


def collect_official(pages_dir=None, save_dir=None):
    """{模型 ID: (价格, 来源地址)}，以及读失败的厂商 {厂商: 原因}。"""
    official, failures = {}, {}
    for vendor, url, parse, filename in SOURCES:
        try:
            for model, price in parse(read_page(url, filename, pages_dir, save_dir)).items():
                official[model] = (price, url)
        except Exception as error:   # 一家读不到不影响别家，这家的模型保留原值
            failures[vendor] = f"{type(error).__name__}: {error}"
    return official, failures


def build(old, official, stamp):
    old_models = old.get("models") if isinstance(old.get("models"), dict) else {}
    old_meta = old.get("_meta") if isinstance(old.get("_meta"), dict) else {}
    snapshot = f"{CATALOG_SOURCE}（{str(old_meta.get('updated_at', ''))[:10] or '日期不明'} 快照）"
    models = {}
    for model, entry in old_models.items():
        entry = dict(entry)
        if model not in official:
            # 上次生成时标过官方来源、这次没读到的，原值保留，来源照旧
            entry.setdefault("source", snapshot)
        models[model] = entry
    for model, (price, url) in official.items():
        entry = dict(models.get(model, {}))
        entry.update(price)
        for key in ("in", "out", "cache_read", "cache_write"):
            entry.setdefault(key, 0.0)
        entry["source"] = url
        models[model] = entry
    models = dict(sorted(models.items()))
    return {"_meta": {"source": "各厂商官方价格页 + " + CATALOG_SOURCE + "（官方页没有的模型）",
                      "updated_at": stamp, "count": len(models),
                      "official_count": len(official),
                      "official_sources": {vendor: url for vendor, url, _, _ in SOURCES}},
            "models": models}


def fmt(value):
    return "—" if value is None else f"{value:g}"


def diff(old, new, official):
    """官方读到的模型逐个和旧值比：新增 / 有变化 / 一致。"""
    old_models = old.get("models") or {}
    added, changed, same = [], [], []
    for model in sorted(official):
        before, after = old_models.get(model), new["models"][model]
        if before is None:
            added.append((model, after))
            continue
        fields = [(key, before.get(key), after.get(key)) for key in PRICE_FIELDS
                  if (key in after or key in before) and before.get(key) != after.get(key)
                  and not (key == "write1h" and before.get(key) is None
                           and after.get(key) == after.get("in", 0) * 2)]
        (changed if fields else same).append((model, fields))
    return added, changed, same


def scheduled_report(changes):
    """官方页公布的调价逐条对照采集器的 SCHEDULED_PRICE_CHANGES，没写进去的标出来。"""
    from collector.core.price_data import SCHEDULED_PRICE_CHANGES
    lines = []
    for model, key, when, value in changes:
        price_id = f"google/{model}"
        known = any(start == when and price.get(key) == value
                    for start, price in SCHEDULED_PRICE_CHANGES.get(price_id, ()))
        mark = "已写进采集器" if known else "⚠ 采集器里还没有，补到 collector/core/price_data.py 的 SCHEDULED_PRICE_CHANGES"
        lines.append(f"  {price_id}：{key} 自 {when} 起为 {fmt(value)}（{mark}）")
    return lines


def report(old, new, official, failures, out=sys.stdout):
    added, changed, same = diff(old, new, official)
    print(f"官方页读到 {len(official)} 个模型：新增 {len(added)}，价格有变化 {len(changed)}，和原值一致 {len(same)}",
          file=out)
    for vendor, reason in failures.items():
        print(f"  读取失败：{vendor}（{reason}），这家的模型保留原值", file=out)
    if changed:
        print("\n价格有变化（旧 → 新，每百万 token 美元）：", file=out)
        for model, fields in changed:
            parts = "，".join(f"{key} {fmt(a)} → {fmt(b)}" for key, a, b in fields)
            print(f"  {model}：{parts}", file=out)
    if added:
        print("\n新增模型：", file=out)
        for model, price in added:
            parts = "，".join(f"{key} {fmt(price.get(key))}" for key in PRICE_FIELDS if key in price)
            print(f"  {model}：{parts}", file=out)
    if SCHEDULED_CHANGES:
        print("\n官方页写明了日后调价（采集器到日子自动切换）：", file=out)
        for line in scheduled_report(SCHEDULED_CHANGES):
            print(line, file=out)
    kept = new["_meta"]["count"] - len(official)
    print(f"\n其余 {kept} 个模型官方页没有，保留原值，来源标为价格目录快照。", file=out)


def dump(table):
    """一行一个模型：哪个模型改了价，差异里就只有那一行。"""
    def line(value):
        return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(", ", ": "))
    rows = [f"  {line(model)}: {line(entry)}" for model, entry in table["models"].items()]
    head = f'{{"_meta": {line(table["_meta"])},'
    return "\n".join([head, '"models": {', ",\n".join(rows), "}}"]) + "\n"


def main(argv=None):
    parser = argparse.ArgumentParser(description="从各家官方价格页生成 pricing.json")
    parser.add_argument("--write", action="store_true", help="写回 pricing.json（默认只打印差异）")
    parser.add_argument("--pages", help="从这个目录读事先存好的页面，不联网")
    parser.add_argument("--save-pages", help="联网读到的页面另存到这个目录")
    args = parser.parse_args(argv)

    old = json.loads(PRICING_FILE.read_text(encoding="utf-8"))
    official, failures = collect_official(args.pages, args.save_pages)
    if not official:
        print("一家官方页都没读到，不生成。", file=sys.stderr)
        return 1
    stamp = datetime.now().astimezone().strftime("%Y-%m-%d %H:%M:%S%z")
    new = build(old, official, stamp)
    report(old, new, official, failures)
    if args.write:
        PRICING_FILE.write_text(dump(new), encoding="utf-8")
        print(f"\n已写入 {PRICING_FILE}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
