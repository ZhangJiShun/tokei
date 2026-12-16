"""官方 Codex 分页存储迁移（legacy_to_paginated_v1）会把旧 rollout 压缩为
rollout-*.jsonl.zst；采集器必须仍然统计这些会话的用量。"""
import json
import os
import unittest

from codex_support import CodexTestCase


def _zstd_compress(data):
    try:
        from compression import zstd  # Python 3.14+
        return zstd.compress(data)
    except Exception:
        pass
    try:
        import zstandard
        return zstandard.ZstdCompressor().compress(data)
    except Exception:
        return None


def _record(ts, **fields):
    record = {"timestamp": ts}
    record.update(fields)
    return json.dumps(record, ensure_ascii=False)


def _token_count(ts, total, last):
    keys = ("input_tokens", "cached_input_tokens", "output_tokens", "reasoning_output_tokens")
    return _record(ts, type="event_msg", payload={
        "type": "token_count",
        "info": {"total_token_usage": dict(zip(keys, total)), "last_token_usage": dict(zip(keys, last))},
    })


class CodexZstdRolloutTests(CodexTestCase):
    def test_scan_counts_officially_compacted_rollout(self):
        payload = "\n".join([
            _record("2024-01-08T00:00:00Z", ordinal=0, type="session_meta",
                    payload={"id": "zst-session", "session_id": "zst-session",
                             "timestamp": "2024-01-08T00:00:00Z", "cwd": "/tmp/project",
                             "originator": "Codex Desktop"}),
            _record("2024-01-08T00:00:30Z", type="turn_context", payload={"model": "gpt-5.5", "cwd": "/tmp/project"}),
            _token_count("2024-01-08T00:01:00Z", (120, 0, 10, 2), (120, 0, 10, 2)),
            _token_count("2024-01-08T00:02:00Z", (300, 0, 25, 5), (180, 0, 15, 3)),
        ]) + "\n"
        compressed = _zstd_compress(payload.encode("utf-8"))
        if compressed is None:
            self.skipTest("no zstd encoder available")
        path = os.path.join(self.codex_sessions(), "2024", "01", "08", "rollout-2024-01-08T00-00-00-zst-session.jsonl.zst")
        os.makedirs(os.path.dirname(path))
        with open(path, "wb") as handle:
            handle.write(compressed)
        usage = self.total()
        self.assertEqual((usage["in"], usage["out"], usage["sessions"]), (300, 25, 1))


if __name__ == "__main__":
    unittest.main()
