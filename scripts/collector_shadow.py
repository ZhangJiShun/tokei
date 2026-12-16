#!/usr/bin/env python3
"""影子对比：在本机数据的两份副本上，让旧脚本和新采集器各做一次 App 那样的刷新，逐项比较。

和 collector_compare.py 的区别：那边只比各工具的扫描结果；这里走完整入口（`--json`），
连输出外壳、账本对账、额度周期锚点、Antigravity 逐次用量这些刷新时顺手写下的文件一起比。

    python3 scripts/collector_shadow.py            # 默认 --local-only（不联网，结果可严格比较）
    python3 scripts/collector_shadow.py --keep DIR # 留下两边的输出和写回的文件

副本放临时目录（APFS 克隆，几乎不占空间），跑完删掉；真实的 ~/.tokei 和各工具日志只读不写。
联网的额度查询不在这里比：两次请求之间额度会变，那部分用 `collector_compare.py --quotas` 的样本回放比。
已知的有意差异（见 docs/collector-spec/commands.md 第 7 节）：Codex 早期会话的项目路径新采集器读得出来，
所以 --projects 和回顾页每日项目名在有 Codex 参与的项目上会不同。
"""

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
sys.path.insert(0, HERE)
import collector_compare as cc  # noqa: E402

# 旧脚本的扫描缓存、备份不复制：两边都冷启动，备份与刷新无关
SKIP_IN_TOKEI = {"backups", "cache", "collector-cache"}
# 刷新时会写的文件：跑完逐个比较
WRITTEN_FILES = ("ledger.json", "quota_anchors.json", "antigravity_quota_usage.json")
# 输出里本来就因时间或实现不同的键
VOLATILE_KEYS = {"_meta"}


def clone_home(target):
    real = os.path.expanduser("~")
    cc.make_snapshot(target, list(cc.TOOL_CONFIG))
    tokei = os.path.join(real, ".tokei")
    dest = os.path.join(target, ".tokei")
    os.makedirs(dest, exist_ok=True)
    for name in os.listdir(tokei):
        if name in SKIP_IN_TOKEI or name.endswith(".lock"):
            continue
        source = os.path.join(tokei, name)
        if os.path.exists(os.path.join(dest, name)):
            continue
        subprocess.run(["cp", "-cRp", source, os.path.join(dest, name)], check=True)
    # App 学到的 Antigravity 会话目录存的是真实家目录下的绝对路径：不改的话新旧两边都会去读实时数据，
    # 隔几十秒跑的两次结果自然不同。改指到副本里（副本里没有的目录两边都读不到，照样公平）
    learned = os.path.join(dest, "antigravity_dirs.json")
    if os.path.isfile(learned):
        with open(learned, encoding="utf-8") as handle:
            data = json.load(handle)
        if isinstance(data, dict) and isinstance(data.get("dirs"), list):
            data["dirs"] = [os.path.join(target, os.path.relpath(d, real))
                            if isinstance(d, str) and d.startswith(real + os.sep) else d for d in data["dirs"]]
            with open(learned, "w", encoding="utf-8") as handle:
                json.dump(data, handle)


def run(command, home, out_path):
    env = dict(os.environ, HOME=home, TOKEI_CODEX_LIVE_QUOTA="0", TOKEI_AUTO_PRICING="0",
               TOKEI_NO_SCAN_MEMO="1", PYTHONDONTWRITEBYTECODE="1")
    for name in cc._DIR_ENV + ("TOKEI_CACHE_DIR",):
        env.pop(name, None)
    with open(out_path, "w", encoding="utf-8") as handle:
        done = subprocess.run(command, cwd=REPO, env=env, stdout=handle, stderr=subprocess.PIPE,
                              text=True, timeout=900)
    if done.returncode != 0:
        print(done.stderr[-2000:])
        raise SystemExit(f"运行失败：{' '.join(command)}")
    with open(out_path, encoding="utf-8") as handle:
        return json.load(handle)


def tie_order(value):
    """模型行先按成本从高到低；成本相同时旧脚本的先后取决于集合遍历顺序（每次运行都可能不同），
    两边都按模型名排好再比。"""
    if isinstance(value, dict):
        return {k: tie_order(v) for k, v in value.items()}
    if isinstance(value, list):
        items = [tie_order(v) for v in value]
        if items and all(isinstance(v, dict) and "model_id" in v for v in items):
            items.sort(key=lambda v: (-(v.get("cost") or 0), str(v["model_id"])))
        return items
    return value


def drop_volatile(value):
    """额度明细的 now 是生成时刻，两次运行隔几秒必然不同。"""
    return {k: v for k, v in value.items() if k != "now"} if isinstance(value, dict) else value


