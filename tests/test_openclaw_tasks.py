"""OpenClaw 采集（新采集器 collector.tools.openclaw）：任务库、代理库、旧版 JSONL、zstd 正文、缓存与账本。"""

import json
import os
import sqlite3
import sys
import unittest
from contextlib import closing
from datetime import date, datetime, timedelta
from pathlib import Path
from unittest import mock

_HERE = os.path.dirname(os.path.abspath(__file__))
for _path in (os.path.join(_HERE, "collector"), os.path.dirname(_HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)

from collector.commands import daily, wrapped  # noqa: E402
from collector.commands.inputs import Inputs  # noqa: E402
from collector.core import ledger  # noqa: E402
from collector.core.cache import ToolCache  # noqa: E402
from collector.core.pricing import PriceBook  # noqa: E402
from collector.tools import openclaw  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402

try:
    import zstandard as _zstandard
except ImportError:
    _zstandard = None
try:
    from compression import zstd as _stdlib_zstd
except ImportError:
    _stdlib_zstd = None

NOW = datetime(2026, 12, 15, 9, 0).astimezone()
TODAY = NOW.date().isoformat()


def millis(moment):
    return int(moment.timestamp() * 1000)


def usage_event(event_id, timestamp, usage, role="assistant", model=None, response_model=None):
    message = {"role": role, "usage": usage}
    if model is not None:
        message["model"] = model
    if response_model is not None:
        message["responseModel"] = response_model
    return {"type": "message", "id": event_id, "timestamp": timestamp.isoformat(), "message": message}


class OpenClawBase(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.root = Path(self.work) / "openclaw fixture"
        os.environ["OPENCLAW_STATE_DIR"] = str(self.root)
        self.state_db = self.root / "state" / "openclaw.sqlite"
        self.legacy_db = self.root / "tasks" / "runs.sqlite"
        self.agent_db = self.root / "agents" / "example-agent" / "agent" / "openclaw-agent.sqlite"
        self.sessions_dir = self.root / "agents" / "example-agent" / "sessions"

    def scan(self, book=None):
        return openclaw.scan(book or self.book, self.ranges, cache_dir=self.cache)

    def cached(self):
        return ToolCache(openclaw.TOOL, openclaw.RULES_VERSION, self.cache, valid_entry=openclaw.valid_entry).load()

    def create_database(self, path, created_ms, statuses, with_tasks=True):
        path.parent.mkdir(parents=True, exist_ok=True)
        with closing(sqlite3.connect(path)) as connection:
            if with_tasks:
                connection.execute("CREATE TABLE task_runs (run_id TEXT PRIMARY KEY, status TEXT, created_at INTEGER)")
                connection.executemany("INSERT INTO task_runs VALUES (?, ?, ?)",
                                       [(f"run-{index}", status, created_ms) for index, status in enumerate(statuses)])
            else:
                connection.execute("CREATE TABLE metadata (key TEXT, value TEXT)")
            connection.commit()

    def add_agent_registry(self, state_db, paths):
        state_db.parent.mkdir(parents=True, exist_ok=True)
        with closing(sqlite3.connect(state_db)) as connection:
            connection.execute("""CREATE TABLE IF NOT EXISTS agent_databases (
                agent_id TEXT NOT NULL, path TEXT NOT NULL, schema_version INTEGER NOT NULL,
                last_seen_at INTEGER NOT NULL, size_bytes INTEGER, PRIMARY KEY (agent_id, path))""")
            connection.executemany("INSERT INTO agent_databases VALUES (?, ?, ?, ?, ?)",
                                   [(f"agent-{index}", path, 19, 1_700_000_000_000, None)
                                    for index, path in enumerate(paths)])
            connection.commit()

    def create_agent_database(self, path, events, session_models=None, fts_event=None, zstd=False):
        path.parent.mkdir(parents=True, exist_ok=True)
        with closing(sqlite3.connect(path)) as connection:
            if zstd:
                connection.execute("""CREATE TABLE transcript_events (
                    session_id TEXT NOT NULL, seq INTEGER NOT NULL, event_json TEXT, created_at INTEGER NOT NULL,
                    event_zstd BLOB, event_utf8_bytes INTEGER)""")
            else:
                connection.execute("""CREATE TABLE transcript_events (
                    session_id TEXT NOT NULL, seq INTEGER NOT NULL, event_json TEXT NOT NULL,
                    created_at INTEGER NOT NULL, PRIMARY KEY (session_id, seq))""")
            connection.execute("""CREATE TABLE session_windows (
                session_id TEXT PRIMARY KEY, session_key TEXT NOT NULL, previous_session_id TEXT, reason TEXT,
                session_scope TEXT NOT NULL, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL,
                transcript_updated_at INTEGER, transcript_observed_at INTEGER, session_entry_provenance INTEGER NOT NULL,
                acp_owned INTEGER NOT NULL, plugin_owner_id TEXT, hook_external_content_source TEXT,
                started_at INTEGER, ended_at INTEGER, status TEXT, chat_type TEXT, channel TEXT, account_id TEXT,
                primary_conversation_id TEXT, model_provider TEXT, model TEXT, agent_harness_id TEXT,
                parent_session_key TEXT, spawned_by TEXT, display_name TEXT)""")
            connection.execute("CREATE TABLE session_transcript_fts (event_json TEXT NOT NULL)")
            if zstd:
                compress = (_stdlib_zstd.compress if _stdlib_zstd is not None
                            else _zstandard.ZstdCompressor().compress)
                rows = []
                for seq, (session_id, event, created_ms) in enumerate(events, 1):
                    payload = json.dumps(event).encode("utf-8")
                    rows.append((session_id, seq, None, created_ms, compress(payload), len(payload)))
                connection.executemany("INSERT INTO transcript_events VALUES (?, ?, ?, ?, ?, ?)", rows)
            else:
                connection.executemany("INSERT INTO transcript_events VALUES (?, ?, ?, ?)",
                                       [(session_id, seq, json.dumps(event), created_ms)
                                        for seq, (session_id, event, created_ms) in enumerate(events, 1)])
            for session_id, model in (session_models or {}).items():
                created_ms = next(created for sid, _, created in events if sid == session_id)
                connection.execute("""INSERT INTO session_windows (session_id, session_key, session_scope, created_at,
                    updated_at, session_entry_provenance, acp_owned, started_at, model)
                    VALUES (?, ?, 'local', ?, ?, 1, 0, ?, ?)""",
                                   (session_id, f"session:{session_id}", created_ms, created_ms, created_ms, model))
            if fts_event is not None:
                connection.execute("INSERT INTO session_transcript_fts VALUES (?)", (json.dumps(fts_event),))
            connection.commit()

    def write_jsonl(self, path, session_id, events):
        path.parent.mkdir(parents=True, exist_ok=True)
        rows = [{"type": "session", "id": session_id, "timestamp": NOW.isoformat()}] + events
        path.write_text("".join(json.dumps(row) + "\n" for row in rows), encoding="utf-8")


class OpenClawTaskTests(OpenClawBase):
    def sqlite_entries(self):
        return [entry for entry in self.cached().files.values() if entry.get("kind") == "sqlite"]

    def test_prefers_new_database_and_accepts_current_statuses(self):
        root = Path(self.work) / "db # % folder"
        os.environ["OPENCLAW_STATE_DIR"] = str(root)
        state_db, legacy_db = root / "state" / "openclaw.sqlite", root / "tasks" / "runs.sqlite"
        self.create_database(state_db, millis(NOW), ["succeeded", "success", "completed", "FAILED", "error"])
        self.create_database(legacy_db, millis(NOW), ["completed"])
        today = self.scan()["ranges"]["today"]
        self.assertEqual(openclaw.task_database(openclaw.database_candidates(str(root))), str(state_db))
        self.assertEqual((today["tasks"], today["completed"], today["failed"]), (5, 3, 2))

    def test_falls_back_when_new_database_is_missing_or_has_no_task_table(self):
        self.create_database(self.state_db, millis(NOW), [], with_tasks=False)
        self.create_database(self.legacy_db, millis(NOW), ["completed", "failed"])
        today = self.scan()["ranges"]["today"]
        self.assertEqual(openclaw.task_database(openclaw.database_candidates(str(self.root))), str(self.legacy_db))
        self.assertEqual((today["tasks"], today["completed"], today["failed"]), (2, 1, 1))

    def test_falls_back_when_new_task_table_has_an_incompatible_schema(self):
        self.state_db.parent.mkdir(parents=True)
        with closing(sqlite3.connect(self.state_db)) as connection:
            connection.execute("CREATE TABLE task_runs (run_id TEXT PRIMARY KEY)")
            connection.commit()
        self.create_database(self.legacy_db, millis(NOW), ["success"])
        result = self.scan()
        self.assertEqual(openclaw.task_database(openclaw.database_candidates(str(self.root))), str(self.legacy_db))
        self.assertEqual(result["ranges"]["today"]["completed"], 1)

    def test_does_not_reuse_legacy_counts_when_new_database_read_fails(self):
        self.create_database(self.legacy_db, millis(NOW), ["completed"])
        self.assertEqual(self.scan()["ranges"]["today"]["tasks"], 1)
        self.create_database(self.state_db, millis(NOW), ["succeeded", "succeeded"])
        with mock.patch.object(openclaw, "read_tasks", side_effect=sqlite3.OperationalError):
            result = self.scan()
        # 新库读失败：不拿旧库留下的数顶上
        self.assertEqual(result["ranges"]["today"]["tasks"], 0)

    def test_discovers_relative_agent_database_and_reads_only_transcript_usage(self):
        created_ms = millis(NOW - timedelta(days=1))
        usage = {"input": 0, "output": 0, "cacheRead": 40, "cacheWrite": 3, "reasoningTokens": 7,
                 "totalTokens": 50, "cost": {"total": 0.75}}
        assistant = usage_event("event-usage", NOW, usage)
        user_decoy = usage_event("event-user", NOW, {"input": 9_999, "output": 9_999, "cost": {"total": 99}},
                                 role="user")
        no_usage = {"type": "message", "id": "event-no-usage", "timestamp": NOW.isoformat(),
                    "message": {"role": "assistant"}}
        fts_decoy = usage_event("fts-decoy", NOW, {"input": 8_888, "output": 8_888, "cost": {"total": 88}})
        self.create_database(self.state_db, millis(NOW), ["completed"])
        relative = os.path.relpath(self.agent_db, self.root)
        self.add_agent_registry(self.state_db, [relative, relative])
        self.create_agent_database(
            self.agent_db,
            [("session-sqlite", assistant, created_ms), ("session-sqlite", user_decoy, created_ms),
             ("session-sqlite", no_usage, created_ms)],
            {"session-sqlite": "vendor/example-session-model"}, fts_event=fts_decoy)
        self.write_jsonl(self.sessions_dir.parent / "sessions" / "ignored.trajectory.jsonl",
                         "trajectory-session", [fts_decoy])

        result = self.scan()
        today = result["ranges"]["today"]
        self.assertEqual(today["tasks"], 1)
        self.assertEqual((today["in"], today["out"], today["cr"], today["cw"], today["reason"]), (0, 0, 40, 3, 7))
        self.assertAlmostEqual(today["cost"], 0.75)
        self.assertEqual(today["sessions"], 1)
        self.assertIn(self.book.identity("vendor/example-session-model"), result["days"][TODAY]["models"])
        # 登记了两次的同一个库只读一份
        self.assertEqual(len(self.sqlite_entries()), 1)

    def test_response_model_precedes_message_model_and_unknown_stays_unknown(self):
        self.create_database(self.state_db, millis(NOW), [], with_tasks=False)
        self.add_agent_registry(self.state_db, [os.path.relpath(self.agent_db, self.root)])
        base = {"input": 5, "output": 2, "cacheRead": 0, "cacheWrite": 0, "reasoningTokens": 0,
                "totalTokens": 7, "cost": {"total": 0}}
        self.create_agent_database(self.agent_db, [
            ("session-response", usage_event("event-response", NOW, base, model="vendor/example-message-model",
                                             response_model="vendor/example-response-model"), millis(NOW)),
            ("session-unknown", usage_event("event-unknown", NOW, base), millis(NOW))])
        models = self.scan()["days"][TODAY]["models"]
        self.assertIn(self.book.identity("vendor/example-response-model"), models)
        self.assertNotIn(self.book.identity("vendor/example-message-model"), models)
        self.assertIn("unknown", models)

    def test_relative_agent_path_uses_openclaw_root_when_registry_is_overridden(self):
        registry = Path(self.work) / "registry-copy.sqlite"
        os.environ["TOKEI_OPENCLAW_DB"] = str(registry)
        self.create_database(registry, millis(NOW), [], with_tasks=False)
        self.add_agent_registry(registry, ["agents/example-agent/agent/openclaw-agent.sqlite"])
        event = usage_event("event-custom-root", NOW, {"input": 9, "output": 0, "totalTokens": 9, "cost": {"total": 0}})
        self.create_agent_database(self.agent_db, [("session-custom-root", event, millis(NOW))])
        self.assertEqual(self.scan()["ranges"]["today"]["in"], 9)

    def test_reasoning_tokens_are_output_subset_for_totals_hours_and_cost(self):
        book = PriceBook(catalog={"models": {"vendor/example-priced": {
            "in": 1.0, "out": 2.0, "cache_read": 3.0, "cache_write": 4.0}}}, overrides={}, official={})
        event = usage_event("event-priced", NOW, {"input": 10, "output": 20, "reasoningTokens": 5, "totalTokens": 30,
                                                  "cost": {"total": 0}}, model="vendor/example-priced")
        record = openclaw.usage_record(event, book)
        self.assertEqual(record["reason"], 5)
        # 缺成本时按价格表估：推理已含在输出里，不另外加
        self.assertAlmostEqual(record["cost"], (10 * 1.0 + 20 * 2.0) / 1_000_000, places=12)

        self.create_database(self.state_db, millis(NOW), [], with_tasks=False)
        self.add_agent_registry(self.state_db, [os.path.relpath(self.agent_db, self.root)])
        self.create_agent_database(self.agent_db, [("session-priced", event, millis(NOW))])
        result = self.scan(book)
        day = result["days"][TODAY]
        self.assertEqual(day["hours"][NOW.hour], 30)
        inputs = Inputs({"openclaw": result}, {}, {}, date(2026, 12, 15))
        report = daily.build_daily_costs(inputs, "30d")
        review = wrapped.build_wrapped(inputs, "30d")
        self.assertEqual(report["daily"][0]["tokens"], 30)
        self.assertEqual(report["models"][0]["tokens"], 30)
        self.assertEqual(review["total_tokens"], 30)
        self.assertEqual(review["top_model"]["tokens"], 30)

    def test_openclaw_state_dir_controls_defaults_and_relative_registry_paths(self):
        fixture = Path(self.work)
        home = Path(self.home)
        cases = (("default", None, home / ".openclaw"),
                 ("absolute", str(fixture / "absolute-state"), fixture / "absolute-state"),
                 ("tilde", "~/tilde-state", home / "tilde-state"))
        for name, configured, state_root in cases:
            with self.subTest(name):
                registry_db = fixture / f"{name}-registry.sqlite"
                relative_agent_db = Path("agents/example-agent/agent/openclaw-agent.sqlite")
                agent_db = state_root / relative_agent_db
                self.create_database(registry_db, 1_700_000_000_000, [], with_tasks=False)
                self.add_agent_registry(registry_db, [str(relative_agent_db)])
                self.create_agent_database(agent_db, [])
                environment = {"TOKEI_OPENCLAW_DB": str(registry_db)}
                if configured is not None:
                    environment["OPENCLAW_STATE_DIR"] = configured
                with mock.patch.dict(os.environ, environment):
                    if configured is None:
                        os.environ.pop("OPENCLAW_STATE_DIR", None)
                    state = openclaw.state_dir()
                    candidates = openclaw.database_candidates(state)
                    registry_ok, found = openclaw.agent_databases(candidates, state)
                self.assertEqual(state, str(state_root))
                self.assertEqual(candidates, [str(registry_db)])   # 状态目录里没有别的库
                self.assertEqual((registry_ok, found), (True, [str(agent_db.resolve())]))
                # 默认位置：全局库在 state/，任务库在 tasks/
                with mock.patch.dict(os.environ, {"OPENCLAW_STATE_DIR": str(state_root)}):
                    os.environ.pop("TOKEI_OPENCLAW_DB", None)
                    self.create_database(state_root / "state" / "openclaw.sqlite", 1, [], with_tasks=False)
                    self.create_database(state_root / "tasks" / "runs.sqlite", 1, [], with_tasks=False)
                    self.assertEqual(openclaw.database_candidates(openclaw.state_dir()),
                                     [str(state_root / "state" / "openclaw.sqlite"),
                                      str(state_root / "tasks" / "runs.sqlite")])

    def test_openclaw_card_treats_reasoning_as_output_detail(self):
        root = Path(__file__).resolve().parents[1]
        panel = "\n".join(p.read_text(encoding="utf-8")
                          for p in sorted((root / "Tokei" / "Sources" / "Tokei").glob("PanelView*.swift")))
        start = panel.index("func openclawBlock(")
        block = panel[start:panel.index("// MARK:", start)]
        self.assertIn("r.in + r.out + r.cr + r.cw", block)
        self.assertNotIn("CostHeadline(value: Fmt.human(r.in + r.out + r.cr + r.cw + r.reason)", block)
        self.assertIn("reasonIncludedInOutput: true", block)

    def test_sqlite_and_jsonl_choose_one_copy_per_session(self):
        self.create_database(self.state_db, millis(NOW), [], with_tasks=False)
        self.add_agent_registry(self.state_db, [os.path.relpath(self.agent_db, self.root)])
        flat = {"cacheRead": 0, "cacheWrite": 0, "reasoningTokens": 0, "cost": {"total": 0}}
        shared = usage_event("event-shared", NOW, dict(flat, input=10, output=0, totalTokens=10),
                             model="vendor/example-model")
        unique = usage_event("event-unique", NOW, dict(flat, input=7, output=0, totalTokens=7),
                             model="vendor/example-model")
        trajectory = usage_event("event-trajectory", NOW, dict(flat, input=1_000, output=0, totalTokens=1_000))
        self.create_agent_database(self.agent_db, [("session-shared", shared, millis(NOW))])
        self.write_jsonl(self.sessions_dir / "session-shared.jsonl", "session-shared", [shared])
        self.write_jsonl(self.sessions_dir / "archived-copy.jsonl", "session-shared", [shared])
        self.write_jsonl(self.sessions_dir / "session-unique.jsonl", "session-unique", [unique])
        self.write_jsonl(self.sessions_dir / "session-unique.trajectory.jsonl", "session-unique", [trajectory])
        today = self.scan()["ranges"]["today"]
        self.assertEqual(today["in"], 17)
        self.assertEqual(today["sessions"], 2)

    def test_agent_wal_change_invalidates_cached_usage(self):
        self.create_database(self.state_db, millis(NOW), [], with_tasks=False)
        self.add_agent_registry(self.state_db, [os.path.relpath(self.agent_db, self.root)])
        first = usage_event("event-first", NOW, {"input": 3, "output": 0, "totalTokens": 3, "cost": {"total": 0}})
        second = usage_event("event-second", NOW, {"input": 4, "output": 0, "totalTokens": 4, "cost": {"total": 0}})
        self.create_agent_database(self.agent_db, [("session-wal", first, millis(NOW))])
        initial = self.scan()
        connection = sqlite3.connect(self.agent_db)
        try:
            connection.execute("PRAGMA journal_mode=WAL")
            connection.execute("PRAGMA wal_autocheckpoint=0")
            connection.execute("INSERT INTO transcript_events VALUES (?, ?, ?, ?)",
                               ("session-wal", 2, json.dumps(second), millis(NOW)))
            connection.commit()
            self.assertTrue(Path(str(self.agent_db) + "-wal").exists())
            refreshed = self.scan()
        finally:
            connection.close()
        self.assertEqual(initial["ranges"]["today"]["in"], 3)
        self.assertEqual(refreshed["ranges"]["today"]["in"], 7)
        self.assertIn("-wal", self.sqlite_entries()[0]["sig"])

    def test_legacy_jsonl_remains_supported_without_registry(self):
        event = usage_event("legacy-event", NOW, {"input": 2, "output": 3, "cacheRead": 4, "cacheWrite": 5,
                                                  "reasoningTokens": 6, "totalTokens": 20, "cost": {"total": 0.2}},
                            model="vendor/example-legacy-model")
        self.write_jsonl(self.sessions_dir / "legacy.jsonl", "legacy-session", [event])
        today = self.scan()["ranges"]["today"]
        self.assertEqual((today["in"], today["out"], today["cr"], today["cw"], today["reason"]), (2, 3, 4, 5, 6))
        self.assertEqual(today["sessions"], 1)
        self.assertAlmostEqual(today["cost"], 0.2)

    def test_new_openclaw_ledger_version_can_replace_old_duplicate_high_water(self):
        old = {"in": 100, "out": 20, "cr": 0, "cw": 0, "reason": 0, "cost": 1.0, "models": {}, "hours": [0] * 24}
        new = {"in": 10, "out": 2, "cr": 0, "cw": 0, "reason": 1, "cost": 0.1, "models": {}, "hours": [0] * 24,
               "_ledger_version": openclaw.LEDGER_VERSION}
        book = ledger.Ledger(os.path.join(self.work, "ledger.json"), today=date(2026, 12, 15)).open()
        book.reconcile("openclaw", {TODAY: old})
        merged = book.reconcile("openclaw", {TODAY: new})
        self.assertEqual(merged[TODAY]["in"], 10)
        self.assertEqual(merged[TODAY]["reason"], 1)


@unittest.skipIf(_stdlib_zstd is None and _zstandard is None, "no zstd encoder available")
class OpenClawZstdTests(OpenClawBase):
    def zstd_fixture(self, events, session_models=None):
        self.create_database(self.state_db, millis(NOW), ["completed"])
        self.add_agent_registry(self.state_db, [os.path.relpath(self.agent_db, self.root)])
        self.create_agent_database(self.agent_db, events, session_models, zstd=True)

    def plain_usage(self, event_id, **fields):
        usage = {"input": 120, "output": 30, "cacheRead": 0, "cacheWrite": 0, "reasoningTokens": 0,
                 "totalTokens": 150, "cost": {"total": 0.75}}
        usage.update(fields)
        return usage_event(event_id, NOW, usage)

    def test_reads_zstd_stored_transcript_events(self):
        """event_json 为 NULL 时正文在 event_zstd，用量事件不能被丢弃。"""
        usage = {"input": 120, "output": 30, "cacheRead": 40, "cacheWrite": 0, "reasoningTokens": 7,
                 "totalTokens": 190, "cost": {"total": 0.75}}
        self.zstd_fixture([("session-zstd", usage_event("zstd-usage", NOW, usage), millis(NOW - timedelta(days=1)))],
                          {"session-zstd": "vendor/zstd-session-model"})
        today = self.scan()["ranges"]["today"]
        self.assertEqual((today["in"], today["out"], today["cr"], today["cw"], today["reason"]), (120, 30, 40, 0, 7))
        self.assertAlmostEqual(today["cost"], 0.75)
        self.assertEqual(today["sessions"], 1)

    def test_mixed_json_and_zstd_events_are_deduplicated(self):
        """两种存储并存时按事件 id 去重，不会把同一事件算两次。"""
        small = {"input": 100, "output": 10, "cacheRead": 0, "cacheWrite": 0, "reasoningTokens": 0,
                 "totalTokens": 110, "cost": {"total": 0.1}}
        large = {"input": 500, "output": 50, "cacheRead": 0, "cacheWrite": 0, "reasoningTokens": 0,
                 "totalTokens": 550, "cost": {"total": 0.5}}
        created = millis(NOW - timedelta(days=1))
        self.zstd_fixture([("session-mixed", usage_event("evt-json", NOW, small), created),
                           ("session-mixed", usage_event("evt-zstd", NOW, large), created),
                           ("session-mixed", usage_event("evt-json", NOW, large), created)])
        today = self.scan()["ranges"]["today"]
        # evt-json(100) 只计一次（重复行被 id 去重），加 evt-zstd(500)
        self.assertEqual((today["in"], today["out"]), (600, 60))

    def test_zstd_events_skipped_when_dependency_missing(self):
        """没有解码器时安全降级：不报错，只是读不到压缩事件。"""
        self.zstd_fixture([("session-zstd", self.plain_usage("zstd-usage"), millis(NOW - timedelta(days=1)))])
        with mock.patch.object(openclaw, "_zstd_module", return_value=None):
            today = self.scan()["ranges"]["today"]
        self.assertEqual((today["in"], today["out"]), (0, 0))

    def test_parser_version_bump_rescans_stale_cached_sessions(self):
        """上一版口径写下的缓存（版本号落后）必须被重扫，才能补回压缩事件。"""
        self.zstd_fixture([("session-zstd", self.plain_usage("zstd-usage"), millis(NOW - timedelta(days=1)))])
        key = "sqlite:" + os.path.realpath(self.agent_db)
        stale = ToolCache(openclaw.TOOL, openclaw.RULES_VERSION - 1, self.cache, valid_entry=openclaw.valid_entry).load()
        stale.put(key, {"kind": "sqlite", "sig": "stale-signature", "sessions": {}})
        stale.save()
        today = self.scan()["ranges"]["today"]
        self.assertEqual((today["in"], today["out"]), (120, 30))
        self.assertNotEqual(ToolCache(openclaw.TOOL, openclaw.RULES_VERSION, self.cache,
                                      valid_entry=openclaw.valid_entry).load().files[key]["sig"], "stale-signature")

    def test_decoder_recovery_rescans_unchanged_database(self):
        """进程里新装上解码器后，没变过的库也要重读，把之前跳过的压缩事件补回来。"""
        if _stdlib_zstd is None:
            self.skipTest("fixture requires Python 3.14 stdlib zstd")
        self.zstd_fixture([("recovery-session", self.plain_usage("decoder-recovery", cost={"total": 0.25}), millis(NOW))])
        key = "sqlite:" + os.path.realpath(self.agent_db)
        with mock.patch.object(openclaw, "_zstd_module", return_value=None):
            initial = self.scan()
        self.assertEqual(initial["ranges"]["today"]["in"], 0)
        no_decoder_sig = self.cached().files[key]["sig"]

        recovered = self.scan()
        self.assertEqual((recovered["ranges"]["today"]["in"], recovered["ranges"]["today"]["out"]), (120, 30))
        self.assertEqual(recovered["ranges"]["today"]["sessions"], 1)
        self.assertNotEqual(self.cached().files[key]["sig"], no_decoder_sig)
        # 之后同样的库不再重读
        with mock.patch.object(openclaw, "read_agent_database",
                               side_effect=AssertionError("rescanned")):
            self.assertEqual(self.scan()["ranges"]["today"]["in"], 120)


class OpenClawDecoderTests(unittest.TestCase):
    def test_zstd_decoder_rejects_non_zstd_input(self):
        """只接受 zstd 魔数开头的 BLOB，其余一律返回 None。"""
        for blob in (b"not-zstd", b"", None, "a string"):
            self.assertIsNone(openclaw.inflate(blob))


if __name__ == "__main__":
    unittest.main()
