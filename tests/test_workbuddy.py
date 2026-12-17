"""WorkBuddy 采集（新采集器 collector.tools.workbuddy）：单条用量拆缓存、无价模型不猜价、价目表按名字匹配、账本重算和两个版本分开扫。"""

import json
import os
import sys
import unittest
from datetime import date, datetime

_HERE = os.path.dirname(os.path.abspath(__file__))
for _path in (os.path.join(_HERE, "collector"), os.path.dirname(_HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)

from collector.core import ledger  # noqa: E402
from collector.core.models import display_name  # noqa: E402
from collector.core.pricing import PriceBook  # noqa: E402
from collector.tools import pi, qwencode, workbuddy  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402

TIMESTAMP = 1_704_672_000_000          # 2024-01-08；只用于单条解析


def total(usage):
    return usage["in"] + usage["out"] + usage["cr"] + usage["cw"] + usage.get("reason", 0)


def workbuddy_item(item_id, timestamp, input_tokens, output_tokens, cached=0, session_id="session-1",
                   trace_id="trace-1"):
    return {"type": "message", "id": item_id, "sessionId": session_id, "timestamp": timestamp,
            "cwd": "/tmp/workbuddy-project",
            "message": {"usage": {"input_tokens": input_tokens, "output_tokens": output_tokens,
                                  "total_tokens": input_tokens + output_tokens,
                                  "cache_read_input_tokens": cached}},
            "providerData": {"messageId": f"provider-{item_id}", "traceId": trace_id, "requestModelId": "hy3",
                             "requestModelName": "Hy3",
                             "usage": {"inputTokens": input_tokens, "outputTokens": output_tokens,
                                       "totalTokens": input_tokens + output_tokens,
                                       "inputTokensDetails": [{"cached_tokens": cached}],
                                       "outputTokensDetails": [{"reasoning_tokens": output_tokens // 2}]}}}


class WorkBuddyUsageRecordTests(CollectorTestCase):
    def raw_item(self, model, prompt=1_000_000, completion=100_000):
        return {"id": f"item-{model}", "sessionId": "session-1", "timestamp": "2026-12-15T09:00:00+08:00",
                "cwd": "/tmp/p",
                "providerData": {"requestModelName": model,
                                 "rawUsage": {"prompt_tokens": prompt, "completion_tokens": completion}}}

    def scan_items(self, *items, tool="workbuddy"):
        folder = self.path(".workbuddy-ai" if tool == "workbuddy_ai" else ".workbuddy", "projects", "p")
        os.makedirs(folder, exist_ok=True)
        with open(os.path.join(folder, "s.jsonl"), "w", encoding="utf-8") as handle:
            handle.write("\n".join(json.dumps(item) for item in items) + "\n")
        scan = workbuddy.scan_ai if tool == "workbuddy_ai" else workbuddy.scan
        return scan(self.book, self.ranges, cache_dir=self.cache)["ranges"]["all"]

    def test_openai_style_cache_is_split_and_reasoning_stays_in_output(self):
        item = {"id": "item-1", "sessionId": "session-1", "timestamp": TIMESTAMP,
                "providerData": {"requestModelName": "Hy3",
                                 "rawUsage": {"prompt_tokens": 100, "completion_tokens": 20, "total_tokens": 120,
                                              "prompt_tokens_details": {"cached_tokens": 40},
                                              "completion_tokens_details": {"reasoning_tokens": 15}}}}
        record = workbuddy.usage_of(item)
        self.assertEqual((record["in"], record["cr"], record["out"]), (60, 40, 20))
        self.assertEqual(record["in"] + record["cr"] + record["out"] + record["cw"], 120)   # 推理已含在输出里，不另计
        self.assertEqual(self.book.resolve("Hy3"), "tencent/hy3")
        self.assertEqual(self.book.resolve("Hy3 preview"), "tencent/hy3-preview")

    def test_models_without_a_public_price_are_not_given_a_guessed_dollar_cost(self):
        """以前查不到价就按 Opus 兜底价算，混元、Step 这类模型被多算几百美元。"""
        unknown = self.scan_items(self.raw_item("made-up-model-x"))
        self.assertIsNone(self.book.pricing_id("made-up-model-x"))
        self.assertEqual(unknown["cost"], 0.0)
        self.assertEqual(unknown["in"], 1_000_000, "token 照常计入")
        self.setUp()   # 换一份干净的 HOME 和缓存
        priced = self.scan_items(self.raw_item("Hy3"))
        self.assertGreater(priced["cost"], 0, "有公开价的模型照常估算")

    def test_pi_and_qwen_do_not_guess_a_price_for_unknown_models(self):
        usage = {"input": 1_000_000, "output": 100_000}
        self.assertEqual(pi.usage_cost(usage, "made-up-model-x", self.book), 0.0)
        self.assertGreater(pi.usage_cost(usage, "claude-sonnet-5", self.book), 0)
        *_tokens, cost = qwencode.usage_parts("made-up-model-x", {"inputTokens": 1_000_000, "outputTokens": 100_000},
                                              self.book)
        self.assertEqual(cost, 0.0)

    def test_bare_model_names_are_priced_from_the_catalog(self):
        """不带厂商前缀的名字按名字到价目表（OpenRouter）里找，只认唯一匹配。"""
        catalog = {"models": {
            "tencent/hy4-preview": {"in": 0.834, "out": 2.501, "cache_read": 0.042},
            "openrouter/auto": {"in": -1_000_000, "out": -1_000_000},
            "vendor-a/twin": {"in": 1.0, "out": 2.0},
            "vendor-b/twin": {"in": 3.0, "out": 4.0},
            "vendor-a/solo:batch": {"in": 0.5, "out": 1.0}}}
        book = PriceBook(catalog=catalog, overrides={}, official={})
        self.assertEqual(book.normalize("Hy4 preview"), "tencent/hy4-preview")
        self.assertEqual(book.normalize("custom-local:hy4-preview"), "tencent/hy4-preview")
        self.assertEqual(book.normalize("auto"), "auto", "路由占位不算价")
        self.assertEqual(book.normalize("twin"), "twin", "两家同名说不清是哪家")
        self.assertEqual(book.normalize("solo"), "solo", ":batch 变体不参与")
        # 阶跃还没有官方价、OpenRouter 也未上架：内置第三方网关价兜底
        self.assertEqual(self.book.pricing_id("step-5-preview"), "stepfun/step-5-preview")
        self.assertEqual(display_name("Hy4 preview"), display_name("tencent/hy4-preview"))

    def test_ledger_costs_are_repriced_from_tokens(self):
        """账本迁移：没有公开价的清零；查得到价的按 token × 现价重算（旧版按 Opus 猜的、上一版清零的都改对）；
        来源和当天合计一起调整，token 不动。"""
        def model(inp, out, cost):
            return {"in": inp, "out": out, "cost": cost}

        day = {"in": 3_000_000, "out": 300_000, "cost": 20.0,
               "models": {"made-up-model-x": model(1_000_000, 100_000, 10.0),
                          "Hy4 preview": model(1_000_000, 100_000, 0.0),
                          "Hy3": model(1_000_000, 100_000, 10.0)},
               "_sources": {"legacy": {"in": 2_000_000, "out": 200_000, "cost": 20.0,
                                       "models": {"made-up-model-x": model(1_000_000, 100_000, 10.0),
                                                  "Hy3": model(1_000_000, 100_000, 10.0)}},
                            "abc": {"in": 1_000_000, "out": 100_000, "cost": 0.0,
                                    "models": {"Hy4 preview": model(1_000_000, 100_000, 0.0)}}}}
        path = os.path.join(self.work, "ledger.json")
        with open(path, "w", encoding="utf-8") as handle:
            json.dump({"v": 1, "tools": {"workbuddy_ai": {"2026-12-01": day}}}, handle)

        def expected(name):
            p = self.book.price(self.book.pricing_id(name))
            return (1_000_000 * p["in"] + 100_000 * p["out"]) / 1e6

        book = ledger.Ledger(path, today=date(2026, 12, 15)).open()
        book.prepare_unpriced("workbuddy_ai", self.book)
        book.prepare_unpriced("workbuddy_ai", self.book)   # 只迁一次
        self.assertIsNone(book.flush())
        with open(path, encoding="utf-8") as handle:
            saved = json.load(handle)
        stored = saved["tools"]["workbuddy_ai"]["2026-12-01"]
        hy4, hy3 = expected("Hy4 preview"), expected("Hy3")
        self.assertEqual(stored["models"]["made-up-model-x"]["cost"], 0.0)
        self.assertAlmostEqual(stored["models"]["Hy4 preview"]["cost"], hy4)
        self.assertAlmostEqual(stored["models"]["Hy3"]["cost"], hy3)
        self.assertAlmostEqual(stored["cost"], hy4 + hy3, msg="磁盘上的旧高水位不能合并回来")
        self.assertAlmostEqual(stored["_sources"]["legacy"]["cost"], hy3)
        self.assertAlmostEqual(stored["_sources"]["abc"]["cost"], hy4)
        self.assertEqual((stored["in"], stored["out"]), (3_000_000, 300_000))
        self.assertEqual(saved["workbuddy_ai_unpriced_schema"], ledger.UNPRICED_COST_SCHEMA)

    def test_anthropic_style_cache_fields_are_disjoint_without_total(self):
        item = {"id": "item-2", "sessionId": "session-1", "timestamp": TIMESTAMP,
                "message": {"usage": {"input_tokens": 10, "output_tokens": 2, "cache_read_input_tokens": 30,
                                      "cache_creation_input_tokens": 5}},
                "providerData": {"requestModelName": "Claude Sonnet"}}
        record = workbuddy.usage_of(item)
        self.assertEqual((record["in"], record["cr"], record["cw"]), (10, 30, 5))
        self.assertEqual(record["in"] + record["out"] + record["cr"] + record["cw"], 47)


class WorkBuddyScanTests(CollectorTestCase):
    def test_domestic_and_international_editions_are_scanned_separately(self):
        stamp = int(datetime(2026, 12, 15, 9, 0).astimezone().timestamp() * 1000)
        first = workbuddy_item("item-1", stamp, 100, 10, cached=40)
        replay = workbuddy_item("item-1", stamp, 100, 10, cached=40)
        second = workbuddy_item("item-2", stamp + 1_000, 80, 5, cached=20)
        international = workbuddy_item("item-3", stamp + 2_000, 50, 5, cached=10)
        for root, name, items in ((".workbuddy", "a", (first, second)), (".workbuddy-ai", "b", (replay, international))):
            folder = self.path(root, "projects", name)
            os.makedirs(folder)
            with open(os.path.join(folder, "session-1.jsonl"), "w", encoding="utf-8") as handle:
                handle.write("".join(json.dumps(item) + "\n" for item in items))

        domestic = workbuddy.scan(self.book, self.ranges, cache_dir=self.cache)["ranges"]["all"]
        overseas = workbuddy.scan_ai(self.book, self.ranges, cache_dir=self.cache)["ranges"]["all"]

        self.assertEqual((domestic["in"], domestic["cr"], domestic["out"]), (120, 60, 15))
        self.assertEqual(domestic["sessions"], 1)
        self.assertEqual(total(domestic), 195)
        self.assertIn("Hy3", [row["name"] for row in domestic["models"]])
        self.assertAlmostEqual(domestic["cost"], (120 * 0.14 + 60 * 0.035 + 15 * 0.58) / 1_000_000, places=6)
        self.assertEqual((overseas["in"], overseas["cr"], overseas["out"]), (100, 50, 15))
        self.assertEqual(overseas["sessions"], 1)
        self.assertEqual(total(overseas), 165)
        self.assertAlmostEqual(overseas["cost"], (100 * 0.14 + 50 * 0.035 + 15 * 0.58) / 1_000_000, places=6)


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