def without_codex_projects(old, new):
    """有意差异（commands.md 第 7 节第 4 条）：新采集器能读出 Codex 早期会话的工作目录，旧脚本记在 "" 下，
    所以有 Codex 参与的项目数字、排名都会变。项目页按路径对齐，去掉任一边有 Codex 的项目，其余项目逐项比；
    回顾页每天的项目名单只有名字、分不出来自哪个工具，不比（项目归属由项目页的比较把关）。"""
    if isinstance(old, list) and isinstance(new, list) and all(isinstance(p, dict) and "path" in p for p in old + new):
        codex = {p["path"] for p in old + new if "codex" in (p.get("tools") or [])}
        keep = lambda rows: {p["path"]: p for p in rows if p["path"] not in codex}
        return keep(old), keep(new)
    if isinstance(old, dict) and isinstance(new, dict) and isinstance(old.get("wrapped"), dict):
        old, new = json.loads(json.dumps(old)), json.loads(json.dumps(new))
        old["wrapped"].pop("day_projects", None)
        new.get("wrapped", {}).pop("day_projects", None)
    return old, new


def load(path):
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, ValueError):
        return None


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--online", action="store_true", help="不加 --local-only（会联网，额度值可能对不上，只看形状）")
    parser.add_argument("--keep", help="把两边的输出和写回的文件留在这个目录")
    args = parser.parse_args()
    flags = ["--json", "--no-sync-snapshot"] + ([] if args.online else ["--local-only"])
    work = tempfile.mkdtemp(prefix="tokei-shadow-")
    try:
        old_home, new_home = os.path.join(work, "old"), os.path.join(work, "new")
        clone_home(old_home)
        subprocess.run(["cp", "-cRp", old_home, new_home], check=True)
        old = run([sys.executable, os.path.join(REPO, "usage.30s.py")] + flags, old_home, os.path.join(work, "old.json"))
        new = run([sys.executable, "-m", "collector"] + flags, new_home, os.path.join(work, "new.json"))
        ok = True
        diff = cc.Diff()
        diff.compare(tie_order({k: v for k, v in old.items() if k not in VOLATILE_KEYS}),
                     tie_order({k: v for k, v in new.items() if k not in VOLATILE_KEYS}), "输出")
        print(f"== --json 输出：字段相同 {diff.exact}，浮点尾差 {diff.float_tail}，不同 {len(diff.problems)}")
        for line in diff.problems[:40]:
            print(f"    ✗ {line}")
        ok &= not diff.problems
        for name in WRITTEN_FILES:
            a, b = load(os.path.join(old_home, ".tokei", name)), load(os.path.join(new_home, ".tokei", name))
            # 新旧各用一份副本，文件签名里带着各自副本的路径，换成同一个占位再比
            a = json.loads(json.dumps(a).replace(old_home, "<HOME>"))
            b = json.loads(json.dumps(b).replace(new_home, "<HOME>"))
            file_diff = cc.Diff()
            file_diff.compare(a, b, name)
            print(f"== 写回 {name}：字段相同 {file_diff.exact}，不同 {len(file_diff.problems)}")
            for line in file_diff.problems[:20]:
                print(f"    ✗ {line}")
            ok &= not file_diff.problems
        # App 的其他入口：统计页（各时段）、项目页、额度明细；在刚刷新过的两份副本上各跑一次
        for extra in (["--dashboard", "--period", "7d"], ["--dashboard", "--period", "all"],
                      ["--projects"], ["--quota-detail"]):
            label = " ".join(extra)
            slug = label.replace(" ", "").replace("-", "")
            a = run([sys.executable, os.path.join(REPO, "usage.30s.py")] + extra, old_home, os.path.join(work, f"old-{slug}.json"))
            b = run([sys.executable, "-m", "collector"] + extra, new_home, os.path.join(work, f"new-{slug}.json"))
            a, b = without_codex_projects(a, b)
            extra_diff = cc.Diff()
            extra_diff.compare(tie_order(drop_volatile(a)), tie_order(drop_volatile(b)), label)
            print(f"== {label}：字段相同 {extra_diff.exact}，浮点尾差 {extra_diff.float_tail}，不同 {len(extra_diff.problems)}")
            for line in extra_diff.problems[:20]:
                print(f"    ✗ {line}")
            ok &= not extra_diff.problems
        if args.keep:
            os.makedirs(args.keep, exist_ok=True)
            for side, home in (("old", old_home), ("new", new_home)):
                for name in os.listdir(work):
                    if name.startswith(side) and name.endswith(".json"):
                        shutil.copy2(os.path.join(work, name), os.path.join(args.keep, name))
                for name in WRITTEN_FILES:
                    path = os.path.join(home, ".tokei", name)
                    if os.path.isfile(path):
                        shutil.copy2(path, os.path.join(args.keep, f"{side}-{name}"))
        print("\n总结论：" + ("零差异 ✓" if ok else "有差异 ✗"))
        return 0 if ok else 1
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
