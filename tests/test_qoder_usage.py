"""Qoder CLI 采集（新采集器 collector.tools.qoder）：精确 token、跨文件去重、国内版独立、账本结构迁移、流式回复与镜像排除。"""

import json
import os
import sys
import unittest
from datetime import date

_HERE = os.path.dirname(os.path.abspath(__file__))
for _path in (os.path.join(_HERE, "collector"), os.path.dirname(_HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)

from collector.core import ledger  # noqa: E402
from collector.core.cache import ToolCache  # noqa: E402
from collector.tools import qoder  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402

NOW = "2026-12-15T09:00:00+08:00"


class QoderUsageTests(CollectorTestCase):
    def write_jsonl(self, path, rows):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as handle:
            handle.write("\n".join(json.dumps(row, ensure_ascii=False) for row in rows) + "\n")

    def assistant(self, timestamp, message_id, request_id, *, model="ultimate", input_tokens=0, output_tokens=0,
                  cache_read=0, cache_write=0, credits=0.0):
        return {"type": "assistant", "timestamp": timestamp,
                "message": {"id": message_id, "model": model, "content": [{"type": "text", "text": "response"}],
                            "usage": {"request_id": request_id, "input_tokens": input_tokens,
                                      "output_tokens": output_tokens, "cache_read_input_tokens": cache_read,
                                      "cache_creation_input_tokens": cache_write, "credits": credits}}}

    def scan_cli(self, root, tool="qodercli"):
        os.environ["TOKEI_QODERCLI_DIR"] = str(root)
        return qoder.scan_cli(self.book, self.ranges, cache_dir=self.cache, tool=tool)

    def cached_paths(self, tool):
        return list(ToolCache(tool, qoder.RULES_VERSION, self.cache, valid_entry=qoder.valid_cli_entry).load().files)

    def test_qodercli_exact_tokens_are_normalized_and_deduped_across_files(self):
        root = self.path("projects")
        first = self.assistant(NOW, "message-shared", "request-1", input_tokens=100, output_tokens=20,
                               cache_read=30, cache_write=10, credits=1.5)
        second = self.assistant(NOW, "message-shared", "request-2", input_tokens=50, output_tokens=8, cache_read=20,
                                credits=0.4)
        zero_token = self.assistant(NOW, "message-zero", "request-zero", credits=2.5)
        child = self.assistant(NOW, "message-child", "request-child", input_tokens=40, output_tokens=7,
                               cache_read=10, cache_write=5, credits=0.8)
        self.write_jsonl(os.path.join(root, "project", "session.jsonl"),
                         [{"type": "runtime-config", "model": "auto"}, first, second, zero_token])
        self.write_jsonl(os.path.join(root, "project", "session", "subagents", "child.jsonl"), [first, child])
        usage = self.scan_cli(root)["ranges"]["all"]
        self.assertEqual((usage["in"], usage["cr"], usage["cw"], usage["out"]), (115, 60, 15, 35))
        self.assertEqual((usage["calls"], usage["usage_calls"]), (4, 3))
        self.assertTrue(usage["usage_available"])
        self.assertAlmostEqual(usage["credits"], 5.2)
        self.assertEqual(len(self.cached_paths("qodercli")), 2)

    def test_qoder_cn_reads_its_own_directory_and_cache_key(self):
        """国内版 ~/.qoder-cn 单独成键 qodercli_cn：目录、缓存、账本都不和国际版串。"""
        intl = self.path("intl", "projects")
        cn = self.path("cn", "projects")
        self.write_jsonl(os.path.join(intl, "project", "session.jsonl"),
                         [self.assistant(NOW, "m-intl", "r-intl", input_tokens=100, output_tokens=5)])
        # 国内版内置路由不落 token（usage 全 0），只有 Credits
        self.write_jsonl(os.path.join(cn, "project", "session.jsonl"), [
            self.assistant(NOW, "m-cn-1", "r-cn-1", model="qfmodel", credits=2.0),
            self.assistant(NOW, "m-cn-2", "r-cn-2", model="qfmodel", credits=1.5)])
        os.environ["TOKEI_QODERCLI_DIR"] = intl
        os.environ["TOKEI_QODERCLI_CN_DIR"] = cn
        self.addCleanup(ledger.deactivate)
        ledger_path = os.path.join(self.work, "ledger.json")
        book = ledger.Ledger(ledger_path, today=date(2026, 12, 15)).open()
        ledger.activate(book)
        intl_result = qoder.scan_cli(self.book, self.ranges, cache_dir=self.cache)
        cn_result = qoder.scan_cli_cn(self.book, self.ranges, cache_dir=self.cache)
        ledger.deactivate()
        self.assertIsNone(book.flush())

        intl_usage, cn_usage = intl_result["ranges"]["all"], cn_result["ranges"]["all"]
        self.assertEqual((intl_usage["calls"], intl_usage["in"]), (1, 100))
        self.assertEqual(cn_usage["calls"], 2)
        self.assertEqual(cn_usage["in"] + cn_usage["out"], 0)
        self.assertFalse(cn_usage["usage_available"])
        self.assertAlmostEqual(cn_usage["credits"], 3.5)
        self.assertEqual(cn_result["model"], "qfmodel")
        with open(ledger_path, encoding="utf-8") as handle:
            self.assertEqual({"qodercli", "qodercli_cn"}, set(json.load(handle)["tools"]))
        self.assertTrue(all(intl in path for path in self.cached_paths("qodercli")))
        self.assertTrue(all(cn in path for path in self.cached_paths("qodercli_cn")))

    def prepared_ledger(self, stored, tools):
        path = os.path.join(self.work, "ledger.json")
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(stored, handle)
        book = ledger.Ledger(path, today=date(2026, 12, 15)).open()
        for tool in tools:
            book.prepare_qodercli(tool)
        self.assertIsNone(book.flush())
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)

    def test_qoder_cn_ledger_schema_is_independent(self):
        """国内版清账本只清自己，国际版已有的账本和 schema 不受影响。"""
        saved = self.prepared_ledger(
            {"v": 1, "qodercli_schema": ledger.QODERCLI_SCHEMA,
             "tools": {"qodercli": {"2026-01-01": {"calls": 3}},
                       "qodercli_cn": {"2026-01-01": {"calls": 9, "est": 999}}}},
            ["qodercli", "qodercli_cn"])
        self.assertEqual(saved["tools"]["qodercli"], {"2026-01-01": {"calls": 3}})
        self.assertEqual(saved["tools"]["qodercli_cn"], {})
        self.assertEqual(saved["qodercli_cn_schema"], ledger.QODERCLI_SCHEMA)

    def test_legacy_qodercli_ledger_is_cleared_before_exact_usage(self):
        saved = self.prepared_ledger({"v": 1, "tools": {"qodercli": {"2026-01-01": {"calls": 9, "est": 999}}}},
                                     ["qodercli"])
        self.assertEqual(saved["tools"]["qodercli"], {})
        self.assertEqual(saved["qodercli_schema"], ledger.QODERCLI_SCHEMA)

    def test_streaming_response_is_not_double_counted_when_request_id_arrives(self):
        root = self.path("projects")
        partial = {"type": "assistant", "timestamp": NOW, "message": {"id": "message-1", "model": "ultimate", "content": []}}
        final = self.assistant(NOW, "message-1", "request-1", input_tokens=10, output_tokens=2)
        self.write_jsonl(os.path.join(root, "project", "session.jsonl"), [partial, final])
        usage = self.scan_cli(root)["ranges"]["all"]
        self.assertEqual(usage["calls"], 1)
        self.assertEqual(usage["in"] + usage["out"], 12)

    def test_duplicate_request_keeps_richer_metadata(self):
        root = self.path("projects")
        rich = self.assistant(NOW, "message-1", "request-1", input_tokens=10, output_tokens=2, credits=3.5)
        rich["message"]["content"] = [{"type": "tool_use", "id": "tool-1", "input": {}}]
        sparse = self.assistant(NOW, "message-1", "request-1", input_tokens=10, output_tokens=2)
        self.write_jsonl(os.path.join(root, "project", "session.jsonl"), [rich])
        self.write_jsonl(os.path.join(root, "project", "session", "subagents", "child.jsonl"), [sparse])
        usage = self.scan_cli(root)["ranges"]["all"]
        self.assertEqual(usage["calls"], 1)
        self.assertEqual(usage["tools"], 1)
        self.assertEqual(usage["credits"], 3.5)

    def test_qodercli_excludes_legacy_desktop_transcript_mirrors(self):
        root = self.path("projects")
        self.write_jsonl(os.path.join(root, "project", "session.jsonl"),
                         [self.assistant(NOW, "cli-message", "cli-request", input_tokens=10, output_tokens=2)])
        self.write_jsonl(os.path.join(root, "project", "transcript", "desktop-mirror.jsonl"),
                         [self.assistant(NOW, "desktop-message", "desktop-request", input_tokens=900,
                                         output_tokens=100)])
        usage = self.scan_cli(root)["ranges"]["all"]
        self.assertEqual((usage["in"], usage["out"], usage["calls"]), (10, 2, 1))
        self.assertFalse(any(f"{os.sep}transcript{os.sep}" in path for path in self.cached_paths("qodercli")))


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
