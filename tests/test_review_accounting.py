"""审查发现的记账回归：账本写盘失败可重试、拿不到锁不写、同步快照路径穿越、历史不因日志消失而丢、
只有原始用量的日志、未知型号不乱计价、Pi 的显式 0 成本。"""
import json
import os
import tempfile
import unittest
from datetime import date, datetime
from pathlib import Path
from unittest import mock

import codex_support  # noqa: F401  先把 tests/collector 放进导入路径
from collector.core import ledger as ledger_module
from collector.core.ledger import Ledger
from collector.core.pricing import PriceBook
from collector.tools import claude, gemini, hermes, pi, workbuddy
from rewrite_support import CollectorTestCase

TODAY = date(2026, 12, 15)


class ReviewLedgerTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.path = os.path.join(self.work, "ledger.json")
        self.addCleanup(ledger_module.deactivate)

    def pending(self, tools=None):
        book = Ledger(self.path, today=TODAY).open()
        book.data = {"v": 1, "tools": tools if tools is not None else {}}
        book.dirty = True
        return book

    def test_failed_replace_keeps_dirty_and_previous_file_for_retry(self):
        old = {"v": 1, "tools": {}}
        Path(self.path).write_text(json.dumps(old))
        book = self.pending({"claude": {TODAY.isoformat(): {"in": 120}}})
        with mock.patch.object(ledger_module, "TODAY_FLUSH_INTERVAL", 0), \
                mock.patch.object(ledger_module.os, "replace", side_effect=OSError("disk full")):
            self.assertIn("disk full", book.flush())
        self.assertTrue(book.dirty)
        self.assertEqual(json.loads(Path(self.path).read_text()), old)
        self.assertEqual(list(Path(self.work).glob(".ledger-*")), [])
        with mock.patch.object(ledger_module, "TODAY_FLUSH_INTERVAL", 0):
            self.assertIsNone(book.flush())
        self.assertFalse(book.dirty)
        self.assertEqual(json.loads(Path(self.path).read_text())["tools"], {"claude": {TODAY.isoformat(): {"in": 120}}})

    def test_lock_failure_does_not_write_without_lock(self):
        book = self.pending()
        with mock.patch.object(ledger_module, "TODAY_FLUSH_INTERVAL", 0), \
                mock.patch.object(ledger_module.os, "open", side_effect=OSError("lock unavailable")), \
                mock.patch.object(Ledger, "_save") as save:
            book.flush()
            save.assert_not_called()
        self.assertTrue(book.dirty)

    def test_recovery_rejects_device_path_traversal(self):
        # 同步目录之外有一份看似合法的快照，设备名想借 ../ 指过去：账本不存在时也不能采用
        sync_dir = os.path.join(self.work, "sync")
        os.makedirs(sync_dir)
        Path(self.work, "victim.json").write_text(json.dumps(
            {"_ledger": {"v": 1, "tools": {"claude": {"2026-10-03": {"in": 5}}}}}))
        tokei = os.path.join(self.home, ".tokei")
        os.makedirs(tokei, exist_ok=True)
        Path(tokei, "config.json").write_text(json.dumps({"device_id": "../victim", "sync_dir": sync_dir}))
        book = Ledger(os.path.join(tokei, "ledger.json"), today=TODAY).open()
        self.assertEqual(book.data, {"v": 1, "tools": {}})
        # 对照：设备名合法时同样的快照会被采用，说明上面确实是因为设备名被拒绝
        Path(tokei, "config.json").write_text(json.dumps({"device_id": "mac", "sync_dir": sync_dir}))
        Path(sync_dir, "mac.json").write_text(json.dumps(
            {"_ledger": {"v": 1, "tools": {"claude": {"2026-10-03": {"in": 5}}}}}))
        self.assertEqual(Ledger(os.path.join(tokei, "ledger.json"), today=TODAY).open().data["tools"]["claude"]
                         ["2026-10-03"]["in"], 5)

    def test_flock_failure_closes_open_descriptor_and_keeps_dirty(self):
        book = self.pending()
        with mock.patch.object(ledger_module, "TODAY_FLUSH_INTERVAL", 0), \
                mock.patch("fcntl.flock", side_effect=OSError("lock failed")), \
                mock.patch.object(ledger_module.os, "close", wraps=os.close) as close, \
                mock.patch.object(Ledger, "_save") as save:
            book.flush()
            close.assert_called_once()
            save.assert_not_called()
        self.assertTrue(book.dirty)

    def test_missing_sources_still_read_historical_ledger(self):
        day = {"in": 120, "out": 20, "cr": 30, "cw": 0, "reason": 0, "cached": 30, "thoughts": 0, "cost": 0,
               "models": {}}
        for tool, scanner in (("pi", pi.scan), ("gemini", gemini.scan), ("hermes", hermes.scan),
                              ("claude", claude.scan)):
            with self.subTest(tool=tool):
                historical = dict(day, sessions=0 if tool == "hermes" else [])
                Path(self.path).write_text(json.dumps({"v": 1, "tools": {tool: {TODAY.isoformat(): historical}}}))
                book = ledger_module.activate(Ledger(self.path, today=TODAY).open())
                result = scanner(self.book, self.ranges, cache_dir=os.path.join(self.cache, tool))
                # Gemini 的账本里“输入”含缓存，展示时扣掉缓存读（规格 docs/collector-spec/gemini.md），其余原样
                shown = result["ranges"]["today"]
                self.assertEqual(shown["in"], 90 if tool == "gemini" else 120)
                self.assertEqual(shown["in"] + (shown["cached"] if tool == "gemini" else 0), 120)
                ledger_module.deactivate()


