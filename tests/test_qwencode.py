"""Qwen Code 采集（新采集器 collector.tools.qwencode）：用临时目录现造逐次记录和会话汇总，覆盖拆缓存、去重、补缺、换目录和统计页。"""

import json, os, sys, unittest
from datetime import date, datetime
_HERE = os.path.dirname(os.path.abspath(__file__))
for _path in (os.path.join(_HERE, "collector"), os.path.dirname(_HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)
from collector.commands import daily, wrapped  # noqa: E402
from collector.commands.inputs import Inputs  # noqa: E402
from collector.core.cache import ToolCache  # noqa: E402
from collector.tools import qwencode  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402
MODEL = "qwen3-coder-plus"  # 价格表里能认出来的型号
TODAY = datetime(2026, 12, 15, 12, 0).astimezone()
def request_record(record_id, session_id, input_tokens, cached=0, output=0, thoughts=0, timestamp=None):
    dt = timestamp or TODAY.replace(hour=8, minute=0)
    return {"schemaVersion": 1, "id": record_id, "timestamp": dt.isoformat(), "localDate": dt.date().isoformat(),
            "localMonth": dt.strftime("%Y-%m"), "sessionId": session_id, "model": MODEL, "authType": "openai",
            "source": "main", "inputTokens": input_tokens, "outputTokens": output, "cachedTokens": cached,
            "thoughtsTokens": thoughts, "totalTokens": input_tokens + output + thoughts, "apiDurationMs": 100}
def session_summary(session_id, input_tokens, cached=0, output=0, thoughts=0, timestamp=None):
    dt = timestamp or TODAY.replace(hour=9, minute=0)
    return {"version": 1, "sessionId": session_id, "timestamp": int(dt.timestamp() * 1000),
            "startTime": int(dt.timestamp() * 1000) - 1000, "project": "/tmp/qwen-project", "durationMs": 1000,
            "models": {MODEL: {"requests": 1, "inputTokens": input_tokens, "outputTokens": output,
                               "cachedTokens": cached, "thoughtsTokens": thoughts,
                               "totalTokens": input_tokens + output + thoughts}},
            "tools": {"totalCalls": 0, "totalSuccess": 0, "totalFail": 0, "byName": {}},
            "files": {"linesAdded": 0, "linesRemoved": 0}}


def total(usage):
    return usage["in"] + usage["out"] + usage["cr"] + usage["cw"] + usage["reason"]


class QwenCodeScanTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.root = self.path("qwen-root")
        os.environ["QWEN_HOME"] = self.root
        self.addCleanup(self._restore_env, "QWEN_HOME", None)

    def write_sources(self, summary_records=None, request_records=None):
        os.makedirs(os.path.join(self.root, "usage"), exist_ok=True)
        targets = ((request_records, os.path.join(self.root, "usage", "token-usage-2026-12.jsonl")),
                   (summary_records, os.path.join(self.root, "usage_record.jsonl")))
        for rows, target in targets:
            if rows is None:
                continue
            with open(target, "w", encoding="utf-8") as handle:
                handle.write("".join(json.dumps(row) + "\n" for row in rows))
    def scan(self):
        return qwencode.scan(self.book, self.ranges, cache_dir=self.cache)
    def test_request_log_splits_cache_and_prices_thoughts_as_output(self):
        self.write_sources(request_records=[request_record("request-1", "session-1", 100, 60, 10, 5)])
        result = self.scan()
        usage, price = result["ranges"]["all"], self.book.price(MODEL)
        expected_cost = (40 * price["in"] + 60 * price["cache_read"] + 15 * price["out"]) / 1_000_000
        self.assertEqual((usage["in"], usage["cr"], usage["out"], usage["reason"]), (40, 60, 10, 5))
        self.assertEqual(total(usage), 115)
        self.assertEqual(usage["sessions"], 1)
        self.assertAlmostEqual(expected_cost, usage["cost"], places=12)
        self.assertEqual(result["days"]["2026-12-15"]["hours"][8], 115)
        # 展示名与原始名认成同一个模型（新价格表把老 Qwen 型号并到当前旗舰，是 core/pricing 的有意口径）
        self.assertEqual(self.book.resolve("Qwen3 Coder Plus"), self.book.resolve(MODEL))
        self.assertTrue(self.book.resolve(MODEL).startswith("qwen/"))
    def test_runtime_dir_env_beats_the_default_directory(self):
        elsewhere = self.path("elsewhere")
        os.environ["QWEN_RUNTIME_DIR"] = elsewhere
        self.addCleanup(self._restore_env, "QWEN_RUNTIME_DIR", None)
        self.assertEqual(qwencode.runtime_dirs(qwencode.home()), [os.path.abspath(elsewhere)])
    def test_repricing_uses_the_display_name_the_price_book_knows(self):
        row = {"name": "Qwen3 Coder Plus", "in": 40, "out": 10, "cr": 60, "cw": 0, "reason": 5, "cost": 0.0}
        bucket = {"in": 40, "out": 10, "cr": 60, "cw": 0, "reason": 5, "cost": 0.0, "models": {}, "sessions": set()}
        price = self.book.price(MODEL)
        expected = (40 * price["in"] + 60 * price["cache_read"] + 15 * price["out"]) / 1_000_000
        self.assertAlmostEqual(qwencode._row_cost(row, price), expected, places=12)
        # 同一个展示名经价格表归一后，重算出的行价与模型价一致
        self.write_sources(request_records=[request_record("request-1", "session-1", 100, 60, 10, 5)])
        model = self.scan()["ranges"]["all"]["models"][0]
        self.assertAlmostEqual(expected, model["cost"], places=6)
        self.assertEqual((model["pin"], model["pout"]), (price["in"], price["out"]))
        del bucket
    def test_repeated_request_id_counts_once_while_other_ids_stay(self):
        self.write_sources(request_records=[request_record("request-1", "session-1", 100),
                                            request_record("request-1", "session-1", 150),
                                            request_record("request-2", "session-1", 50)])
        usage = self.scan()["ranges"]["all"]
        self.assertEqual(usage["in"], 150 + 50)  # 重复编号取较大的一条，再加另一个编号
        self.assertEqual(usage["sessions"], 1)
    def test_newest_summary_fills_gaps_without_counting_cached_tokens_twice(self):
        self.write_sources(summary_records=[session_summary("session-1", 100), session_summary("session-1", 500),
                                            session_summary("session-2", 70), session_summary("session-2", 90)],
                           request_records=[request_record("request-1", "session-1", 120, 20)])
        usage = self.scan()["ranges"]["all"]
        self.assertEqual((usage["in"], usage["cr"], total(usage)), (570, 20, 590))
        self.assertEqual(usage["sessions"], 2)
    def test_deleted_source_files_empty_the_stale_cache(self):
        self.write_sources(request_records=[request_record("request-1", "session-1", 99)])
        self.assertEqual(self.scan()["ranges"]["all"]["in"], 99)
        os.unlink(os.path.join(self.root, "usage", "token-usage-2026-12.jsonl"))
        self.assertEqual(self.scan()["ranges"]["all"]["in"], 0)
        reloaded = ToolCache(qwencode.TOOL, qwencode.RULES_VERSION, self.cache, valid_entry=qwencode.valid_entry).load()
        self.assertEqual(reloaded.files, {})
    def test_daily_costs_and_wrapped_review_pick_up_qwen_usage(self):
        self.write_sources(request_records=[request_record("request-1", "session-1", 100, 60, 10, 5)])
        result = self.scan()
        self.assertEqual(total(result["ranges"]["all"]), 115)
        inputs = Inputs({"qwencode": result}, {}, {}, date(2026, 12, 15))
        report = daily.build_daily_costs(inputs, "30d")
        self.assertEqual(len(report["daily"]), 1)
        row = report["daily"][0]
        self.assertEqual((row["q_in"], row["q_cr"], row["q_reason"]), (40, 60, 5))
        self.assertEqual(report["models"][0]["tool"], "qwencode")
        self.assertEqual(report["models"][0]["tokens"], 115)
        review = wrapped.build_wrapped(inputs, "30d")
        self.assertEqual(review["total_tokens"], 115)
        self.assertEqual(review["hours"][8], 115)
