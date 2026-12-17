"""Muse Code 采集（collector.tools.musecode）：完成事件拆缓存与去重、回退模型、毫秒时间、账本兜底与界面口径。"""
import json, os, shutil, sys, unittest
import unittest.mock as mock
from datetime import date, datetime
import pathlib
Path = pathlib.Path
HERE = os.path.dirname(os.path.abspath(__file__))
for entry in (os.path.join(HERE, "collector"), os.path.dirname(HERE)):
    if entry not in sys.path:
        sys.path.insert(0, entry)

from collector.commands import daily, wrapped  # noqa: E402
from collector.commands.inputs import Inputs  # noqa: E402
from collector.core.cache import ToolCache  # noqa: E402
from collector.core.pricing import PriceBook  # noqa: E402
from collector.tools import musecode  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402

NOW = datetime(2026, 12, 15, 9, 0).astimezone()
SESSION_STREAM = "session"
def micros(moment):
    return int(moment.timestamp() * 1_000_000)
def envelope(sid, seq, stamp, payload_type, payload, **extra):
    """日志的公共外壳：每条记录都带 stream / sequence / recorded_at 这些字段。"""
    base = {"schema_version": 1, "stream": {"kind": SESSION_STREAM, "id": sid}, "sequence": seq,
            "recorded_at": stamp, "record_type": "event", "durability": "durable", "causation_id": None,
            "payload_type": payload_type, "payload_schema_version": 1, "payload": payload}
    base.update(extra)
    return base
def session_info(sid, workspace, stamp):
    body = {"kind": "metadata", "record": {"workspace_root": workspace, "provider_id": "meta"}}
    return envelope(sid, 1, stamp, "runtime.session.metadata", body, id="meta-1")
def configured_model(sid, run_id, model_id, stamp):
    record = {"command_id": run_id, "run_stream": {"kind": "run", "id": run_id},
              "provider_id": "meta", "model_id": model_id}
    return envelope(sid, 2, stamp, "run.model.configured", {"kind": "run_model", "record": record},
                    id="run-model-1")
def model_done(sid, run_id, source_id, model, usage, stamp):
    event = {"kind": "model_completed", "usage": usage, "duration_ms": 1000,
             "finish_reason": "stop", "model": model}
    return envelope(sid, 10, stamp, "runtime.session", {"kind": "run", "run_id": run_id, "event": event},
                    id="evt-" + source_id, source_run_record_id=source_id, source_run_record_sequence=20)
def attribution_only(sid, run_id, stamp):
    # goal_usage_attribution 只是归因账本，再计入用量就重复了
    quantity = {"unit": "tokens", "reported": True, "input_tokens": 99999, "output_tokens": 99999,
                "cached_tokens": 0, "reasoning_tokens": 0}
    event = {"kind": "goal_usage_attribution",
             "record": {"usage_id": "usage-1", "usage_family": "provider", "quantity": quantity}}
    body = {"kind": "run", "run_id": run_id, "event": event,
            "source_run_record_id": "attrib-1", "source_run_record_sequence": 21}
    return envelope(sid, 11, stamp, "runtime.session", body)
def token_usage(inp, out, cached, written, reasoning):
    return {"input_tokens": inp, "output_tokens": out, "cached_tokens": cached, "cache_write_tokens": written,
            "cache_read_tokens": cached, "reasoning_tokens": reasoning}
class MuseCodeScanTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.root = self.path("muse-root")
        os.environ["TOKEI_MUSE_DIR"] = self.root
        # Muse 没有内置价，价格来自价目表（OpenRouter）；这里给一份固定的，不读本机文件
        rate = {"in": 0.5, "out": 2.0, "cache_read": 0.05, "cache_write": 0.6}
        names = ("muse-spark-1.2", "muse-spark-1.3", "muse-spark-1.3-contributor", "muse-glimmer-30b")
        self.book = PriceBook(catalog={"models": {"meta/" + n: dict(rate) for n in names}},
                              overrides={}, official={})

    def create_session(self):
        workspace, sid = "/tmp/muse-project", "sess-1"
        log = os.path.join(self.root, "sessions", "2026", "12", "15", sid, "session.jsonl")
        os.makedirs(os.path.dirname(log))
        t = micros(NOW)
        entries = (
            session_info(sid, workspace, t),
            configured_model(sid, "run-1", "muse-spark-1.2", t),
            model_done(sid, "run-1", "rec-1", "muse-spark-1.2", token_usage(30000, 500, 27000, 100, 50), t),
            # 同一个 source_run_record_id 是重放，必须去重
            model_done(sid, "run-1", "rec-1", "muse-spark-1.2", token_usage(11111, 111, 0, 0, 0), t),
            # same-as-main 要回退到 run.model.configured 里配置的模型
            model_done(sid, "run-1", "rec-2", "same-as-main", token_usage(10000, 200, 1000, 0, 10), t),
            attribution_only(sid, "run-1", t),
        )
        with open(log, "w", encoding="utf-8") as out:
            out.write("\n".join(json.dumps(e) for e in entries) + "\n{broken\n")
        return log, workspace
    def scan(self):
        return musecode.scan(self.book, self.ranges, cache_dir=self.cache)
    def expected_cost(self) -> float:
        rate = self.book.price("meta/muse-spark-1.2")
        parts = [(3000, rate["in"]), (500, rate["out"]), (27000, rate["cache_read"]), (100, rate["cache_write"]),
                 (9000, rate["in"]), (200, rate["out"]), (1000, rate["cache_read"])]
        return sum(count * price for count, price in parts) / 1e6
    def test_completion_events_split_cache_and_ignore_replays(self):
        self.create_session()
        first = self.scan()
        with mock.patch.object(musecode, "read_session", side_effect=AssertionError("unchanged session was rescanned")):
            self.assertEqual(self.scan(), first)

        total = first["ranges"]["all"]
        self.assertEqual([total[k] for k in ("in", "out", "cr", "cw", "reason")], [12000, 700, 28000, 100, 60])
        self.assertEqual(musecode._token_total(total), 12000 + 700 + 28000 + 100)
        self.assertEqual(total["sessions"], 1)
        day = first["days"]["2026-12-15"]
        self.assertEqual((day["sessions"], day["projects"]), (["sess-1"], ["/tmp/muse-project"]))
        self.assertAlmostEqual(total["cost"], self.expected_cost(), places=6)
        models = total["models"]
        self.assertEqual([m["model_id"] for m in models], ["meta/muse-spark-1.2"])
        self.assertEqual([models[0]["in"], models[0]["reason"]], [12000, 60])
        self.assertEqual(musecode._token_total(models[0]), 40800)
        self.assertEqual(day["hours"][9], 40800)

        feed = Inputs({"musecode": first}, {}, {}, date(2026, 12, 15))
        costs = daily.build_daily_costs(feed, "1d")
        self.assertEqual(costs["daily"][0]["tokens"], 40800)
        row = [m for m in costs["models"] if m["tool"] == "musecode"][0]
        self.assertEqual(row["tokens"], 40800)
        recap = wrapped.build_wrapped(feed, "1d")
        self.assertEqual((recap["total_tokens"], recap["top_model"]["tokens"]), (40800, 40800))

    def test_removed_source_drops_the_stale_cache(self):
        self.create_session()
        self.scan()
        shutil.rmtree(self.root)
        self.assertEqual(self.scan()["ranges"]["all"]["in"], 0)
        cache = ToolCache(musecode.TOOL, musecode.RULES_VERSION, self.cache, valid_entry=musecode.valid_entry)
        self.assertEqual(cache.load().files, {})

    def test_ledger_fallback_keeps_cost_and_counts_reasoning_once(self):
        stored = {"in": 12000, "out": 700, "cr": 28000, "cw": 100, "reason": 60, "cost": 0.25,
                  "models": {}, "hours": [0] * 24}
        feed = Inputs({"musecode": {"days": {}}}, {"tools": {"musecode": {"2026-12-15": stored}}}, {},
                      date(2026, 12, 15))
        costs = daily.build_daily_costs(feed, "1d")
        recap = wrapped.build_wrapped(feed, "1d")
        today = costs["daily"][0]
        self.assertEqual([today["tokens"], today["musecode"], today["total"]], [40800, 0.25, 0.25])
        self.assertEqual([recap["total_tokens"], recap["total_cost"]], [40800, 0.25])

    def test_millisecond_stamps_and_flat_directory_layout(self):
        sid = "sess-flat"
        log = os.path.join(self.root, "sessions", sid, "session.jsonl")
        os.makedirs(os.path.dirname(log))
        done = model_done(sid, "run-9", "rec-9", "muse-spark-1.3", token_usage(2000, 100, 500, 0, 5),
                          int(NOW.timestamp() * 1000))
        with open(log, "w", encoding="utf-8") as out:
            out.write(json.dumps(done) + "\n")
        got = self.scan()
        total = got["ranges"]["all"]
        self.assertEqual([total[k] for k in ("in", "cr", "reason", "sessions")], [1500, 500, 5, 1])
        self.assertEqual(got["days"]["2026-12-15"]["sessions"], ["sess-flat"])
        self.assertIn("meta/muse-spark-1.3", [m["model_id"] for m in total["models"]])
        self.assertEqual(got["days"]["2026-12-15"]["projects"], [])

    def test_muse_model_names_resolve_to_meta_prices(self):
        for raw in ("muse-spark-1.3-contributor", "muse-glimmer-30b"):
            self.assertEqual(self.book.normalize(raw), "meta/" + raw)
        self.assertIsNotNone(self.book.pricing_id("muse-spark-1.3"))
    def test_app_totals_count_reasoning_inside_output(self):
        sources = Path(__file__).resolve().parents[1] / "Tokei" / "Sources" / "Tokei"
        panel = "\n".join(f.read_text(encoding="utf-8") for f in sorted(sources.glob("PanelView*.swift")))
        dashboard = "\n".join((sources / n).read_text() for n in ("DashboardView.swift", "DashboardAggregator.swift"))
        metrics = (sources / "UsageMetrics.swift").read_text()
        builder = (sources / "UsageSummaryBuilder.swift").read_text()
        begin = panel.index('plain("musecode"')
        block = panel[begin:panel.index('plain("cmdcode"', begin)]
        self.assertIn("reasonInOutput: true", block)
        self.assertIn("UsageMetrics.totalTokens(in: usage, range: key)", dashboard)
        self.assertIn("tokenUsageTotal(usage.musecodeStat.periods.get(range), reasonIncludedInOutput: true)", metrics)
        # 复制用量文字时 Muse 的推理也已含在输出里（行为见 tests/swift/UsageSummaryBuilderCheck.swift）
        self.assertIn('plain(\\.musecode, "musecode", "Muse Code", TokenPolicy(reasonInsideOutput: true))', builder)
if __name__ == '__main__':
    raise SystemExit(unittest.main())
