#!/usr/bin/env python3
"""全量测试并行跑：和 `python3 -m unittest discover -s tests` 收集到同一批测试，按模块分给多个进程。

用法:
  python3 scripts/test-parallel.py                 默认用 CPU 数个进程
  python3 scripts/test-parallel.py -j 8            指定进程数
  python3 scripts/test-parallel.py --tests-dir DIR 指定测试目录（land.sh 在待合并分支的代码上跑时用）
  python3 scripts/test-parallel.py --list          只列出模块，不跑

做法:
  - 在父进程里用 unittest 自带的 discover 收集，所以模块名、导入路径（tests 目录放进 sys.path 最前）
    和串行完全一致；每个模块一个子进程，子进程只跑该模块的测试编号。
  - 每个子进程有自己的 TMPDIR 和 TOKEI_HOME，互不干扰。
  - 按上次耗时从长到短排队，耗时记录在 ~/Library/Caches/tokei-test-parallel/timings.json（不进 git）。
  - SERIAL_MODULES 里的模块会和别人互相干扰，等并行部分跑完后一个一个单独跑。
  - 汇总 Ran 数、失败数；失败模块的报错原样打印。退出码：全过 0，有失败 1。
"""
import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CACHE_DIR = Path(os.environ.get("TOKEI_TEST_PARALLEL_CACHE") or Path.home() / "Library" / "Caches" / "tokei-test-parallel")

# 会和别的测试互相干扰、必须单独串行跑的模块 → 原因。
# 并行时遇到干扰就往这里加，并写清原因（tests/test_parallel_runner.py 会检查名单里的模块都还存在）。
SERIAL_MODULES = {}
MODULE_TIMEOUT = 900  # 单个模块最长秒数，防止某个测试卡死拖住整条流水线

CHILD = r"""
import sys, unittest
tests_dir, mod_dir, ids = sys.argv[1], sys.argv[2], sys.argv[3:]
sys.path.insert(0, tests_dir)
if mod_dir != tests_dir:  # discover 会把含测试的子目录也放进 sys.path（如 tests/collector）
    sys.path.insert(0, mod_dir)
unittest.main(module=None, argv=["unittest"] + ids, verbosity=1)
"""


def _flatten(suite):
    for item in suite:
        if isinstance(item, unittest.TestSuite):
            yield from _flatten(item)
        else:
            yield item


def collect(tests_dir):
    """返回 {模块名: [测试编号]}，收集方式与 unittest discover -s tests 相同。"""
    # discover 会把 start 目录插进 sys.path；这里一并保持，导入才与串行一致。
    suite = unittest.defaultTestLoader.discover(str(tests_dir))
    modules = {}
    for test in _flatten(suite):
        modules.setdefault(test.__class__.__module__, []).append(test.id())
    dirs = {name: str(Path(sys.modules[name].__file__).resolve().parent) for name in modules}
    return modules, dirs


def load_timings():
    try:
        return json.loads((CACHE_DIR / "timings.json").read_text())
    except (OSError, ValueError):
        return {}


def save_timings(timings):
    try:
        CACHE_DIR.mkdir(parents=True, exist_ok=True)
        (CACHE_DIR / "timings.json").write_text(json.dumps(timings, indent=1, sort_keys=True))
    except OSError:
        pass


def run_module(name, ids, tests_dir, mod_dir, scratch):
    sandbox = Path(scratch) / name
    tmp = sandbox / "tmp"
    home = sandbox / "tokei-home"
    tmp.mkdir(parents=True)
    home.mkdir(parents=True)
    env = dict(os.environ, TMPDIR=str(tmp), TOKEI_HOME=str(home), PYTHONDONTWRITEBYTECODE="1")
    started = time.monotonic()
    try:
        proc = subprocess.run(
            [sys.executable, "-c", CHILD, str(tests_dir), mod_dir, *ids],
            cwd=ROOT, env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL,
            timeout=MODULE_TIMEOUT,
        )
        code, output = proc.returncode, proc.stderr + proc.stdout
    except subprocess.TimeoutExpired as exc:
        code = 124
        partial = (exc.stderr or b"") + (exc.stdout or b"")
        if isinstance(partial, bytes):
            partial = partial.decode("utf-8", "replace")
        output = f"模块 {name} 超过 {MODULE_TIMEOUT} 秒没跑完，已强制结束（可能有测试卡住）。\n" + partial
    elapsed = time.monotonic() - started
    shutil.rmtree(sandbox, ignore_errors=True)
    return {"name": name, "code": code, "seconds": elapsed, "output": output, "count": len(ids)}


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("-j", "--jobs", type=int, default=os.cpu_count() or 4)
    parser.add_argument("--tests-dir", default=str(ROOT / "tests"))
    parser.add_argument("--list", action="store_true")
    args = parser.parse_args()

    tests_dir = Path(args.tests_dir).resolve()
    sys.path.insert(0, str(ROOT))  # 与 python3 -m unittest 一致：当前目录（仓库根）在导入路径最前
    modules, mod_dirs = collect(tests_dir)
    total = sum(len(v) for v in modules.values())
    if args.list:
        for name in sorted(modules):
            print(name, len(modules[name]), "串行" if name in SERIAL_MODULES else "")
        print(f"共 {len(modules)} 个模块、{total} 个测试")
        return 0

    unknown = sorted(set(SERIAL_MODULES) - set(modules))
    if unknown:
        print(f"警告：串行名单里的模块已不存在：{', '.join(unknown)}", file=sys.stderr)

    timings = load_timings()
    parallel = [n for n in modules if n not in SERIAL_MODULES]
    parallel.sort(key=lambda n: -timings.get(n, 1e9))  # 没记录过的当作最长，先跑
    serial = [n for n in modules if n in SERIAL_MODULES]

    print(f"==> 并行跑 {len(parallel)} 个模块（{args.jobs} 个进程），串行 {len(serial)} 个，共 {total} 个测试", flush=True)
    started = time.monotonic()
    scratch = tempfile.mkdtemp(prefix="tokei-test-parallel-")
    results = []
    try:
        with ThreadPoolExecutor(max_workers=max(1, args.jobs)) as pool:
            futures = [pool.submit(run_module, n, modules[n], tests_dir, mod_dirs[n], scratch) for n in parallel]
            results.extend(f.result() for f in futures)
        for n in serial:
            results.append(run_module(n, modules[n], tests_dir, mod_dirs[n], scratch))
    finally:
        shutil.rmtree(scratch, ignore_errors=True)

    ran = 0
    failed = []
    for r in results:
        timings[r["name"]] = round(r["seconds"], 2)
        line = next((l for l in r["output"].splitlines() if l.startswith("Ran ")), "")
        try:
            ran += int(line.split()[1])
        except (IndexError, ValueError):
            pass
        if r["code"] != 0:
            failed.append(r)
    save_timings({k: v for k, v in timings.items() if k in modules})

    for r in failed:
        print(f"\n{'=' * 70}\n失败模块：{r['name']}（退出码 {r['code']}）\n{'=' * 70}")
        print(r["output"].rstrip())
    elapsed = time.monotonic() - started
    slowest = sorted(results, key=lambda r: -r["seconds"])[:3]
    print("\n最慢的模块：" + "、".join(f"{r['name']} {r['seconds']:.0f}s" for r in slowest))
    print(f"Ran {ran} tests in {elapsed:.1f}s（预期 {total}）")
    if ran != total:
        print(f"错误：实际跑的数量 {ran} 与收集到的 {total} 不一致", file=sys.stderr)
    if failed or ran != total:
        print(f"FAILED（{len(failed)} 个模块失败）")
        return 1
    print("OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
