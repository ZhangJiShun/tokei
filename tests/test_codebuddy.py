"""CodeBuddy 采集（新采集器 collector.tools.workbuddy.scan_codebuddy）：原始用量与点数、同一次生成去重、统计页点数与美元分开、账本留存。"""

import json, os, sys, unittest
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
def function_call_item(item_id, message_id, timestamp, input_tokens, output_tokens,
                   cached=0, credits=0.0, session_id="session-1", model_id="fictional-codebuddy-model"):
    """一条 CodeBuddy 的函数调用记录：同一份用量同时写成三种形态（message.usage、providerData.usage、rawUsage）。"""
    total = input_tokens + output_tokens
    raw = {"prompt_tokens": input_tokens, "completion_tokens": output_tokens, "total_tokens": total,
           "prompt_cache_hit_tokens": cached, "prompt_cache_miss_tokens": input_tokens - cached,
           "prompt_cache_write_tokens": 0, "completion_thinking_tokens": output_tokens // 2, "credit": credits}
    provider = {"messageId": message_id, "requestModelId": model_id, "requestModelName": "Fictional CodeBuddy Model",
                "usage": {"inputTokens": input_tokens, "outputTokens": output_tokens, "totalTokens": total},
                "rawUsage": raw}
    message = {"usage": {"input_tokens": input_tokens, "output_tokens": output_tokens, "total_tokens": total,
                         "cache_read_input_tokens": cached}}
    return {"type": "function_call", "id": item_id, "sessionId": session_id, "timestamp": timestamp,
            "cwd": "/tmp/codebuddy-project", "message": message, "providerData": provider}
class CodeBuddyUsageTests(CollectorTestCase):
    def setUp(self) -> None:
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

    def test_raw_usage_and_credits_are_normalized_and_thinking_tokens_are_not_counted_twice(self):
        item = function_call_item("entry-1", "generation-1", "2026-09-17T12:00:00+08:00", 100, 20, cached=40, credits=1.25)
        record = workbuddy.usage_of(item, model_id_first=True)
        self.assertEqual((record["in"], record["out"], record["cr"], record["cw"]), (60, 20, 40, 0))
        self.assertAlmostEqual(1.25, record["credits"])
        self.assertEqual(record["mid"], "generation-1")
        self.assertEqual("fictional-codebuddy-model", record["model"])
        self.assertEqual(total(record), 120)
        self.write("project/main.jsonl", item)
        self.assertEqual(self.scan()["ranges"]["all"]["cost"], 0)   # 没有精确价的型号美元记 0
    def test_one_generation_is_deduplicated_and_its_credits_are_kept(self):
        timestamp = "2026-09-17T12:00:00+08:00"   # 北京时间正午
        first = function_call_item("entry-1", "generation-1", timestamp, 100, 20, cached=40, credits=1.25)
        richer_replay = function_call_item("entry-replay", "generation-1", timestamp, 120, 25, cached=50, credits=1.75)
        second = function_call_item("entry-2", "generation-2", "2026-09-17T12:00:01+08:00", 80, 10, cached=20, credits=0.5)
        self.write("project/main.jsonl", first, second)
        self.write("project/replay.jsonl", richer_replay)
        usage = self.scan()["ranges"]["all"]
        self.assertEqual((usage["in"], usage["cr"], usage["out"]), (130, 70, 35))
        self.assertAlmostEqual(2.25, usage["credits"])
        self.assertEqual(usage["sessions"], 1)
        from collector.core.cache import ToolCache
        saved = ToolCache("codebuddy", workbuddy.RULES_VERSION, self.cache, valid_entry=workbuddy.valid_entry).load()
        self.assertEqual(len(saved.files), 2)
    def test_dashboard_shows_credits_apart_from_the_dollar_cost(self):
        self.write("project/main.jsonl", function_call_item("entry-1", "generation-1", "2026-09-17T12:00:00+08:00",
                                                       100, 20, cached=40, credits=1.25))
        inputs = Inputs({"codebuddy": self.scan()}, {}, {}, date(2026, 12, 15))
        dashboard = daily.build_daily_costs(inputs, "all")
        row = next(entry for entry in dashboard["daily"] if entry["date"] == "2026-09-17")
        self.assertEqual(0, row["codebuddy"])
        self.assertEqual(60, row["cb_in"])
        self.assertEqual(40, row["cb_cr"])
        self.assertAlmostEqual(1.25, row["cb_credits"])
        model = next(entry for entry in dashboard["models"] if entry["tool"] == "codebuddy")
        self.assertAlmostEqual(1.25, model["credits"])
    def test_an_event_that_only_spends_credits_is_kept(self):
        item = function_call_item("credit-only", "generation-credit", "2026-09-17T12:00:00+08:00", 0, 0, credits=0.75)
        record = workbuddy.usage_of(item, model_id_first=True)
        self.assertTrue(record is not None)
        self.assertEqual(total(record), 0)
        self.assertAlmostEqual(0.75, record["credits"])
    def test_a_generation_repeated_in_cloned_sessions_counts_once(self):
        first = function_call_item("entry-1", "generation-cloned", "2026-09-17T12:00:00+08:00", 100, 20, cached=40,
                               credits=1.25, session_id="session-a")
        replay = function_call_item("entry-2", "generation-cloned", "2026-09-17T12:00:01+08:00", 100, 20, cached=40,
                                credits=1.25, session_id="session-b")
        self.write("a/session.jsonl", first)
        self.write("b/session.jsonl", replay)
        usage = self.scan()["ranges"]["all"]
        self.assertEqual(total(usage), 120)
        self.assertAlmostEqual(1.25, usage["credits"])
        self.assertEqual(usage["sessions"], 1)
    def test_ledger_keeps_tokens_and_credits_once_the_root_folder_is_gone(self):
        path = self.write("project/session.jsonl", function_call_item("entry-1", "generation-1",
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
    def test_card_stays_active_when_only_the_ledger_has_tokens(self):
        source = (Path(__file__).resolve().parents[1] / "Tokei" / "Sources" / "Tokei" / "PanelView.swift").read_text()
        start = source.index('plain("codebuddy"')
        end = source.index('plain("deepseek_harness"', start)
        self.assertIn("codeBuddyR.totalTokens > 0", source[start:end])
