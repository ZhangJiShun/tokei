"""每个工具一个模块，对外只有 scan(book, ranges, cache_dir=None) → 该工具的输出字典。"""

from . import claude, codex, copilot, gemini, grok, kimicode, opencode, qoder, qwencode

SCANNERS = {
    "claude": claude.scan,
    "codex": codex.scan,
    "gemini": gemini.scan,
    "grok": grok.scan,
    "qoderwork": qoder.scan_work,
    "qoder": qoder.scan_ide,
    "qodercli": qoder.scan_cli,
    "qodercli_cn": qoder.scan_cli_cn,
    "opencode": opencode.scan,
    "copilot": copilot.scan,
    "kimicode": kimicode.scan,
    "qwencode": qwencode.scan,
}
