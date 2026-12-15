"""命令行入口：python3 tokei-collector.pyz [--tools claude,codex] [--with-days] [--cache-dir 目录]"""

import argparse
import json
import sys

from .core.output import collect
from .tools import SCANNERS


def _default(value):
    if isinstance(value, (set, frozenset)):
        return sorted(value)
    raise TypeError(f"not JSON serializable: {type(value).__name__}")


def main(argv=None):
    parser = argparse.ArgumentParser(prog="tokei-collector", description="采集本机 AI 编程工具用量")
    parser.add_argument("--tools", default=",".join(SCANNERS),
                        help="要采集的工具，逗号分隔（默认全部：%(default)s）")
    parser.add_argument("--with-days", action="store_true", help="附上逐日明细")
    parser.add_argument("--cache-dir", help="增量缓存目录（默认 ~/.tokei/collector-cache）")
    args = parser.parse_args(argv)
    tools = [name.strip() for name in args.tools.split(",") if name.strip()]
    unknown = [name for name in tools if name not in SCANNERS]
    if unknown:
        parser.error(f"不认识的工具：{', '.join(unknown)}（可选：{', '.join(SCANNERS)}）")
    result = collect(SCANNERS, tools, cache_dir=args.cache_dir, with_days=args.with_days)
    json.dump(result, sys.stdout, ensure_ascii=False, default=_default)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
