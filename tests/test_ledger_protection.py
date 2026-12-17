"""账本保护：坏账本不覆盖、不凭同步快照自愈；写盘前校验；恢复代数与未完成的恢复。"""
import json
import os
import tempfile
import unittest
from datetime import date, datetime
from pathlib import Path
from unittest import mock

from codex_support import ClaudeTestCase, claude_assistant, claude_user, read_json, write_json
from collector.core import ledger as ledger_module
from collector.core import output
from collector.core.ledger import Ledger, LedgerReadError
from collector.tools import claude

TODAY = date(2026, 12, 15)


class LedgerProtectionTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.path = Path(self.tmp.name, "ledger.json")
        self.addCleanup(ledger_module.deactivate)

    def open(self):
        return Ledger(str(self.path), today=TODAY).open()

    def test_invalid_history_never_falls_back_or_overwrites(self):
        for raw in ('{', '{"v":2,"tools":{}}', '{"v":1,"tools":[]}', '{"v":1,"tools":{},"tools":{}}',
                    '{"v":1,"tools":{},"qodercli_schema":"broken"}',
                    '{"v":1,"tools":{"codex":{"2026-10-03":{"hours":["broken"]}}}}',
                    '{"v":1,"tools":{"claude":[]}}',
                    '{"v":1,"tools":{"claude":{"bad-date":{}}}}',
                    '{"v":1,"tools":{"claude":{"2026-10-03":{"in":-1}}}}',
                    '{"v":1,"tools":{"claude":{"2026-10-03":{"cost":NaN}}}}'):
            with self.subTest(raw=raw):
                self.path.write_text(raw)
                with mock.patch.object(Ledger, "_own_snapshot_ledger") as adopt:
                    book = self.open()
                    adopt.assert_not_called()    # 账本坏了绝不去同步快照里“自愈”
                self.assertTrue(book.readonly)
                self.assertIn("LedgerReadError", book.load_error)
                self.assertEqual(book.data, {"v": ledger_module.VERSION, "tools": {}})
                self.assertEqual(self.path.read_text(), raw)
                with self.assertRaises((LedgerReadError, ValueError)):
                    ledger_module.parse(raw)

    def test_per_project_buckets_load_and_bad_buckets_are_rejected(self):
        # OpenCode、Hermes、Devin、Grok 按项目分桶：projects 是 {项目: {...}}，不是列表
        bucket = {"/p": {"tokens": 3, "cost": 0.5, "models": {"m": 3}, "sessions": ["s1", "s2"]}}
        good = {"v": 1, "tools": {"opencode": {"2026-10-03": {"projects": bucket}}}}
        bad_sessions = {"v": 1, "tools": {"opencode": {"2026-10-03": {"projects": {"/p": {"sessions": [1]}}}}}}
        bad_models = {"v": 1, "tools": {"opencode": {"2026-10-03": {"projects": {"/p": {"models": {"m": -1}}}}}}}
        for label, data, should_load in (("good", good, True), ("bad-sessions", bad_sessions, False),
                                         ("bad-models", bad_models, False)):
            with self.subTest(label):
                self.path.write_text(json.dumps(data))
                book = self.open()
                self.assertEqual(book.readonly, not should_load)
                if should_load:
                    self.assertIsNone(book.load_error)
                    self.assertEqual(book.data, data)
                else:
                    self.assertEqual(self.path.read_text(), json.dumps(data))

    def test_collection_degrades_instead_of_failing_when_history_invalid(self):
        # 账本读不出来：采集器不整体退出，只读日志输出，带 errors.ledger，且不写账本。
        self.path.write_bytes(b'{"v":1,"tools":{"claude":{"2026-')
        before = self.path.read_bytes()
        with tempfile.TemporaryDirectory() as home:
            log = os.path.join(home, "proj", "s.jsonl")
            os.makedirs(os.path.dirname(log))
            now = datetime(2026, 12, 15, 10, 0).astimezone()
            Path(log).write_text("\n".join([claude_user("u0", now), claude_assistant("m0", now, inp=7, out=1)]) + "\n")
            cache = os.path.join(home, "cache")
            book = Ledger(str(self.path), today=TODAY)
            with mock.patch.object(claude, "log_root", return_value=home), \
                    mock.patch.object(Ledger, "_save") as save:
                result = output.collect({"claude": claude.scan}, ["claude"], cache_dir=cache, with_days=True,
                                        now=now, ledger=book)
                self.assertIn("ledger", result["errors"])
                self.assertEqual(result["claude"]["ranges"]["all"]["in"], 7)
                self.assertTrue(book.readonly)
                book.mark_dirty()
                book.flush()
                save.assert_not_called()
        self.assertEqual(self.path.read_bytes(), before)
        self.assertEqual(sorted(p.name for p in self.path.parent.iterdir() if p.name.startswith("ledger.json.bak")), [])

    def test_concurrent_invalid_file_keeps_dirty_memory_and_bytes(self):
        book = self.open()
        book.data = {"v": 1, "tools": {}}
        self.path.write_text("{")
        book.dirty = book.urgent = True
        error = book.flush()
        self.assertIn("LedgerReadError", error)
        self.assertTrue(book.dirty)
        self.assertEqual(self.path.read_text(), "{")

    def test_restore_generation_does_not_resurrect_old_scan(self):
        restored = {"v": 1, "tools": {}, "_restore_generation": "new"}
        self.path.write_text(json.dumps(restored))
        book = self.open()
        book.data = {"v": 1, "tools": {"claude": {"2026-10-03": {"in": 99}}}}   # 恢复前的旧内存
        book.dirty = book.urgent = True
        self.assertIsNone(book.flush())
        self.assertEqual(json.loads(self.path.read_text()), restored)
        self.assertFalse(book.dirty)

    def test_unfinished_restore_blocks_collection(self):
        self.path.write_text('{"v":1,"tools":{}}')
        Path(self.tmp.name, "restore-pending.json").write_text("{}")
        book = self.open()
        self.assertTrue(book.readonly)
        self.assertIn("restore unfinished", book.load_error)

    def test_durable_write_rejects_nonfinite_input(self):
        book = self.open()
        book.data = {"v": 1, "tools": {}}
        book.dirty = book.urgent = True
        with mock.patch.object(ledger_module.os, "fsync", wraps=os.fsync) as sync:
            self.assertIsNone(book.flush())
            sync.assert_called_once()
        book.data = {"v": 1, "tools": {"claude": {"2026-10-03": {"in": float("inf")}}}}
        book.dirty = book.urgent = True
        self.assertIn("账本写入失败", book.flush())
        self.assertEqual(json.loads(self.path.read_text()), {"v": 1, "tools": {}})


