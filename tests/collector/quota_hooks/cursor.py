"""Cursor / Grok Bot 额度样本的额外替换（两个来源在同一轮里一起跑，共用这一份）。

1. 旧脚本里两者由 scan_provider_quotas 的 cursor_bundle 一起跑：这里把其他供应商关掉、Grok 订阅额度换成空，
   再挂三个无参入口给 case.json 的 call.old 用——
   tokei_cursor_bundle（两个结果 + 出错信息 + Cursor 查询前后的账号身份）、tokei_cursor、tokei_grok_bot
   （后两者在旧脚本记了出错时按同样的类型名和信息抛出，与新采集器单独查询时的表现对齐）。
2. 启动原生助手：旧脚本的 Popen 由回放框架换成“记一笔、按找不到程序失败”；新采集器把 grok_bot_helper._spawn
   换成同样的东西，两边都不会真的启动助手。命令行里的临时 HOME、进程号、随机文件名换成固定写法再记。
"""

import os
import re


def _tidy(value):
    text = str(value)
    home = os.environ.get("HOME") or ""
    if home:
        text = text.replace(home, "~")
    text = re.sub(r"\.grok-bot-consent-[^/\s\"]+", ".grok-bot-consent-*", text)
    return re.sub(r"grok_bot_helper\.json\.\d+\.tmp", "grok_bot_helper.json.PID.tmp", text)


def _recordings(ctx):
    for cell in type(ctx).run.__closure__ or ():
        if hasattr(cell.cell_contents, "command_log"):
            return cell.cell_contents
    raise RuntimeError("找不到回放记录")


def patch_new(ctx, case):
    from collector.quotas import grok_bot_helper

    recordings = _recordings(ctx)
    original = grok_bot_helper._spawn

    def spawn(argv, env):
        argv = [_tidy(part) for part in argv]
        recordings.command_log.append({"argv": argv, "input": None, "popen": True})
        raise FileNotFoundError(2, "No such file or directory", argv[0])

    grok_bot_helper._spawn = spawn

    def undo():
        grok_bot_helper._spawn = original

    return undo
