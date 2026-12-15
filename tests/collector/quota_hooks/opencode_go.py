"""OpenCode Go 样本的额外替换。

- chmod600：OpenCode 只认本人独占的 service.json，而 git 不保存 0600 权限，跑之前把列出的文件改成 0600。
- no_curl：假装本机没有 curl，走 urllib 那条路。
"""

import os

CURL_PATHS = ("/usr/bin/curl", "/bin/curl")


def _chmod(home, case):
    for relative in case.get("chmod600") or ():
        path = os.path.join(home, relative)
        if os.path.exists(path):
            os.chmod(path, 0o600)


def patch_old(old, case):
    _chmod(os.environ["HOME"], case)
    if case.get("no_curl"):
        original = old._first_existing_file

        def without_curl(paths):
            paths = list(paths)
            return None if tuple(paths) == CURL_PATHS else original(paths)

        old._first_existing_file = without_curl


def patch_new(ctx, case):
    _chmod(ctx.env["HOME"], case)
    if not case.get("no_curl"):
        return None
    from collector.quotas import opencode_go
    saved = opencode_go.CURL_PATHS
    opencode_go.CURL_PATHS = ()

    def restore():
        opencode_go.CURL_PATHS = saved
    return restore