class RestoreRebuildsDerivedResultsTests(ClaudeTestCase):
    def test_restore_does_not_reuse_a_stored_scan_result_from_before_the_restore(self):
        # 旧版测的是“恢复后持久化的扫描缓存要重建、旧值不能留下”；新采集器里逐文件缓存只存日志解析结果，
        # 不含账本状态，会受恢复影响的是整工具结果复用文件：恢复代数变了，旧结果不能再被取用
        os.environ.pop("TOKEI_NO_SCAN_MEMO", None)
        self.write("p/s.jsonl", [claude_user("u0", self.now), claude_assistant("m0", self.now, inp=100, out=0)])
        book = self.use_ledger()
        for _ in range(3):
            self.scan_all()
            book.flush()
        memo_file = os.path.join(self.cache, "memo", "claude.ledger.json")
        stored = read_json(memo_file)
        stored["result"]["ranges"]["all"]["in"] = 1000   # 毒化：如果被取用就会读到 1000
        write_json(memo_file, stored)
        restored = read_json(self.ledger_path)
        restored["_restore_generation"] = "confirmed-restore"
        write_json(self.ledger_path, restored)
        self.use_ledger(reload=True)
        self.assertEqual(self.scan_all()["ranges"]["all"]["in"], 100)
        self.ledger.flush()
        self.assertEqual(read_json(self.ledger_path)["tools"]["claude"]["2026-12-15"]["in"], 100)


if __name__ == "__main__":
    unittest.main()
