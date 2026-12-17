"""Review regressions; collector import uses the existing isolated test HOME."""
import json
import contextlib
import tempfile
import unittest
from datetime import date
from pathlib import Path
from unittest import mock

from test_codex_limits import USAGE


class ReviewLedgerTests(unittest.TestCase):
    def test_failed_replace_keeps_dirty_and_previous_file_for_retry(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "ledger.json"
            old = {"v": 1, "tools": {}}
            path.write_text(json.dumps(old))
            memo = {"v": 1, "tools": {"claude": {date.today().isoformat(): {"in": 120}}}}
            with mock.patch.object(USAGE, "_LEDGER_FILE", str(path)), \
                 mock.patch.object(USAGE, "_LEDGER_TODAY_FLUSH_INTERVAL", 0), \
                 mock.patch.dict(USAGE._LEDGER_CACHE, data=memo, dirty=True, urgent=False, readonly=False), \
                 mock.patch.object(USAGE.os, "replace", side_effect=OSError("disk full")):
                USAGE.ledger_flush()
                self.assertTrue(USAGE._LEDGER_CACHE["dirty"])
                self.assertEqual(json.loads(path.read_text()), old)
                self.assertEqual(list(Path(directory).glob(".ledger-*")), [])
            with mock.patch.object(USAGE, "_LEDGER_FILE", str(path)), \
                 mock.patch.object(USAGE, "_LEDGER_TODAY_FLUSH_INTERVAL", 0), \
                 mock.patch.dict(USAGE._LEDGER_CACHE, data=memo, dirty=True, urgent=False, readonly=False):
                USAGE.ledger_flush()
                self.assertFalse(USAGE._LEDGER_CACHE["dirty"])
                self.assertEqual(json.loads(path.read_text())["tools"], memo["tools"])

    def test_lock_failure_does_not_write_without_lock(self):
        with mock.patch.object(USAGE, "_LEDGER_TODAY_FLUSH_INTERVAL", 0), \
             mock.patch.dict(USAGE._LEDGER_CACHE, data={"v": 1, "tools": {}}, dirty=True, urgent=False, readonly=False), \
             mock.patch.object(USAGE.os, "open", side_effect=OSError("lock unavailable")), \
             mock.patch.object(USAGE, "_save_ledger") as save:
            USAGE.ledger_flush()
            save.assert_not_called()
            self.assertTrue(USAGE._LEDGER_CACHE["dirty"])

    def test_recovery_rejects_device_path_traversal(self):
        with mock.patch.object(USAGE, "_load_tokei_config", return_value={
                "device_id": "../victim", "sync_dir": "/synthetic/sync"}), \
             mock.patch("builtins.open", side_effect=FileNotFoundError) as opened:
            self.assertEqual(USAGE._load_ledger_from_disk(), {"v": 1, "tools": {}})
            self.assertEqual(opened.call_count, 1, "Only the explicit ledger file may be opened")

    def test_flock_failure_closes_open_descriptor_and_keeps_dirty(self):
        with tempfile.TemporaryDirectory() as directory, \
             mock.patch.object(USAGE, "_LEDGER_FILE", str(Path(directory) / "ledger.json")), \
             mock.patch.object(USAGE, "_LEDGER_TODAY_FLUSH_INTERVAL", 0), \
             mock.patch.dict(USAGE._LEDGER_CACHE, data={"v": 1, "tools": {}}, dirty=True, urgent=False, readonly=False), \
             mock.patch("fcntl.flock", side_effect=OSError("lock failed")), \
             mock.patch.object(USAGE.os, "close", wraps=USAGE.os.close) as close, \
             mock.patch.object(USAGE, "_save_ledger") as save:
            USAGE.ledger_flush()
            close.assert_called_once()
            save.assert_not_called()
            self.assertTrue(USAGE._LEDGER_CACHE["dirty"])

    def test_missing_sources_still_read_historical_ledger(self):
        day = {"in": 120, "out": 20, "cr": 30, "cw": 0, "reason": 0,
               "cached": 30, "thoughts": 0, "cost": 0, "models": {}}
        for tool, discovery, scanner in (
            ("pi", "_pi_session_dirs", USAGE.scan_pi),
            ("gemini", "_gemini_session_files", USAGE.scan_gemini),
            ("hermes", "_hermes_db_paths", USAGE.scan_hermes),
            ("claude", None, USAGE.scan_claude),
        ):
            historical = dict(day, sessions=0 if tool == "hermes" else [])
            with self.subTest(tool=tool), contextlib.ExitStack() as stack:
                stack.enter_context(mock.patch.object(USAGE, discovery, return_value=[])
                                    if discovery else mock.patch.object(
                                        USAGE, "CLAUDE_DIR", "/synthetic/no-such-dir"))
                with mock.patch.object(USAGE, "ledger_touch"), \
                     mock.patch.object(USAGE, "_prepare_unpriced_cost_ledger"), \
                     mock.patch.object(USAGE, "ledger_reconcile", return_value={
                         date.today().isoformat(): historical}) as reconcile:
                    result = scanner(USAGE.range_bounds(), {})
                    self.assertEqual(result["ranges"]["today"]["in"], 120)
                    reconcile.assert_called_once()


class ReviewAccountingTests(unittest.TestCase):
    def test_raw_usage_only_is_collected_and_old_parser_cache_is_invalidated(self):
        for tool in ("workbuddy", "workbuddy_ai", "codebuddy"):
            with self.subTest(tool=tool), tempfile.TemporaryDirectory() as directory:
                path = Path(directory) / "session.jsonl"
                path.write_text(json.dumps({
                    "timestamp": date.today().isoformat() + "T12:00:00+08:00",
                    "sessionId": "fixture", "providerData": {
                        "messageId": "response-1", "requestModelId": "unknown-fixture",
                        "rawUsage": {"prompt_tokens": 100, "completion_tokens": 20,
                                     "total_tokens": 120}}}) + "\n")
                signature = f"{path.stat().st_mtime}:{path.stat().st_size}"
                cache = {tool: {str(path): {"sig": signature, "parser": 5, "records": []}}}
                with mock.patch.object(USAGE, "_prepare_unpriced_cost_ledger"), \
                     mock.patch.object(USAGE, "ledger_reconcile", side_effect=lambda _, days, *s: days), \
                     mock.patch.object(USAGE, "ledger_touch"):
                    result = USAGE._scan_workbuddy_root(USAGE.range_bounds(), cache, directory, tool)
                self.assertEqual(USAGE.token_total(result["ranges"]["all"]), 120)

    def test_codebuddy_unknown_successor_is_not_repriced_as_another_model(self):
        for old_estimate in (0, 3):
            with self.subTest(old_estimate=old_estimate):
                # 用价格表里还没有的后续型号（gpt-6.2-sol 已有官方价，不能再当“未知”）
                model = {"name": "gpt-6.4-sol", "model_id": "openai/gpt-6.4-sol",
                         "in": 1_000_000, "out": 100_000, "cost": old_estimate}
                result = {"codebuddy": {"ranges": {"today": {"models": [model]}}}}
                USAGE._recalc_costs(result)
                self.assertEqual(model["cost"], 0)
                self.assertEqual(result["codebuddy"]["ranges"]["today"]["cost"], 0)

    def test_pi_explicit_zero_cost_is_authoritative(self):
        usage = {"input": 1_000_000, "output": 100_000, "cost": {"total": 0}}
        self.assertEqual(USAGE._pi_usage_cost(usage, "gpt-6.1-sol"), 0)

    def test_pi_invalid_cost_falls_back_to_finite_estimate(self):
        for invalid in (-1, float("nan"), float("inf"), "broken"):
            with self.subTest(invalid=str(invalid)):
                usage = {"input": 1_000_000, "output": 100_000, "cost": {"total": invalid}}
                amount = USAGE._pi_usage_cost(usage, "gpt-6.1-sol")
                self.assertGreater(amount, 0)
                self.assertTrue(USAGE.math.isfinite(amount))
