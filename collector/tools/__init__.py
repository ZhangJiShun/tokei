"""每个工具一个模块，对外只有 scan(book, ranges, cache_dir=None) → 该工具的输出字典。"""

from . import claude, codex

SCANNERS = {"claude": claude.scan, "codex": codex.scan}
