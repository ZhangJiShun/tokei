"""Muse Code 采集（新采集器 collector.tools.musecode）：完成事件拆缓存与去重、回退模型、毫秒时间、账本兜底和界面口径。"""

import json
import os
import sys
import unittest
from datetime import date, datetime
from pathlib import Path
from unittest import mock

_HERE = os.path.dirname(os.path.abspath(__file__))
for _path in (os.path.join(_HERE, "collector"), os.path.dirname(_HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)

from collector.commands import daily, wrapped  # noqa: E402
from collector.commands.inputs import Inputs  # noqa: E402
from collector.core.cache import ToolCache  # noqa: E402
from collector.core.pricing import PriceBook  # noqa: E402
from collector.tools import musecode  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402

NOW = datetime(2026, 12, 15, 9, 0).astimezone()


def _us(amount):
    return int(amount.timestamp() * 1_000_000)


def metadata_record(sid, project, recorded_at):
    return {
        "schema_version": 1,
        "id": "meta-1",
        "stream": {"kind": "session", "id": sid},
        "sequence": 1,
        "recorded_at": recorded_at,
        "record_type": "event",
        "durability": "durable",
        "causation_id": None,
        "payload_type": "runtime.session.metadata",
        "payload_schema_version": 1,
        "payload": {
            "kind": "metadata",
            "record": {"workspace_root": project, "provider_id": "meta"},
        },
    }


def run_model_record(sid, run_id, model_id, recorded_at):
    return {
        "schema_version": 1,
        "id": "run-model-1",
        "stream": {"kind": "session", "id": sid},
        "sequence": 2,
        "recorded_at": recorded_at,
        "record_type": "event",
        "durability": "durable",
        "causation_id": None,
        "payload_type": "run.model.configured",
        "payload_schema_version": 1,
        "payload": {
            "kind": "run_model",
            "record": {
                "command_id": run_id,
                "run_stream": {"kind": "run", "id": run_id},
                "provider_id": "meta",
                "model_id": model_id,
            },
        },
    }


def completed_record(sid, run_id, source_id, model, usage, recorded_at):
    return {
        "schema_version": 1,
        "id": f"evt-{source_id}",
        "stream": {"kind": "session", "id": sid},
        "sequence": 10,
        "recorded_at": recorded_at,
        "record_type": "event",
        "durability": "durable",
        "causation_id": None,
        "payload_type": "runtime.session",
        "payload_schema_version": 1,
        "payload": {
            "kind": "run",
            "run_id": run_id,
            "event": {
                "kind": "model_completed",
                "usage": usage,
                "duration_ms": 1000,
                "finish_reason": "stop",
                "model": model,
            },
        },
        "source_run_record_id": source_id,
        "source_run_record_sequence": 20,
    }


def attribution_record(sid, run_id, recorded_at):
    # goal_usage_attribution 只是归因账本,不能重复计入用量。
    return {
        "schema_version": 1,
        "stream": {"kind": "session", "id": sid},
        "sequence": 11,
        "recorded_at": recorded_at,
        "record_type": "event",
        "durability": "durable",
        "causation_id": None,
        "payload_type": "runtime.session",
        "payload_schema_version": 1,
        "payload": {
            "kind": "run",
            "run_id": run_id,
            "event": {
                "kind": "goal_usage_attribution",
                "record": {
                    "usage_id": "usage-1",
                    "usage_family": "provider",
                    "quantity": {"unit": "tokens", "reported": True,
                                 "input_tokens": 99999, "output_tokens": 99999,
                                 "cached_tokens": 0, "reasoning_tokens": 0},
                },
            },
            "source_run_record_id": "attrib-1",
            "source_run_record_sequence": 21,
        },
    }


class MuseCodeScanTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.root = self.path("muse-root")
        os.environ["TOKEI_MUSE_DIR"] = self.root
        # Muse 没有内置价，价来自价目表（OpenRouter）；这里给一份固定的，不读本机文件
        models = {f"meta/{name}": {"in": 0.5, "out": 2.0, "cache_read": 0.05, "cache_write": 0.6}
                  for name in ("muse-spark-1.2", "muse-spark-1.3", "muse-spark-1.3-contributor", "muse-glimmer-30b")}
        self.book = PriceBook(catalog={"models": models}, overrides={}, official={})

    def create_session(self):
        project = "/tmp/muse-project"
        sid = "sess-1"
        session_file = os.path.join(self.root, "sessions", "2026", "12", "15", sid, "session.jsonl")
        os.makedirs(os.path.dirname(session_file))
        recorded_at = _us(NOW)
        records = [
            metadata_record(sid, project, recorded_at),
            run_model_record(sid, "run-1", "muse-spark-1.2", recorded_at),
            completed_record(sid, "run-1", "rec-1", "muse-spark-1.2", {
                "input_tokens": 30000, "output_tokens": 500, "cached_tokens": 27000, "cache_write_tokens": 100,
                "cache_read_tokens": 27000, "reasoning_tokens": 50}, recorded_at),
            # 同一条 source_run_record_id 是重放，必须去重
            completed_record(sid, "run-1", "rec-1", "muse-spark-1.2", {
                "input_tokens": 11111, "output_tokens": 111, "cached_tokens": 0, "cache_write_tokens": 0,
                "cache_read_tokens": 0, "reasoning_tokens": 0}, recorded_at),
            # same-as-main 回退到 run.model.configured 的模型
            completed_record(sid, "run-1", "rec-2", "same-as-main", {
                "input_tokens": 10000, "output_tokens": 200, "cached_tokens": 1000, "cache_write_tokens": 0,
                "cache_read_tokens": 1000, "reasoning_tokens": 10}, recorded_at),
            attribution_record(sid, "run-1", recorded_at),
        ]
        with open(session_file, "w", encoding="utf-8") as handle:
            handle.write("\n".join(json.dumps(record) for record in records) + "\n{broken\n")
        return session_file, project

    def scan(self):
        return musecode.scan(self.book, self.ranges, cache_dir=self.cache)

    def expected_cost(self):
        price = self.book.price("meta/muse-spark-1.2")
        first = (3000 * price["in"] + 500 * price["out"] + 27000 * price["cache_read"]
                 + 100 * price["cache_write"]) / 1e6
        second = (9000 * price["in"] + 200 * price["out"] + 1000 * price["cache_read"]) / 1e6
        return first + second

    def test_completed_events_split_cache_and_dedupe_replays(self):
        self.create_session()
        result = self.scan()
        with mock.patch.object(musecode, "read_session", side_effect=AssertionError("unchanged session was rescanned")):
            self.assertEqual(self.scan(), result)

        usage = result["ranges"]["all"]
        self.assertEqual((usage["in"], usage["out"], usage["cr"], usage["cw"], usage["reason"]),
                         (12000, 700, 28000, 100, 60))
        self.assertEqual(musecode._token_total(usage), 40800)
        self.assertEqual(usage["sessions"], 1)
        self.assertEqual(result["days"]["2026-12-15"]["sessions"], ["sess-1"])
        self.assertEqual(result["days"]["2026-12-15"]["projects"], ["/tmp/muse-project"])
        self.assertAlmostEqual(usage["cost"], self.expected_cost(), places=6)
        rows = usage["models"]
        self.assertEqual([row["model_id"] for row in rows], ["meta/muse-spark-1.2"])
        self.assertEqual((rows[0]["in"], rows[0]["reason"]), (12000, 60))
        self.assertEqual(musecode._token_total(rows[0]), 40800)
        self.assertEqual(result["days"]["2026-12-15"]["hours"][9], 40800)

        inputs = Inputs({"musecode": result}, {}, {}, date(2026, 12, 15))
        report = daily.build_daily_costs(inputs, "1d")
        self.assertEqual(report["daily"][0]["tokens"], 40800)
        muse_model = next(model for model in report["models"] if model["tool"] == "musecode")
        self.assertEqual(muse_model["tokens"], 40800)
        review = wrapped.build_wrapped(inputs, "1d")
        self.assertEqual(review["total_tokens"], 40800)
        self.assertEqual(review["top_model"]["tokens"], 40800)

    def test_missing_source_clears_stale_cache(self):
        self.create_session()
        self.scan()
        import shutil
        shutil.rmtree(self.root)
        self.assertEqual(self.scan()["ranges"]["all"]["in"], 0)
        reloaded = ToolCache(musecode.TOOL, musecode.RULES_VERSION, self.cache, valid_entry=musecode.valid_entry).load()
        self.assertEqual(reloaded.files, {})

    def test_ledger_fallback_preserves_cost_without_double_counting_reasoning(self):
        day = {"in": 12000, "out": 700, "cr": 28000, "cw": 100, "reason": 60, "cost": 0.25, "models": {},
               "hours": [0] * 24}
        inputs = Inputs({"musecode": {"days": {}}}, {"tools": {"musecode": {"2026-12-15": day}}}, {},
                        date(2026, 12, 15))
        report = daily.build_daily_costs(inputs, "1d")
        review = wrapped.build_wrapped(inputs, "1d")
        self.assertEqual(report["daily"][0]["tokens"], 40800)
        self.assertEqual(report["daily"][0]["musecode"], 0.25)
        self.assertEqual(report["daily"][0]["total"], 0.25)
        self.assertEqual(review["total_tokens"], 40800)
        self.assertEqual(review["total_cost"], 0.25)

    def test_millisecond_timestamps_and_flat_layout(self):
        sid = "sess-flat"
        session_file = os.path.join(self.root, "sessions", sid, "session.jsonl")
        os.makedirs(os.path.dirname(session_file))
        with open(session_file, "w", encoding="utf-8") as handle:
            handle.write(json.dumps(completed_record(sid, "run-9", "rec-9", "muse-spark-1.3", {
                "input_tokens": 2000, "output_tokens": 100, "cached_tokens": 500, "cache_write_tokens": 0,
                "cache_read_tokens": 500, "reasoning_tokens": 5}, int(NOW.timestamp() * 1000))) + "\n")
        result = self.scan()
        usage = result["ranges"]["all"]
        self.assertEqual((usage["in"], usage["cr"], usage["reason"], usage["sessions"]), (1500, 500, 5, 1))
        self.assertEqual(result["days"]["2026-12-15"]["sessions"], ["sess-flat"])
        self.assertIn("meta/muse-spark-1.3", [row["model_id"] for row in usage["models"]])
        self.assertEqual(result["days"]["2026-12-15"]["projects"], [])

    def test_normalize_maps_muse_models_to_meta_pricing(self):
        self.assertEqual(self.book.normalize("muse-spark-1.3-contributor"), "meta/muse-spark-1.3-contributor")
        self.assertEqual(self.book.normalize("muse-glimmer-30b"), "meta/muse-glimmer-30b")
        self.assertIsNotNone(self.book.pricing_id("muse-spark-1.3"))

    def test_muse_ui_totals_treat_reasoning_as_output_detail(self):
        root = Path(__file__).resolve().parents[1]
        sources = root / "Tokei" / "Sources" / "Tokei"
        panel = "\n".join(p.read_text(encoding="utf-8") for p in sorted((sources).glob("PanelView*.swift")))
        dashboard = (sources / "DashboardView.swift").read_text() + "\n" + (sources / "DashboardAggregator.swift").read_text()
        usage_metrics = (sources / "UsageMetrics.swift").read_text()
        summary = (sources / "UsageSummaryBuilder.swift").read_text()
        muse_start = panel.index('plain("musecode"')
        muse_call = panel[muse_start:panel.index('plain("cmdcode"', muse_start)]
        self.assertIn("reasonInOutput: true", muse_call)
        self.assertIn("UsageMetrics.totalTokens(in: usage, range: key)", dashboard)
        self.assertIn(
            "tokenUsageTotal(usage.musecode.ranges.get(range), "
            "reasonIncludedInOutput: true)", usage_metrics)
        # 复制用量文字：Muse 的推理已在输出里（行为另见 tests/swift/UsageSummaryBuilderCheck.swift）。
        self.assertIn(
            'plain(\\.musecode, "musecode", "Muse Code", TokenPolicy(reasonInsideOutput: true))',
            summary)


if __name__ == "__main__":
    unittest.main()
