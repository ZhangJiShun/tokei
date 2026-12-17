"""Codex 官方的分页存储迁移（legacy_to_paginated_v1）会把旧会话压成 rollout-*.jsonl.zst，
采集器仍然要把这些会话的用量算进来。"""
import json, os, unittest
from codex_support import CodexTestCase
TOKEN_FIELDS = ("input_tokens", "cached_input_tokens", "output_tokens", "reasoning_output_tokens")
def _compress_with_stdlib(data):
    from compression import zstd   # Python 3.14 起自带
    return zstd.compress(data)
def _compress_with_package(data):
    import zstandard
    return zstandard.ZstdCompressor().compress(data)
def zstd_bytes(data):
    """依次试本机能用的压缩器；一个都没有就返回 None。"""
    for encode in (_compress_with_stdlib, _compress_with_package):
        try:
            return encode(data)
        except Exception:
            continue
    return None
def line(stamp, **fields):
    return json.dumps({"timestamp": stamp, **fields}, ensure_ascii=False)
def token_count_line(stamp, total, last):
    info = {"total_token_usage": dict(zip(TOKEN_FIELDS, total)), "last_token_usage": dict(zip(TOKEN_FIELDS, last))}
    return line(stamp, type="event_msg", payload={"type": "token_count", "info": info})
class CodexZstdRolloutTests(CodexTestCase):
    def test_a_rollout_compressed_by_the_official_migration_is_still_counted(self):
        meta = {"id": "zst-session", "session_id": "zst-session", "timestamp": "2024-01-08T00:00:00Z",
                "cwd": "/tmp/project", "originator": "Codex Desktop"}
        lines = [
            line("2024-01-08T00:00:00Z", ordinal=0, type="session_meta", payload=meta),
            line("2024-01-08T00:00:30Z", type="turn_context", payload={"model": "gpt-5.5", "cwd": "/tmp/project"}),
            token_count_line("2024-01-08T00:01:00Z", (120, 0, 10, 2), (120, 0, 10, 2)),
            token_count_line("2024-01-08T00:02:00Z", (300, 0, 25, 5), (180, 0, 15, 3)),
        ]
        packed = zstd_bytes(("\n".join(lines) + "\n").encode("utf-8"))
        if packed is None:
            self.skipTest("本机没有可用的 zstd 压缩器")
        target = os.path.join(self.codex_sessions(), "2024", "01", "08",
                              "rollout-2024-01-08T00-00-00-zst-session.jsonl.zst")
        os.makedirs(os.path.dirname(target))
        with open(target, "wb") as handle:
            handle.write(packed)
        counted = self.total()
        self.assertEqual([counted["in"], counted["out"], counted["sessions"]], [300, 25, 1])
# 其他测试文件（test_scan_efficiency、test_codex_zstd_regressions）还在用这几个旧名字
_zstd_compress, _record, _token_count = zstd_bytes, line, token_count_line
