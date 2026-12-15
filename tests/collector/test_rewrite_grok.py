"""Grok Build 采集：样本含会话指标、统一日志（重复行、长提示、阶段计时、未写完的末行）和 usage.json 三种布局。"""

import json
import os

from collector.tools import grok
from rewrite_support import CollectorTestCase


class GrokFixtureTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.install_home("grok")

    def scan(self):
        return grok.scan(self.book, self.ranges, cache_dir=self.cache)

    def test_fixture_totals(self):
        result = self.scan()
        total = result["ranges"]["all"]
        self.assertEqual((total["in"], total["out"], total["cr"], total["cw"], total["reason"]),
                         (295901, 3069, 294700, 100, 6988))
        self.assertEqual((total["sessions"], total["usage_sessions"], total["usage_calls"], total["turns"]), (4, 4, 10, 6))
        self.assertAlmostEqual(total["cost"], 1.335974, places=6)
        self.assertEqual(result["model"], "grok-4.6")
        self.assertEqual(sorted(result["days"]), ["2026-12-13", "2026-12-14", "2026-12-15"])

    def test_log_records_cover_their_turn_and_duplicates_count_once(self):
        day = self.scan()["days"]["2026-12-13"]
        # 日志两次推理（重复行只算一次）覆盖了 t-b1，t-b2 没日志，用 usage.json：共 3 次调用
        self.assertEqual(day["calls"], 3)
        self.assertEqual(day["cr"], 10000 + 255000 + 1000)

    def test_estimated_timing_attached_to_single_model_turn(self):
        perf = self.scan()["ranges"]["all"]["perf"]
        self.assertEqual(perf["estimated"], 1)
        self.assertEqual(perf["n"], 4)

    def test_unfinished_last_line_is_read_after_it_is_completed(self):
        cold = self.scan()
        log = self.path(".grok", "logs", "unified.jsonl")
        with open(log, "a") as handle:
            handle.write("\n")
        warm = self.scan()
        self.assertEqual(warm["ranges"]["all"]["usage_calls"], cold["ranges"]["all"]["usage_calls"] + 1)
        self.assertEqual(self.scan(), warm)


class GrokUnitTests(CollectorTestCase):
    def test_long_prompt_doubles_single_call_cost(self):
        record = {"in": 150000, "cr": 60000, "out": 100, "reason": 0, "calls": 1}
        single = (150000 * 2.0 + 60000 * 0.5 + 100 * 6.0) / 1e6
        self.assertAlmostEqual(grok.record_cost(record, "grok-4.6", self.book), single * 2)
        self.assertAlmostEqual(grok.record_cost(dict(record, calls=2), "grok-4.6", self.book), single)
        self.assertEqual(grok.record_cost(dict(record, cost_usd_ticks=25_000_000_000), "grok-4.6", self.book), 2.5)
        self.assertEqual(grok.record_cost(record, "no-such-model-xyz", self.book), 0.0)

    def test_inference_record_clamps_and_ids(self):
        line = {"msg": "shell.turn.inference_done", "sid": "s", "ts": "2026-12-15T01:00:00Z",
                "ctx": {"prompt_tokens": 100, "cached_prompt_tokens": 150, "completion_tokens": 20,
                        "reasoning_tokens": 30, "model_elapsed_ms": 2500}}
        record = grok.inference_record(line)
        self.assertEqual((record["in"], record["cr"], record["out"], record["reason"], record["gen"]), (0, 100, 0, 20, 2.5))
        self.assertIsNone(grok.inference_record(dict(line, sid="")))
        self.assertIsNone(grok.inference_record(dict(line, ctx={"loop_index": 1})))

    def test_saved_usage_splits_or_collapses_models(self):
        path = self.path(".grok", "sessions", "p", "s", "usage.json")
        os.makedirs(os.path.dirname(path))
        turn = {"endedAt": "2026-12-15T01:00:00Z", "inputTokens": 100, "outputTokens": 10, "modelCalls": 2,
                "primaryModelId": "grok-4.6",
                "modelUsage": {"a": {"inputTokens": 60, "outputTokens": 5}, "b": {"inputTokens": 30, "outputTokens": 5}}}
        with open(path, "w") as handle:
            json.dump({"sessionId": "s", "turns": [turn]}, handle)
        records = grok.load_saved_usage(path)["turns"][0]["records"]
        # 分模型加起来（90）对不上整轮（100）：整轮记一行 unknown
        self.assertEqual([(r["model"], r["in"]) for r in records], [("unknown", 100)])
