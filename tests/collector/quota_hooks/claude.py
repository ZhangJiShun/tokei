"""Claude 额度样本：本机没装第三方 zstandard 模块，两边的解压都换成标准库 compression.zstd，
这样能测到“翻 Chromium 缓存”这条路的解析和增量扫描逻辑。"""


def _stdlib_decompress(data):
    try:
        from compression import zstd
        return zstd.ZstdDecompressor().decompress(data)
    except Exception:
        return None


def patch_old(old, case):
    old._zstd_decompress = _stdlib_decompress


def patch_new(ctx, case):
    from collector.quotas import claude
    original = claude.decompress
    claude.decompress = _stdlib_decompress

    def undo():
        claude.decompress = original
    return undo
