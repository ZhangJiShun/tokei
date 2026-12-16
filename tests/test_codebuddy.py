"""CodeBuddy 采集（新采集器 collector.tools.workbuddy.scan_codebuddy）：原始用量与点数、同一次生成去重、统计页点数与美元分开、账本留存。"""

import json
import os
import sys
import unittest
from datetime import date
from pathlib import Path

_HERE = os.path.dirname(os.path.abspath(__file__))
for _path in (os.path.join(_HERE, "collector"), os.path.dirname(_HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)

from collector.commands import daily  # noqa: E402
from collector.commands.inputs import Inputs  # noqa: E402
from collector.core import ledger  # noqa: E402
from collector.tools import workbuddy  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402


def total(usage):
    return usage["in"] + usage["out"] + usage["cr"] + usage["cw"] + usage.get("reason", 0)


def codebuddy_item(item_id, message_id, timestamp, input_tokens, output_tokens,
                   cached=0, credits=0.0, session_id="session-1",
                   model_id="fictional-codebuddy-model"):
    return {
        "type": "function_call",
        "id": item_id,
        "sessionId": session_id,
        "timestamp": timestamp,
        "cwd": "/tmp/codebuddy-project",
        "message": {
            "usage": {
                "input_tokens": input_tokens,
                "output_tokens": output_tokens,
                "total_tokens": input_tokens + output_tokens,
                "cache_read_input_tokens": cached,
            },
        },
        "providerData": {
            "messageId": message_id,
            "requestModelId": model_id,
            "requestModelName": "Fictional CodeBuddy Model",
            "usage": {
                "inputTokens": input_tokens,
                "outputTokens": output_tokens,
                "totalTokens": input_tokens + output_tokens,
            },
            "rawUsage": {
                "prompt_tokens": input_tokens,
                "completion_tokens": output_tokens,
                "total_tokens": input_tokens + output_tokens,
                "prompt_cache_hit_tokens": cached,
                "prompt_cache_miss_tokens": input_tokens - cached,
                "prompt_cache_write_tokens": 0,
                "completion_thinking_tokens": output_tokens // 2,
                "credit": credits,
            },
        },
    }


class CodeBuddyUsageTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.root = self.path("codebuddy-projects")
        os.environ["TOKEI_CODEBUDDY_DIR"] = self.root

    def write(self, relative, *items):
        path = os.path.join(self.root, relative)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as handle:
            handle.write("".join(json.dumps(item) + "\n" for item in items))
        return path

    def scan(self):
        return workbuddy.scan_codebuddy(self.book, self.ranges, cache_dir=self.cache)

    def test_raw_usage_and_credit_are_normalized_without_double_counting_thoughts(self):
        item = codebuddy_item("entry-1", "generation-1", "2026-09-17T12:00:00+08:00", 100, 20, cached=40, credits=1.25)
        record = workbuddy.usage_of(item, model_id_first=True)
        self.assertEqual((record["in"], record["out"], record["cr"], record["cw"]), (60, 20, 40, 0))
        self.assertAlmostEqual(record["credits"], 1.25)
        self.assertEqual(record["mid"], "generation-1")
        self.assertEqual(record["model"], "fictional-codebuddy-model")
        self.assertEqual(total(record), 120)
        self.write("project/main.jsonl", item)
        self.assertEqual(self.scan()["ranges"]["all"]["cost"], 0)   # 没有精确价的型号美元记 0

    def test_scan_dedupes_same_generation_and_keeps_codebuddy_credits(self):
        timestamp = "2026-09-17T12:00:00+08:00"
        first = codebuddy_item("entry-1", "generation-1", timestamp, 100, 20, cached=40, credits=1.25)
        richer_replay = codebuddy_item("entry-replay", "generation-1", timestamp, 120, 25, cached=50, credits=1.75)
        second = codebuddy_item("entry-2", "generation-2", "2026-09-17T12:00:01+08:00", 80, 10, cached=20, credits=0.5)
        self.write("project/main.jsonl", first, second)
        self.write("project/replay.jsonl", richer_replay)
        usage = self.scan()["ranges"]["all"]
        self.assertEqual((usage["in"], usage["cr"], usage["out"]), (130, 70, 35))
        self.assertAlmostEqual(usage["credits"], 2.25)
        self.assertEqual(usage["sessions"], 1)
        from collector.core.cache import ToolCache
        saved = ToolCache("codebuddy", workbuddy.RULES_VERSION, self.cache, valid_entry=workbuddy.valid_entry).load()
        self.assertEqual(len(saved.files), 2)

    def test_dashboard_keeps_codebuddy_credits_separate_from_usd_cost(self):
        self.write("project/main.jsonl", codebuddy_item("entry-1", "generation-1", "2026-09-17T12:00:00+08:00",
                                                       100, 20, cached=40, credits=1.25))
        inputs = Inputs({"codebuddy": self.scan()}, {}, {}, date(2026, 12, 15))
        dashboard = daily.build_daily_costs(inputs, "all")
        row = next(item for item in dashboard["daily"] if item["date"] == "2026-09-17")
        self.assertEqual(row["codebuddy"], 0)
        self.assertEqual(row["cb_in"], 60)
        self.assertEqual(row["cb_cr"], 40)
        self.assertAlmostEqual(row["cb_credits"], 1.25)
        model = next(item for item in dashboard["models"] if item["tool"] == "codebuddy")
        self.assertAlmostEqual(model["credits"], 1.25)

    def test_credit_only_event_is_preserved(self):
        item = codebuddy_item("credit-only", "generation-credit", "2026-09-17T12:00:00+08:00", 0, 0, credits=0.75)
        record = workbuddy.usage_of(item, model_id_first=True)
        self.assertIsNotNone(record)
        self.assertEqual(total(record), 0)
        self.assertAlmostEqual(record["credits"], 0.75)

    def test_same_generation_across_cloned_sessions_is_counted_once(self):
        first = codebuddy_item("entry-1", "generation-cloned", "2026-09-17T12:00:00+08:00", 100, 20, cached=40,
                               credits=1.25, session_id="session-a")
        replay = codebuddy_item("entry-2", "generation-cloned", "2026-09-17T12:00:01+08:00", 100, 20, cached=40,
                                credits=1.25, session_id="session-b")
        self.write("a/session.jsonl", first)
        self.write("b/session.jsonl", replay)
        usage = self.scan()["ranges"]["all"]
        self.assertEqual(total(usage), 120)
        self.assertAlmostEqual(usage["credits"], 1.25)
        self.assertEqual(usage["sessions"], 1)

    def test_ledger_retains_tokens_and_credits_after_root_removal(self):
        path = self.write("project/session.jsonl", codebuddy_item("entry-1", "generation-1",
                                                                 "2026-09-17T12:00:00+08:00", 100, 20, cached=40,
                                                                 credits=1.25))
        self.addCleanup(ledger.deactivate)
        ledger_path = os.path.join(self.work, "ledger.json")

        def run():
            book = ledger.Ledger(ledger_path, today=date(2026, 12, 15)).open()
            ledger.activate(book)
            try:
                return self.scan()
            finally:
                ledger.deactivate()
                self.assertIsNone(book.flush())

        run()
        os.unlink(path)
        os.rmdir(os.path.dirname(path))
        os.rmdir(self.root)
        result = run()
        usage = result["ranges"]["all"]
        self.assertEqual(total(usage), 120)
        self.assertAlmostEqual(usage["credits"], 1.25)
        with open(ledger_path, encoding="utf-8") as handle:
            stored = json.load(handle)["tools"]["codebuddy"]
        inputs = Inputs({"codebuddy": {"days": {}}}, {"tools": {"codebuddy": stored}}, {}, date(2026, 12, 15))
        row = next(item for item in daily.build_daily_costs(inputs, "all")["daily"] if item["date"] == "2026-09-17")
        self.assertAlmostEqual(row["cb_credits"], 1.25)
        from collector.core.cache import ToolCache
        left = ToolCache("codebuddy", workbuddy.RULES_VERSION, self.cache, valid_entry=workbuddy.valid_entry).load()
        self.assertEqual(left.files, {})

    def test_card_remains_active_for_ledger_only_tokens(self):
        source = (Path(__file__).resolve().parents[1] / "Tokei" / "Sources" / "Tokei" / "PanelView.swift").read_text()
        start = source.index('plain("codebuddy"')
        end = source.index('plain("deepseek_harness"', start)
        self.assertIn("codeBuddyR.totalTokens > 0", source[start:end])


if __name__ == "__main__":
    unittest.main()
