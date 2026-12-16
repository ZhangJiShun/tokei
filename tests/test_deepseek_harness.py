"""DeepSeek Harness 采集（新采集器 collector.tools.deepseek_harness）：官方人民币价、用量块与最终消息、模型归因、原始 zstd 会话。"""

import json
import os
import sys
import unittest
from datetime import date, datetime, timezone
from pathlib import Path
from unittest import mock

_HERE = os.path.dirname(os.path.abspath(__file__))
for _path in (os.path.join(_HERE, "collector"), os.path.dirname(_HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)

from collector.core import deepseek_price, ledger  # noqa: E402
from collector.core.pricing import PriceBook  # noqa: E402
from collector.tools import deepseek_harness  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402

try:
    import zstandard as _zstandard
except ImportError:
    _zstandard = None
try:
    from compression import zstd as _stdlib_zstd
except ImportError:
    _stdlib_zstd = None

TIMESTAMP = 1_704_672_000_000
DEFAULT = (deepseek_harness.DEFAULT_MODEL, deepseek_harness.DEFAULT_PROVIDER)


def harness_event(event_type, timestamp, turn, step, usage, model=None, served=None):
    data = {"turn": turn, "step": step}
    if event_type == "assistant/chunk":
        data["chunk"] = {"type": "usage", "usage": usage}
    else:
        data["usage"] = usage
        source = {"kind": "model", "provider": "deepseek-official", "model": model or "deepseek-v4-pro"}
        if served is not None:
            source["replayState"] = {"response": {"kind": "pi-ai", "version": 2,
                                                  "model": model or "deepseek-v4-pro", "responseModel": served}}
        data["message"] = {"source": source}
    return {"type": event_type, "time": timestamp, "data": data}


def record_of(event, book, model=None, provider=None):
    return deepseek_harness._call(event, model or DEFAULT[0], provider or DEFAULT[1], book)


def compress(payload):
    if _stdlib_zstd is not None:
        return _stdlib_zstd.compress(payload)
    return _zstandard.ZstdCompressor().compress(payload)


class HarnessBase(CollectorTestCase):
    def session_lines(self, timestamp, usage):
        return [
            {"type": "session", "id": "session-1", "cwd": "/tmp/deepseek-project", "createdAt": timestamp},
            {"type": "request/header", "time": timestamp - 1,
             "data": {"header": {"config": {"provider": "deepseek-official", "model": "deepseek-v4-pro"}}}},
            harness_event("assistant/message", timestamp, 1, 1, usage),
        ]

    def write_session(self, root, session_id, lines, name="session.jsonl", encode=False):
        folder = Path(root) / "project" / session_id
        folder.mkdir(parents=True)
        payload = "\n".join(json.dumps(item) for item in lines) + "\n"
        if encode:
            (folder / name).write_bytes(compress(payload.encode("utf-8")))
        else:
            (folder / name).write_text(payload, encoding="utf-8")

    def decompressed(self):
        root = os.path.join(self.home, ".tokei", "cache", "dsh-sessions")
        return root

    def scan(self):
        return deepseek_harness.scan(self.book, self.ranges, cache_dir=self.cache)


class DeepSeekHarnessTests(HarnessBase):
    def test_official_price_uses_historical_and_peak_windows(self):
        before_change = datetime(2026, 8, 16, 15, 59, tzinfo=timezone.utc)
        weekday_peak = datetime(2026, 8, 17, 2, 0, tzinfo=timezone.utc)
        weekday_off_peak = datetime(2026, 8, 17, 5, 0, tzinfo=timezone.utc)
        weekend = datetime(2026, 8, 22, 2, 0, tzinfo=timezone.utc)
        price = lambda model, at: deepseek_price.official_price(model, at, self.book)  # noqa: E731
        self.assertEqual(price("deepseek-v4-pro", before_change),
                         {"in": 3.0, "out": 6.0, "cache_read": 0.025, "cache_write": 0.0})
        self.assertEqual(price("deepseek-v4-pro-0813", weekday_peak),
                         {"in": 9.0, "out": 27.0, "cache_read": 0.30, "cache_write": 0.0})
        self.assertEqual(price("deepseek-v4-pro", weekday_off_peak),
                         {"in": 4.5, "out": 13.5, "cache_read": 0.15, "cache_write": 0.0})
        self.assertEqual(price("deepseek-v4-flash-vision-exp", weekend),
                         {"in": 1.5, "out": 4.5, "cache_read": 0.05, "cache_write": 0.0})

    def test_usage_record_prices_the_request_at_its_utc_timestamp(self):
        peak = datetime(2026, 8, 17, 2, 0, tzinfo=timezone.utc)
        event = harness_event("assistant/message", int(peak.timestamp() * 1000), 1, 1,
                              {"inputTokens": 1_000_000, "outputTokens": 1_000_000, "cacheReadTokens": 1_000_000})
        self.assertAlmostEqual(record_of(event, self.book)["cost_cny"], 9.0 + 27.0 + 0.30, places=12)

    def test_card_uses_harness_inclusive_input_and_output_labels(self):
        source = "\n".join(p.read_text(encoding="utf-8") for p in sorted(
            (Path(__file__).resolve().parents[1] / "Tokei" / "Sources" / "Tokei").glob("PanelView*.swift")))
        self.assertIn("inclusiveIO: true", source)
        self.assertIn('L("输入"), Fmt.human(r.in + r.cr + r.cw)', source)
        self.assertIn('L("输出"), Fmt.human(r.out + r.reason)', source)
        self.assertIn('componentsAreSubtotals ? L("其中缓存读") : L("缓存读")', source)
        self.assertIn('componentsAreSubtotals ? L("其中推理") : L("推理")', source)

    def test_final_message_replaces_usage_chunk_and_splits_reasoning(self):
        usage = {"inputTokens": 100, "outputTokens": 40, "cacheReadTokens": 1_000, "cacheWriteTokens": 5,
                 "reasoningTokens": 15}
        folder = Path(self.decompressed()) / "project" / "session-1"
        folder.mkdir(parents=True)
        lines = [{"type": "session", "id": "session-1", "cwd": "/tmp/deepseek-project", "createdAt": TIMESTAMP},
                 {"type": "request/header", "time": TIMESTAMP - 1,
                  "data": {"header": {"config": {"provider": "deepseek-official", "model": "deepseek-v4-pro"}}}},
                 harness_event("assistant/chunk", TIMESTAMP, 1, 2, usage),
                 harness_event("assistant/message", TIMESTAMP + 1, 1, 2, usage)]
        (folder / "session.jsonl").write_text("\n".join(json.dumps(item) for item in lines) + "\n", encoding="utf-8")

        result = self.scan()
        with mock.patch.object(deepseek_harness, "read_session", side_effect=AssertionError("unchanged log was reparsed")):
            cached = self.scan()
        usage_all = result["ranges"]["all"]
        self.assertEqual((usage_all["in"], usage_all["out"], usage_all["reason"], usage_all["cr"], usage_all["cw"]),
                         (100, 25, 15, 1_000, 5))
        self.assertEqual(usage_all["in"] + usage_all["out"] + usage_all["reason"] + usage_all["cr"] + usage_all["cw"],
                         1_145)
        self.assertEqual(usage_all["sessions"], 1)
        self.assertEqual(cached["ranges"]["all"]["in"], 100)
        self.assertIn("deepseek-v4-pro", [row["model_id"].rsplit("/", 1)[-1] for row in usage_all["models"]])
        price = deepseek_price.official_price("deepseek-v4-pro", datetime.fromtimestamp(TIMESTAMP / 1000, tz=timezone.utc),
                                              self.book)
        self.assertAlmostEqual(usage_all["cost_cny"],
                               (100 * price["in"] + 40 * price["out"] + 1_000 * price["cache_read"]
                                + 5 * price["cache_write"]) / 1_000_000, places=12)

    def test_official_route_does_not_use_openrouter_channel_price(self):
        book = PriceBook(catalog={"models": {"deepseek/deepseek-v4-pro": {
            "in": 99, "out": 99, "cache_read": 99, "cache_write": 99}}}, overrides={}, official={})
        event = harness_event("assistant/message", TIMESTAMP, 1, 1,
                              {"inputTokens": 100, "outputTokens": 40, "cacheReadTokens": 1_000})
        self.assertAlmostEqual(record_of(event, book)["cost_cny"],
                               (100 * 3 + 40 * 6 + 1_000 * 0.025) / 1_000_000, places=12)

    def test_new_cost_version_replaces_equal_token_ledger_day(self):
        old = {"in": 100, "out": 20, "cr": 30, "cost": 9.0}
        new = {"in": 100, "out": 20, "cr": 30, "cost": 0.1, "_cost_version": deepseek_harness.COST_VERSION}
        book = ledger.Ledger(os.path.join(self.work, "ledger.json"), today=date(2026, 12, 15)).open()
        book.reconcile("deepseek_harness", {"2026-08-13": old})
        merged = book.reconcile("deepseek_harness", {"2026-08-13": new})
        self.assertEqual(merged["2026-08-13"]["cost"], 0.1)

    def test_interrupted_call_uses_usage_chunk(self):
        record = record_of(harness_event("assistant/chunk", TIMESTAMP, 3, 4,
                                         {"inputTokens": 7, "outputTokens": 9, "cacheReadTokens": 11,
                                          "reasoningTokens": 5}), self.book)
        self.assertEqual((record["priority"], record["out"], record["reason"]), (1, 4, 5))
        self.assertEqual(record["in"] + record["out"] + record["cr"] + record["cw"] + record["reason"], 27)

    def test_replay_response_model_is_used_when_the_request_was_a_group(self):
        # 经网关选路由组时 source.model 是 group/<id>，它不是一个模型；真正作答的成员记在 replayState 里
        record = record_of(harness_event("assistant/message", TIMESTAMP, 1, 1, {"inputTokens": 10, "outputTokens": 5},
                                         model="group/auto-glm-5-3-flash", served="zcode/GLM-5.3-Flash"), self.book)
        self.assertEqual(record["model"], "zcode/GLM-5.3-Flash")

    def test_request_model_is_kept_when_the_reply_names_no_member(self):
        record = record_of(harness_event("assistant/message", TIMESTAMP, 1, 1, {"inputTokens": 10, "outputTokens": 5},
                                         model="workbuddy/deepseek-v4-pro"), self.book)
        self.assertEqual(record["model"], "workbuddy/deepseek-v4-pro")

    def test_placeholder_served_model_falls_back_to_the_request(self):
        # 厂商把真实名报成 auto（「我自己挑了一个」）时它说不出是哪个模型，采用它比请求名更没有信息量
        record = record_of(harness_event("assistant/message", TIMESTAMP, 1, 1, {"inputTokens": 10, "outputTokens": 5},
                                         model="qoder/Qwen3.8-Flash", served="auto"), self.book)
        self.assertEqual(record["model"], "qoder/Qwen3.8-Flash")

    def rows_of(self, models):
        """每个 (模型名, 输入量) 写成一个会话里的一次调用 → 汇总出来的模型行 {id: 输入量}。"""
        folder = Path(self.decompressed()) / "project" / "session-merge"
        folder.mkdir(parents=True)
        lines = [{"type": "session", "id": "session-merge", "cwd": "/tmp/merge", "createdAt": TIMESTAMP}]
        for step, (model, tokens) in enumerate(models, 1):
            lines.append(harness_event("assistant/message", TIMESTAMP + step, 1, step,
                                       {"inputTokens": tokens, "outputTokens": 1}, model=model))
        (folder / "session.jsonl").write_text("\n".join(json.dumps(item) for item in lines) + "\n", encoding="utf-8")
        return {row["model_id"]: row["in"] for row in self.scan()["ranges"]["all"]["models"]}

    def test_slug_spellings_of_one_model_merge_into_one_row(self):
        # 网关修好之前记的是裸名、之后记的是 provider/model，两者是同一个模型
        book = PriceBook(catalog={"models": {"zcode/glm-5.3-flash": {"in": 0.1, "out": 0.2, "cache_read": 0,
                                                                     "cache_write": 0,
                                                                     "canonical_slug": "zcode/glm-5.3-flash"}}},
                         overrides={}, official={})
        self.book = book
        rows = self.rows_of([("glm-5.3-flash", 10), ("zcode/GLM-5.3-Flash", 20)])
        self.assertEqual(sum(rows.values()), 30)
        self.assertEqual(len(rows), 1, rows)

    def test_a_release_date_is_not_absorbed_by_the_merge(self):
        # 带日期的版本与基础版是两个模型，不能被归并成一行
        rows = self.rows_of([("deepseek/deepseek-v4-pro", 10), ("deepseek/deepseek-v4-pro-202606", 20)])
        self.assertEqual(len(rows), 2, rows)

    def test_a_routing_group_is_not_treated_as_a_model(self):
        self.assertFalse(deepseek_harness._names_model("group/auto-glm-5-3-flash"))
        self.assertFalse(deepseek_harness._names_model("qoder/auto"))
        self.assertTrue(deepseek_harness._names_model("zcode/GLM-5.3-Flash"))


@unittest.skipIf(_stdlib_zstd is None and _zstandard is None, "no zstd encoder available")
class DeepSeekHarnessRawZstdTests(HarnessBase):
    """没有 App 解压缓存的平台（Windows/Linux）直接读原始 .jsonl.zstd。"""

    def raw_root(self):
        return os.path.join(self.home, ".dsh", "sessions")

    def test_reads_raw_zstd_sessions_without_app_decompressed_cache(self):
        self.write_session(self.raw_root(), "session-1", self.session_lines(TIMESTAMP, {
            "inputTokens": 100, "outputTokens": 40, "cacheReadTokens": 1_000, "cacheWriteTokens": 5,
            "reasoningTokens": 15}), name="session.v4.jsonl.zstd", encode=True)
        result = self.scan()
        with mock.patch.object(deepseek_harness, "read_session", side_effect=AssertionError("unchanged log was reparsed")):
            cached = self.scan()
        usage = result["ranges"]["all"]
        self.assertEqual((usage["in"], usage["out"], usage["reason"], usage["cr"], usage["cw"]), (100, 25, 15, 1_000, 5))
        self.assertEqual(usage["sessions"], 1)
        self.assertIn("deepseek-v4-pro", [row["model_id"].rsplit("/", 1)[-1] for row in usage["models"]])
        self.assertEqual(cached["ranges"]["all"]["in"], 100)

    def test_decompressed_cache_takes_precedence_over_raw(self):
        folder = Path(self.decompressed()) / "project" / "session-1"
        folder.mkdir(parents=True)
        (folder / "session.jsonl").write_text(
            "\n".join(json.dumps(item) for item in self.session_lines(TIMESTAMP, {"inputTokens": 50, "outputTokens": 5}))
            + "\n", encoding="utf-8")
        self.write_session(self.raw_root(), "session-2",
                           self.session_lines(TIMESTAMP, {"inputTokens": 900, "outputTokens": 90}),
                           name="session.v4.jsonl.zstd", encode=True)
        usage = self.scan()["ranges"]["all"]
        self.assertEqual((usage["in"], usage["sessions"]), (50, 1))

    def test_missing_zstd_decoder_skips_raw_files_gracefully(self):
        folder = Path(self.raw_root()) / "project" / "session-1"
        folder.mkdir(parents=True)
        (folder / "session.v4.jsonl.zstd").write_bytes(b"\x28\xb5\x2f\xfd not-a-session")
        with mock.patch.object(deepseek_harness, "open_zstd", side_effect=OSError("no zstd decoder available")):
            usage = self.scan()["ranges"]["all"]
        self.assertEqual(usage["in"] + usage["out"] + usage["cr"] + usage["cw"], 0)


if __name__ == "__main__":
    unittest.main()
