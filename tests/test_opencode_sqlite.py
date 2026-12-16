"""OpenCode 采集（新采集器 collector.tools.opencode）：SQLite 库优先于旧 JSON、零成本回退估价、库签名跟 -wal、V2 表。"""

import json
import os
import sqlite3
import sys
import unittest
from datetime import date, datetime
from unittest import mock

_HERE = os.path.dirname(os.path.abspath(__file__))
for _path in (os.path.join(_HERE, "collector"), os.path.dirname(_HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)

from collector.commands import daily, wrapped  # noqa: E402
from collector.commands.inputs import Inputs  # noqa: E402
from collector.core.cache import ToolCache  # noqa: E402
from collector.core.pricing import PriceBook  # noqa: E402
from collector.tools import _shared, hermes, openclaw, opencode  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402

CREATED = int(datetime(2026, 12, 15, 9, 0).astimezone().timestamp() * 1000)
MESSAGE_TABLE = "CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT)"


def assistant(message_id, session_id, created, input_tokens, output_tokens=0,
              cost=0.25, model_id="claude-sonnet-4.6"):
    return {
        "id": message_id,
        "sessionID": session_id,
        "role": "assistant",
        "modelID": model_id,
        "time": {"created": created},
        "tokens": {
            "input": input_tokens,
            "output": output_tokens,
            "reasoning": 3,
            "cache": {"read": 4, "write": 5},
        },
        "cost": cost,
    }


class OpenCodeSqliteTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.root = self.path(".local", "share", "opencode")
        os.makedirs(self.root)
        self.db_path = os.path.join(self.root, "opencode.db")

    def make_db(self, rows):
        connection = sqlite3.connect(self.db_path)
        connection.execute(MESSAGE_TABLE)
        for message in rows:
            connection.execute("INSERT INTO message VALUES (?, ?, ?, ?)",
                               (message["id"], message["sessionID"], CREATED, json.dumps(message)))
        connection.commit()
        connection.close()

    def scan(self):
        return opencode.scan(self.book, self.ranges, cache_dir=self.cache)

    def test_database_is_cached_and_preferred_over_duplicate_legacy_json(self):
        self.make_db([assistant("msg-db", "ses-db", CREATED, 100, 10)])
        legacy = os.path.join(self.root, "storage", "message", "ses_legacy")
        os.makedirs(legacy)
        for name, message in (("msg_db.json", assistant("msg-db", "ses-legacy", CREATED, 999, 99)),
                              ("msg_file.json", assistant("msg-file", "ses-legacy", CREATED, 50, 5))):
            with open(os.path.join(legacy, name), "w", encoding="utf-8") as handle:
                json.dump(message, handle)
        result = self.scan()
        with mock.patch.object(opencode, "read_database", side_effect=AssertionError("unchanged SQLite database was rescanned")):
            cached = self.scan()

        usage = result["ranges"]["all"]
        self.assertEqual((usage["in"], usage["out"], usage["cr"], usage["cw"], usage["reason"]), (150, 15, 8, 10, 6))
        self.assertEqual(usage["cost"], 0.5)
        self.assertEqual(result["days"]["2026-12-15"]["sessions"], ["ses-db", "ses-legacy"])
        self.assertEqual(cached["ranges"]["all"]["in"], 150)
        inputs = Inputs({"opencode": result}, {}, {}, date(2026, 12, 15))
        report = daily.build_daily_costs(inputs, "30d")
        self.assertEqual(len(report["daily"]), 1)
        self.assertEqual(report["daily"][0]["tokens"], 189)
        review = wrapped.build_wrapped(inputs, "30d")
        self.assertEqual(review["total_tokens"], 189)
        self.assertEqual(sum(review["hours"]), 189)

    def test_zero_cost_uses_pricing_fallback_and_refreshes_old_cache(self):
        # GLM-5.2 还没有公开价：按价目表里等价的 GLM-5.1 估
        self.book = PriceBook(catalog={"models": {"z-ai/glm-5.1": {"in": 1.0, "out": 3.2, "cache_read": 0.2,
                                                                    "cache_write": 0.0}}}, overrides={}, official={})
        self.make_db([assistant("msg-zero-cost", "ses-zero-cost", CREATED, 1_000_000, 100_000, cost=0,
                                model_id="glm-5.2")])
        # 缓存里躺着旧口径（签名对不上）的条目：必须重读并按现价估算
        stale = ToolCache(opencode.TOOL, opencode.RULES_VERSION, self.cache, valid_entry=opencode.valid_entry).load()
        stale.put(os.path.realpath(self.db_path), {"sig": "old", "days": {}, "ids": []})
        stale.save()
        result = self.scan()
        with mock.patch.object(opencode, "read_database", side_effect=AssertionError("repriced OpenCode cache was rescanned")):
            cached = self.scan()
        price = self.book.price(self.book.pricing_id("glm-5.2"))
        expected = (1_000_000 / 1e6 * price["in"] + (100_000 + 3) / 1e6 * price["out"]
                    + 4 / 1e6 * price["cache_read"] + 5 / 1e6 * price["cache_write"])
        self.assertGreater(expected, 0)
        self.assertAlmostEqual(result["ranges"]["all"]["cost"], expected, places=6)
        self.assertAlmostEqual(cached["ranges"]["all"]["cost"], expected, places=6)

    def test_signature_tracks_wal_changes(self):
        path = self.path("usage.db")
        with open(path, "wb") as handle:
            handle.write(b"db")
        first = _shared.sqlite_signature(path)
        with open(path + "-wal", "wb") as handle:
            handle.write(b"wal-1")
        second = _shared.sqlite_signature(path)
        with open(path + "-wal", "wb") as handle:
            handle.write(b"wal-2-longer")
        third = _shared.sqlite_signature(path)
        self.assertNotEqual(first, second)
        self.assertNotEqual(second, third)

    def test_signature_ignores_shm_metadata_changes(self):
        path = self.path("usage.db")
        with open(path, "wb") as handle:
            handle.write(b"db")
        first = _shared.sqlite_signature(path)
        with open(path + "-shm", "wb") as handle:
            handle.write(b"shm-1")
        second = _shared.sqlite_signature(path)
        with open(path + "-shm", "wb") as handle:
            handle.write(b"shm-2-longer")
        third = _shared.sqlite_signature(path)
        self.assertEqual(first, second)
        self.assertEqual(second, third)

    def test_hermes_cache_is_invalidated_by_wal_changes(self):
        db_path = self.path(".hermes", "state.db")
        os.makedirs(os.path.dirname(db_path))
        with open(db_path, "wb") as handle:
            handle.write(b"db")
        with mock.patch.object(hermes, "read_database", return_value={}) as read:
            hermes.scan(self.book, self.ranges, cache_dir=self.cache)
            hermes.scan(self.book, self.ranges, cache_dir=self.cache)
            self.assertEqual(read.call_count, 1)
            with open(db_path + "-wal", "wb") as handle:
                handle.write(b"new-wal-data")
            hermes.scan(self.book, self.ranges, cache_dir=self.cache)
            self.assertEqual(read.call_count, 2)

    def test_openclaw_task_cache_reads_new_wal_rows(self):
        db_path = self.path("runs.sqlite")
        connection = sqlite3.connect(db_path)
        connection.execute("PRAGMA journal_mode=WAL")
        connection.execute("CREATE TABLE task_runs (created_at INTEGER, status TEXT)")
        connection.execute("INSERT INTO task_runs VALUES (?, ?)", (CREATED, "completed"))
        connection.commit()
        os.environ["TOKEI_OPENCLAW_DB"] = db_path
        first = openclaw.scan(self.book, self.ranges, cache_dir=self.cache)
        connection.execute("INSERT INTO task_runs VALUES (?, ?)", (CREATED, "failed"))
        connection.commit()
        second = openclaw.scan(self.book, self.ranges, cache_dir=self.cache)
        connection.close()
        self.assertEqual(first["ranges"]["all"]["tasks"], 1)
        self.assertEqual(second["ranges"]["all"]["tasks"], 2)
        self.assertEqual(second["ranges"]["all"]["failed"], 1)


class OpenCodeV2Tests(CollectorTestCase):
    """OpenCode 新版把消息写进 session_message：角色在行的 type 列，模型是
    {id, providerID} 引用。迁移过来的历史两张表都有，消息 ID 相同。"""

    def v2_assistant(self, created, input_tokens, model="claude-sonnet-4.6", provider="anthropic"):
        return {
            "type": "assistant", "agent": "build",
            "model": {"id": model, "providerID": provider},
            "content": [], "cost": 0.25,
            "tokens": {"input": input_tokens, "output": 10, "reasoning": 3,
                       "cache": {"read": 4, "write": 5}},
            "time": {"created": created},
        }

    def database(self, v1=(), v2=(), sessions=(), name="opencode.db"):
        path = self.path(name)
        connection = sqlite3.connect(path)
        connection.execute("CREATE TABLE session (id TEXT PRIMARY KEY, directory TEXT)")
        connection.execute(MESSAGE_TABLE)
        connection.execute(
            "CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT, type TEXT, "
            "seq INTEGER, time_created INTEGER, time_updated INTEGER, data TEXT)")
        connection.executemany("INSERT INTO session VALUES (?, ?)", sessions)
        for message_id, session_id, created, data in v1:
            connection.execute("INSERT INTO message VALUES (?, ?, ?, ?)",
                               (message_id, session_id, created, json.dumps(data)))
        for seq, (message_id, session_id, kind, created, data) in enumerate(v2):
            connection.execute("INSERT INTO session_message VALUES (?, ?, ?, ?, ?, ?, ?)",
                               (message_id, session_id, kind, seq, created, created, json.dumps(data)))
        connection.commit()
        connection.close()
        return path

    def read(self, path):
        return opencode.read_database(path, self.book, with_projects=True)

    def test_new_sessions_written_only_to_v2_are_counted(self):
        created = CREATED
        path = self.database(v2=[
            ("msg-1", "ses-1", "user", created, {"type": "user", "text": "hi"}),
            ("msg-2", "ses-1", "assistant", created, self.v2_assistant(created, 100)),
        ], sessions=[("ses-1", "/work/tokei")])
        days, message_ids = self.read(path)
        day = next(iter(days.values()))
        self.assertEqual((day["in"], day["out"], day["cr"], day["cw"], day["reason"]), (100, 10, 4, 5, 3))
        self.assertEqual([row for row in day["models"]], ["claude-sonnet-4.6"])
        self.assertEqual(day["sessions"], ["ses-1"])
        self.assertEqual(list(day["projects"]), ["/work/tokei"])
        self.assertEqual(list(message_ids), ["msg-2"], "用户消息不计")

    def test_a_message_in_both_tables_counts_once_from_v2(self):
        created = CREATED
        path = self.database(
            v1=[("msg-old", "ses-1", created, assistant("msg-old", "ses-1", created, 999)),
                ("msg-v1-only", "ses-1", created, assistant("msg-v1-only", "ses-1", created, 7))],
            v2=[("msg-old", "ses-1", "assistant", created, self.v2_assistant(created, 100))])
        days, message_ids = self.read(path)
        day = next(iter(days.values()))
        self.assertEqual(day["in"], 107, "重叠的那条以 V2 为准，V1 只补 V2 没有的")
        self.assertEqual(sorted(message_ids), ["msg-old", "msg-v1-only"])

    def test_a_database_without_v2_tables_still_scans(self):
        """MiMoCode 等沿用 V1 结构的库不受影响。"""
        path = self.path("mimo.db")
        connection = sqlite3.connect(path)
        connection.execute(MESSAGE_TABLE)
        connection.execute("INSERT INTO message VALUES (?, ?, ?, ?)",
                           ("m", "s", CREATED, json.dumps(assistant("m", "s", CREATED, 42))))
        connection.commit()
        connection.close()
        days, _ = self.read(path)
        self.assertEqual(next(iter(days.values()))["in"], 42)


if __name__ == "__main__":
    unittest.main()
