#!/usr/bin/env python3
"""上游动态：看上游 cclank/tokei 自上次以来改了什么，供每周一的「上游动态报告」使用。

只读上游，不合并：上游代码拉到独立的缓存目录（不在本仓库里加 upstream 远程，免得误合并）。
报告放在 ~/.tokei/upstream-watch/，App 设置「数据与维护」里的「上游动态」读的就是这里的 latest.md
（只有这个文件存在时那一行才出现，所以朋友的 App 不会显示）。

用法：
  python3 scripts/upstream_watch.py collect            拉取上游，打印上次看过之后的新提交、改动文件和发布说明；
                                                       没有新提交时只打印一行 NO_NEW_COMMITS，并记下今天查过
  python3 scripts/upstream_watch.py collect --since A --until B   看指定区间（试写样例用，不改记录）
  python3 scripts/upstream_watch.py cache-path         上游缓存仓库的位置（要看具体改动时 git -C <它> show <提交>）
  python3 scripts/upstream_watch.py finish --report 报告.md --tip <提交号>
                                                       报告存档为 reports/<日期>.md、更新 latest.md，并记下看到哪了
"""
import argparse
import datetime
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

UPSTREAM_URL = "https://github.com/cclank/tokei.git"
UPSTREAM_SLUG = "cclank/tokei"
# 和上游脱钩时停在的提交（v1.0.60）；第一次运行从这里往后看。
FREEZE = "efce938073467f3fec10393ed31e7327fd25ae12"
CACHE = Path(os.environ.get("TOKEI_UPSTREAM_CACHE",
                            Path.home() / "Library" / "Caches" / "tokei-upstream-watch" / "cclank-tokei"))
WATCH_DIR = Path(os.environ.get("TOKEI_UPSTREAM_WATCH_DIR", Path.home() / ".tokei" / "upstream-watch"))
STATE = WATCH_DIR / "state.json"


def git(*args, check=True):
    return subprocess.run(["git", "-C", str(CACHE), *args], check=check,
                          capture_output=True, text=True).stdout


def sync_cache():
    if not (CACHE / ".git").is_dir():
        CACHE.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(["git", "clone", "-q", UPSTREAM_URL, str(CACHE)], check=True)
    git("fetch", "-q", "--tags", "--force", "origin")
    return git("rev-parse", "origin/HEAD").strip()


def read_state():
    try:
        state = json.loads(STATE.read_text())
        return state if isinstance(state, dict) else {}
    except (OSError, ValueError):
        return {}


def last_seen():
    return read_state().get("last_seen") or FREEZE


def write_state(**updates):
    """更新 state.json；checked_at 是最近一次检查的日期（设置里据此显示「无新提交」）。"""
    WATCH_DIR.mkdir(parents=True, exist_ok=True)
    state = read_state()
    state.update(updates)
    STATE.write_text(json.dumps(state, ensure_ascii=False) + "\n")


def releases_between(since_date, until_date):
    out = subprocess.run(["gh", "api", f"repos/{UPSTREAM_SLUG}/releases?per_page=30"],
                         capture_output=True, text=True)
    if out.returncode != 0:
        return None
    result = []
    for rel in json.loads(out.stdout):
        published = (rel.get("published_at") or "")[:19]
        if since_date < published <= until_date:
            result.append(rel)
    return sorted(result, key=lambda r: r.get("published_at") or "")


def collect(since, until, record=False):
    tip = sync_cache()
    until_sha = git("rev-parse", until or tip).strip()
    since_sha = git("rev-parse", since).strip()
    shas = git("rev-list", "--reverse", f"{since_sha}..{until_sha}").split()
    if not shas:
        if record:
            write_state(last_seen=since_sha, checked_at=datetime.date.today().isoformat())
        print("NO_NEW_COMMITS")
        print(f"TIP {until_sha}")
        return 0

    fmt = "%cI"
    since_date = git("log", "-1", f"--format={fmt}", since_sha).strip()[:19]
    until_date = git("log", "-1", f"--format={fmt}", until_sha).strip()[:19]
    print(f"# 上游新动态：{len(shas)} 个提交（{since_date[:10]} 之后，到 {until_date[:10]}）")
    print(f"TIP {until_sha}")
    print(f"缓存仓库：{CACHE}（看具体改动：git -C {CACHE} show <提交号>）\n")

    rels = releases_between(since_date, until_date)
    print("## 发布说明")
    if rels is None:
        print("（gh 读不到发布页，只看提交）\n")
    elif not rels:
        print("（这段时间没有发布新版本）\n")
    for rel in rels or []:
        print(f"### {rel.get('tag_name')}（{(rel.get('published_at') or '')[:10]}）")
        print((rel.get("body") or "（无说明）").strip() + "\n")

    print("## 提交")
    for sha in shas:
        meta = git("log", "-1", "--format=%h%x00%cI%x00%an%x00%s%x00%b", sha).split("\x00")
        short, date, author, subject, body = (meta + [""] * 5)[:5]
        parents = git("rev-list", "--parents", "-n", "1", sha).split()
        merge = len(parents) > 2
        print(f"### {short} {date[:10]} {author}{' （合并）' if merge else ''}")
        print(subject)
        if body.strip():
            print(body.strip())
        if not merge:
            stat = git("show", "--numstat", "--format=", sha).strip()
            if stat:
                print("改动文件（增 删 路径）：")
                for line in stat.splitlines():
                    print("  " + line)
        print()
    return 0


def finish(report, tip):
    WATCH_DIR.mkdir(parents=True, exist_ok=True)
    reports = WATCH_DIR / "reports"
    reports.mkdir(exist_ok=True)
    day = datetime.date.today().isoformat()
    dated = reports / f"{day}.md"
    shutil.copyfile(report, dated)
    shutil.copyfile(report, WATCH_DIR / "latest.md")
    write_state(last_seen=tip, reported_at=day, checked_at=day)
    print(f"报告已存：{dated}；latest.md 已更新；下次从 {tip[:10]} 往后看")
    return 0


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("collect")
    c.add_argument("--since")
    c.add_argument("--until")
    sub.add_parser("cache-path")
    f = sub.add_parser("finish")
    f.add_argument("--report", required=True)
    f.add_argument("--tip", required=True)
    args = ap.parse_args()
    if args.cmd == "collect":
        # 只有按记录往后看（每周例行检查）才记下「今天查过」；指定区间试写样例时不改记录。
        return collect(args.since or last_seen(), args.until, record=not (args.since or args.until))
    if args.cmd == "cache-path":
        print(CACHE)
        return 0
    return finish(args.report, args.tip)


if __name__ == "__main__":
    sys.exit(main())
