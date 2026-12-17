"""DeepSeek Harness 采集（新采集器 collector.tools.deepseek_harness）：官方人民币价、用量块与最终消息、模型归因、原始 zstd 会话。"""

import json, os, sys, unittest
import datetime as dt
import pathlib
import unittest.mock as mock
_HERE = os.path.dirname(os.path.abspath(__file__))
for _path in (os.path.join(_HERE, "collector"), os.path.dirname(_HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)

from collector.core import deepseek_price, ledger  # noqa: E402
from collector.core.pricing import PriceBook  # noqa: E402
from collector.tools import deepseek_harness  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402
def _optional(import_name):
    """能导入就返回模块，没有装就返回 None。"""
    import importlib
    try:
        return importlib.import_module(import_name)
    except ImportError:
        return None
_zstandard = _optional("zstandard")
_stdlib_zstd = _optional("compression.zstd")

TIMESTAMP = 1_704_672_000_000
DEFAULT = (deepseek_harness.DEFAULT_MODEL, deepseek_harness.DEFAULT_PROVIDER)
def harness_event(event_type, timestamp, turn, step, usage, *, model=None, served=None):
    data = dict(turn=turn, step=step)
    if event_type.endswith("/chunk"):
        data["chunk"] = {"usage": usage, "type": "usage"}
        return dict(type=event_type, time=timestamp, data=data)
    name = model or "deepseek-v4-pro"
    source = {"kind": "model", "provider": "deepseek-official", "model": name}
    if served is not None:
        source["replayState"] = {"response": {"kind": "pi-ai", "version": 2, "model": name, "responseModel": served}}
    data.update(usage=usage, message={"source": source})
    return dict(type=event_type, time=timestamp, data=data)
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
        folder = pathlib.Path(root) / "project" / session_id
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
    def test_official_price_follows_the_historical_and_peak_hour_windows(self):
        utc = lambda day, hour, minute=0: dt.datetime(2026, 8, day, hour, minute, tzinfo=dt.timezone.utc)
        before_change, weekday_peak, weekday_off_peak, weekend = utc(16, 15, 59), utc(17, 2), utc(17, 5), utc(22, 2)
        price = lambda model, at: deepseek_price.official_price(model, at, self.book)  # noqa: E731
        self.assertEqual(price("deepseek-v4-pro", before_change),
                         {"in": 3.0, "out": 6.0, "cache_read": 0.025, "cache_write": 0.0})
        self.assertEqual(price("deepseek-v4-pro-0813", weekday_peak),
                         {"in": 9.0, "out": 27.0, "cache_read": 0.30, "cache_write": 0.0})
        self.assertEqual(price("deepseek-v4-pro", weekday_off_peak),
                         {"in": 4.5, "out": 13.5, "cache_read": 0.15, "cache_write": 0.0})
        self.assertEqual(price("deepseek-v4-flash-vision-exp", weekend),
                         {"in": 1.5, "out": 4.5, "cache_read": 0.05, "cache_write": 0.0})
    def test_a_request_is_priced_at_the_instant_it_was_made(self):
        peak = dt.datetime(2026, 8, 17, 10, 0, tzinfo=dt.timezone(dt.timedelta(hours=8)))   # 北京时间 10:00，即 UTC 02:00
        event = harness_event("assistant/message", int(peak.timestamp() * 1000), 1, 1,
                              {"inputTokens": 1_000_000, "outputTokens": 1_000_000, "cacheReadTokens": 1_000_000})
        self.assertAlmostEqual(record_of(event, self.book)["cost_cny"], 9.0 + 27.0 + 0.30, places=12)
    def test_card_labels_input_and_output_as_the_harness_inclusive_totals(self):
        source = "\n".join(p.read_text(encoding="utf-8") for p in sorted(
            (pathlib.Path(__file__).resolve().parents[1] / "Tokei" / "Sources" / "Tokei").glob("PanelView*.swift")))
        for fragment in ("inclusiveIO: true", 'L("输入"), Fmt.compactCount(r.inputTokens + r.cacheReadTokens + r.cacheWriteTokens)',
                         'L("输出"), Fmt.compactCount(r.outputTokens + r.reasoningTokens)',
                         'componentsAreSubtotals ? L("其中缓存读") : L("缓存读")',
                         'componentsAreSubtotals ? L("其中推理") : L("推理")'):
            self.assertIn(fragment, source)
    def test_the_final_message_supersedes_usage_chunks_and_separates_reasoning(self):
        usage = {"inputTokens": 100, "outputTokens": 40, "cacheReadTokens": 1_000, "cacheWriteTokens": 5,
                 "reasoningTokens": 15}
        folder = pathlib.Path(self.decompressed()) / "project" / "session-1"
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
        self.assertEqual(100, cached["ranges"]["all"]["in"])
        self.assertIn("deepseek-v4-pro", [row["model_id"].rsplit("/", 1)[-1] for row in usage_all["models"]])
        price = deepseek_price.official_price("deepseek-v4-pro", dt.datetime.fromtimestamp(TIMESTAMP / 1000, tz=dt.timezone.utc),
                                              self.book)
        self.assertAlmostEqual(usage_all["cost_cny"],
                               (100 * price["in"] + 40 * price["out"] + 1_000 * price["cache_read"]
                                + 5 * price["cache_write"]) / 1_000_000, places=12)
    def test_the_official_route_never_borrows_the_openrouter_channel_price(self):
        book = PriceBook(catalog={"models": {"deepseek/deepseek-v4-pro": {
            "in": 99, "out": 99, "cache_read": 99, "cache_write": 99}}}, overrides={}, official={})
        event = harness_event("assistant/message", TIMESTAMP, 1, 1,
                              {"inputTokens": 100, "outputTokens": 40, "cacheReadTokens": 1_000})
        self.assertAlmostEqual(record_of(event, book)["cost_cny"],
                               (100 * 3 + 40 * 6 + 1_000 * 0.025) / 1_000_000, places=12)
    def test_a_newer_cost_version_rewrites_a_ledger_day_with_equal_tokens(self):
        old = {"cost": 9.0, "in": 100, "out": 20, "cr": 30}
        new = {"in": 100, "out": 20, "cr": 30, "cost": 0.1, "_cost_version": deepseek_harness.COST_VERSION}
        book = ledger.Ledger(os.path.join(self.work, "ledger.json"), today=dt.date(2026, 12, 15)).open()
        book.reconcile("deepseek_harness", {"2026-08-13": old})
        merged = book.reconcile("deepseek_harness", {"2026-08-13": new})
        self.assertEqual(0.1, merged["2026-08-13"]["cost"])
    def test_an_interrupted_call_falls_back_to_its_usage_chunk(self):
        record = record_of(harness_event("assistant/chunk", TIMESTAMP, 3, 4,
                                         {"inputTokens": 7, "outputTokens": 9, "cacheReadTokens": 11,
                                          "reasoningTokens": 5}), self.book)
        self.assertEqual((record["priority"], record["out"], record["reason"]), (1, 4, 5))
        self.assertEqual(record["in"] + record["out"] + record["cr"] + record["cw"] + record["reason"], 27)
    def test_the_replayed_response_model_wins_when_the_request_named_a_group(self):
        # 经网关选路由组时 source.model 是 group/<id>，它不是一个模型；真正作答的成员记在 replayState 里
        record = record_of(harness_event("assistant/message", TIMESTAMP, 1, 1, {"inputTokens": 10, "outputTokens": 5},
                                         model="group/auto-glm-5-3-flash", served="zcode/GLM-5.3-Flash"), self.book)
        self.assertEqual("zcode/GLM-5.3-Flash", record["model"])
    def test_the_request_model_stays_when_the_reply_names_no_member(self):
        record = record_of(harness_event("assistant/message", TIMESTAMP, 1, 1, {"inputTokens": 10, "outputTokens": 5},
                                         model="workbuddy/deepseek-v4-pro"), self.book)
        self.assertEqual("workbuddy/deepseek-v4-pro", record["model"])
    def test_a_placeholder_served_model_defers_to_the_request_model(self):
        # 厂商把真实名报成 auto（「我自己挑了一个」）时它说不出是哪个模型，采用它比请求名更没有信息量
        record = record_of(harness_event("assistant/message", TIMESTAMP, 1, 1, {"inputTokens": 10, "outputTokens": 5},
                                         model="qoder/Qwen3.8-Flash", served="auto"), self.book)
        self.assertEqual("qoder/Qwen3.8-Flash", record["model"])
    def rows_of(self, models):
        """每个 (模型名, 输入量) 写成一个会话里的一次调用 → 汇总出来的模型行 {id: 输入量}。"""
        folder = pathlib.Path(self.decompressed()) / "project" / "session-merge"
        folder.mkdir(parents=True)
        lines = [{"type": "session", "id": "session-merge", "cwd": "/tmp/merge", "createdAt": TIMESTAMP}]
        for step, (model, tokens) in enumerate(models, 1):
            lines.append(harness_event("assistant/message", TIMESTAMP + step, 1, step,
                                       {"inputTokens": tokens, "outputTokens": 1}, model=model))
        (folder / "session.jsonl").write_text("\n".join(json.dumps(item) for item in lines) + "\n", encoding="utf-8")
        return {row["model_id"]: row["in"] for row in self.scan()["ranges"]["all"]["models"]}
    def test_slug_spellings_of_one_model_merge_into_one_row(self):
        # 网关修好之前记的是裸名、之后记的是 provider/model，两者是同一个模型
        rows = self.rows_of([("glm-5.3-flash", 10), ("zcode/GLM-5.3-Flash", 20)])
        self.assertEqual(rows, {"zcode/GLM-5.3-Flash": 30})
    def test_a_release_date_suffix_is_not_swallowed_by_the_merge(self):
        # 带日期的版本与基础版是两个模型，不能被归并成一行
        rows = self.rows_of([("deepseek/deepseek-v4-pro", 10), ("deepseek/deepseek-v4-pro-202606", 20)])
        self.assertEqual(len(rows), 2, rows)
    def test_a_routing_group_name_is_not_taken_for_a_model(self):
        self.assertFalse(deepseek_harness._names_model("group/auto-glm-5-3-flash"))
        self.assertFalse(deepseek_harness._names_model("qoder/auto"))
        self.assertTrue(deepseek_harness._names_model("zcode/GLM-5.3-Flash"))
@unittest.skipIf(_stdlib_zstd is None and _zstandard is None, "no zstd encoder available")
class DeepSeekHarnessRawZstdTests(HarnessBase):
    """没有 App 解压缓存的平台（Windows/Linux）直接读原始 .jsonl.zstd。"""

    def raw_root(self):
        return os.path.join(self.home, ".dsh", "sessions")

    def test_raw_zstd_sessions_are_read_without_the_apps_decompressed_cache(self):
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
        self.assertEqual(100, cached["ranges"]["all"]["in"])
    def test_the_decompressed_cache_is_preferred_over_the_raw_file(self):
        folder = pathlib.Path(self.decompressed()) / "project" / "session-1"
        folder.mkdir(parents=True)
        (folder / "session.jsonl").write_text(
            "\n".join(json.dumps(item) for item in self.session_lines(TIMESTAMP, {"inputTokens": 50, "outputTokens": 5}))
            + "\n", encoding="utf-8")
        self.write_session(self.raw_root(), "session-2",
                           self.session_lines(TIMESTAMP, {"inputTokens": 900, "outputTokens": 90}),
                           name="session.v4.jsonl.zstd", encode=True)
        usage = self.scan()["ranges"]["all"]
        self.assertEqual((usage["in"], usage["sessions"]), (50, 1))
    def test_a_missing_zstd_decoder_just_skips_raw_files(self):
        folder = pathlib.Path(self.raw_root()) / "project" / "session-1"
        folder.mkdir(parents=True)
        (folder / "session.v4.jsonl.zstd").write_bytes(b"\x28\xb5\x2f\xfd not-a-session")
        with mock.patch.object(deepseek_harness, "open_zstd", side_effect=OSError("no zstd decoder available")):
            usage = self.scan()["ranges"]["all"]
        self.assertEqual(usage["in"] + usage["out"] + usage["cr"] + usage["cw"], 0)
