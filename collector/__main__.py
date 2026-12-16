"""命令行入口：python3 tokei-collector.pyz [--tools claude,codex] [--quotas all|来源,…] [--with-days] [--cache-dir 目录]"""

import argparse
import json
import sys

from . import quotas as quota_sources
from .core.ledger import Ledger
from .core.output import collect
from .tools import SCANNERS


def _default(value):
    if isinstance(value, (set, frozenset)):
        return sorted(value)
    raise TypeError(f"not JSON serializable: {type(value).__name__}")


def _names(text, known, parser, what):
    names = [name.strip() for name in text.split(",") if name.strip()]
    unknown = [name for name in names if name not in known]
    if unknown:
        parser.error(f"不认识的{what}：{', '.join(unknown)}（可选：{', '.join(known)}）")
    return names


def main(argv=None):
    from . import shell
    code = shell.dispatch(argv)   # --json、--write-sync、价格维护、Grok Bot 导入
    if code is not None:
        return code
    parser = argparse.ArgumentParser(prog="tokei-collector", description="采集本机 AI 编程工具用量")
    parser.add_argument("--tools", default=",".join(SCANNERS),
                        help="要采集的工具，逗号分隔（默认全部：%(default)s）")
    parser.add_argument("--quotas", default="",
                        help="要联网查询的额度来源，逗号分隔，all 表示全部（默认不查）")
    parser.add_argument("--with-days", action="store_true", help="附上逐日明细")
    parser.add_argument("--cache-dir", help="增量缓存目录（默认 ~/.tokei/collector-cache）")
    # App 在主刷新之外调用的查询命令（规格见 docs/collector-spec/commands.md）
    for flag in ("dashboard", "daily-costs", "wrapped", "projects", "quota-detail"):
        parser.add_argument(f"--{flag}", action="store_true", help=f"输出 {flag} 的 JSON")
    parser.add_argument("--period", default="all", help="统计范围：all、1d、7d、30d、365d（用于 --dashboard 等）")
    parser.add_argument("--ledger-file", help="历史账本文件（默认 ~/.tokei/ledger.json）")
    parser.add_argument("--no-ledger", action="store_true", help="不读写历史账本，只看现存日志")
    args = parser.parse_args(argv)
    from .commands import cli
    for command in cli.FLAGS:
        if getattr(args, command):
            return cli.run(command, args.period, args.cache_dir)
    tools = _names(args.tools, list(SCANNERS), parser, "工具")
    known = quota_sources.available()
    quotas = known if args.quotas.strip() == "all" else _names(args.quotas, known, parser, "额度来源")
    ledger = None if args.no_ledger else Ledger(args.ledger_file)
    result = collect(SCANNERS, tools, cache_dir=args.cache_dir, with_days=args.with_days, quotas=quotas,
                     ledger=ledger, provider_days=ledger is not None)
    json.dump(result, sys.stdout, ensure_ascii=False, default=_default)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
