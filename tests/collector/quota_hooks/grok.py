"""Grok 额度样本的额外替换。

1. 临时 HOME 每次路径不同，CLI 的命令行和缓存指纹里都含绝对路径：两边都把 HOME 前缀换成 “~” 再记录/算指纹，
   样本里的命令和缓存指纹才固定得下来。
2. 旧脚本把 CLI 输出写进它给的临时文件再读回来，回放的 subprocess.run 只返回字节：这里把输出写进那个文件。
3. 旧脚本拿 res.geturl() 判断有没有被跳转；回放的应答没有地址，这里补上请求的地址（没跳转）。
"""

import os


def _tidy(value):
    home = os.environ.get("HOME") or ""
    if home and isinstance(value, str) and value.startswith(home):
        return "~" + value[len(home):]
    if home and isinstance(value, str):
        return value.replace(home + "/", "~/")
    return value


def patch_old(old, case):
    import subprocess
    import urllib.request

    replay_run = subprocess.run

    def run(args, *pargs, **kwargs):
        argv = [_tidy(str(part)) for part in ([args] if isinstance(args, str) else args)]
        sink = kwargs.get("stdout")
        result = replay_run(argv, *pargs, **kwargs)
        if hasattr(sink, "write") and result.stdout:
            sink.write(result.stdout if isinstance(result.stdout, bytes) else result.stdout.encode("utf-8"))
        return result

    subprocess.run = run

    replay_open = urllib.request.OpenerDirector.open

    def open_(self, fullurl, data=None, timeout=None):
        response = replay_open(self, fullurl, data, timeout)
        url = fullurl if isinstance(fullurl, str) else fullurl.full_url
        response.geturl = lambda: url
        return response

    urllib.request.OpenerDirector.open = open_

    marker = old._provider_credential_marker
    old._provider_credential_marker = lambda provider, *parts: marker(provider, *(_tidy(p) for p in parts))


def patch_new(ctx, case):
    from collector.quotas import grok

    replay_run = ctx.run

    def run(argv, **kwargs):
        return replay_run([_tidy(str(part)) for part in argv], **kwargs)

    ctx.run = run
    original = grok._cli_marker
    grok._cli_marker = lambda executable, stamp: original(_tidy(executable), _tidy(stamp))

    def undo():
        grok._cli_marker = original
    return undo