class ReviewAccountingTests(CollectorTestCase):
    def write_log(self, tool_dir, name="session.jsonl", model="unknown-fixture"):
        path = os.path.join(self.home, tool_dir, "projects", "p", name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        Path(path).write_text(json.dumps({
            "timestamp": TODAY.isoformat() + "T12:00:00+08:00", "sessionId": "fixture",
            "providerData": {"messageId": "response-1", "requestModelId": model,
                             "rawUsage": {"prompt_tokens": 100, "completion_tokens": 20, "total_tokens": 120}}}) + "\n")
        return path

    def test_raw_usage_only_is_collected_and_stale_parser_cache_is_ignored(self):
        for tool, directory, scan in (("workbuddy", ".workbuddy", workbuddy.scan),
                                      ("workbuddy_ai", ".workbuddy-ai", workbuddy.scan_ai),
                                      ("codebuddy", ".codebuddy", workbuddy.scan_codebuddy)):
            with self.subTest(tool=tool):
                path = self.write_log(directory)
                st = os.stat(path)
                # 旧解析规则留下的缓存（规则版本对不上、记录为空）：不能被当成这个文件没有用量
                os.makedirs(self.cache, exist_ok=True)
                Path(self.cache, f"{tool}.json").write_text(json.dumps({
                    "format": 1, "rules": workbuddy.RULES_VERSION - 1,
                    "files": {path: {"sig": f"{st.st_mtime}:{st.st_size}", "records": []}}}))
                result = scan(self.book, self.ranges, cache_dir=self.cache)
                self.assertEqual(sum(result["ranges"]["all"][key] for key in ("in", "out", "cr", "cw")), 120)

    def test_codebuddy_unknown_successor_is_not_repriced_as_another_model(self):
        # 价格表里还没有的后续型号：不能按别的型号计价；价格表里的已知型号则正常计价
        book = PriceBook(catalog={"models": {"openai/gpt-6.2-sol": {"in": 1.0, "out": 4.0, "cache_read": 0.1}}},
                         overrides={}, official={})
        for model, billed in (("gpt-6.4-sol", False), ("gpt-6.2-sol", True)):
            with self.subTest(model=model):
                self.write_log(".codebuddy", name=f"{model}.jsonl", model=model)
                result = workbuddy.scan_codebuddy(book, self.ranges, cache_dir=os.path.join(self.cache, model))
                today = result["ranges"]["all"]
                self.assertEqual(today["cost"] > 0, billed)
                for row in today["models"]:
                    self.assertEqual(row["cost"] > 0, billed)
                os.unlink(os.path.join(self.home, ".codebuddy", "projects", "p", f"{model}.jsonl"))

    def test_pi_explicit_zero_cost_is_authoritative(self):
        usage = {"input": 1_000_000, "output": 100_000, "cost": {"total": 0}}
        self.assertEqual(pi.usage_cost(usage, "gpt-6.1-sol", PriceBook()), 0)

    def test_pi_invalid_cost_falls_back_to_finite_estimate(self):
        book = PriceBook()
        for invalid in (-1, float("nan"), float("inf"), "broken"):
            with self.subTest(invalid=str(invalid)):
                usage = {"input": 1_000_000, "output": 100_000, "cost": {"total": invalid}}
                amount = pi.usage_cost(usage, "gpt-6.1-sol", book)
                self.assertGreater(amount, 0)
                self.assertTrue(amount == amount and amount != float("inf"))


if __name__ == "__main__":
    unittest.main()
