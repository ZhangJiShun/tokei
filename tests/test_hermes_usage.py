"""Hermes 采集（新采集器 collector.tools.hermes）：现造 state.db，覆盖只有会话表、v22 明细表、迁移到一半和新旧重复行。"""

import os
import sqlite3
import sys
import unittest
from pathlib import Path

_HERE = os.path.dirname(os.path.abspath(__file__))
for _path in (os.path.join(_HERE, "collector"), os.path.dirname(_HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)

from collector.tools import hermes  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402
from datetime import datetime  # noqa: E402


SESSION_SCHEMA = """
CREATE TABLE sessions (
    id TEXT PRIMARY KEY,
    model TEXT,
    started_at REAL,
    input_tokens INTEGER DEFAULT 0,
    output_tokens INTEGER DEFAULT 0,
    cache_read_tokens INTEGER DEFAULT 0,
    cache_write_tokens INTEGER DEFAULT 0,
    reasoning_tokens INTEGER DEFAULT 0,
    estimated_cost_usd REAL,
    actual_cost_usd REAL
)
"""

USAGE_SCHEMA = """
CREATE TABLE {table} (
    session_id TEXT NOT NULL,
    model TEXT NOT NULL,
    billing_provider TEXT NOT NULL DEFAULT '',
    billing_base_url TEXT NOT NULL DEFAULT '',
    billing_mode TEXT NOT NULL DEFAULT '',
    task TEXT DEFAULT '',
    input_tokens INTEGER NOT NULL DEFAULT 0,
    output_tokens INTEGER NOT NULL DEFAULT 0,
    cache_read_tokens INTEGER NOT NULL DEFAULT 0,
    cache_write_tokens INTEGER NOT NULL DEFAULT 0,
    reasoning_tokens INTEGER NOT NULL DEFAULT 0,
    estimated_cost_usd REAL NOT NULL DEFAULT 0,
    actual_cost_usd REAL,
    first_seen REAL,
    last_seen REAL
)
"""


class HermesUsageTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.timestamp = datetime(2026, 12, 15, 9, 0).astimezone().timestamp()

    def hermes_dir(self):
        folder = self.path(".hermes")
        os.makedirs(folder, exist_ok=True)
        return folder

    def scan(self, db_path):
        self.assertEqual(hermes.databases(), [str(db_path)])
        return hermes.scan(self.book, self.ranges, cache_dir=self.cache)["ranges"]

    @staticmethod
    def models(usage):
        return {row["model_id"]: row for row in usage["models"]}

    def test_sessions_only_database_keeps_legacy_behavior(self):
        tmp = self.hermes_dir()
        db_path = Path(tmp) / "state.db"
        connection = sqlite3.connect(db_path)
        connection.execute(SESSION_SCHEMA)
        connection.execute(
            "INSERT INTO sessions VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            ("legacy", "legacy-model", self.timestamp, 100, 20, 30, 4, 5, 1.25, None),
        )
        connection.commit()
        connection.close()

        ranges = self.scan(db_path)

        self.assertEqual(ranges["today"]["in"], 100)
        self.assertEqual(ranges["today"]["out"], 20)
        self.assertEqual(ranges["today"]["cr"], 30)
        self.assertEqual(ranges["today"]["reason"], 5)
        self.assertEqual(ranges["today"]["sessions"], 1)
        self.assertEqual(ranges["today"]["cost"], 1.25)

    def test_v22_usage_includes_auxiliary_tasks_without_double_counting_main(self):
        tmp = self.hermes_dir()
        db_path = Path(tmp) / "state.db"
        connection = sqlite3.connect(db_path)
        connection.execute(SESSION_SCHEMA)
        connection.execute(USAGE_SCHEMA.format(table="session_model_usage"))
        connection.execute(
            "INSERT INTO sessions VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            ("active", "main-model", self.timestamp, 100, 20, 0, 0, 3, 1.25, None),
        )
        connection.executemany(
            """INSERT INTO session_model_usage
               (session_id, model, task, input_tokens, output_tokens, reasoning_tokens,
                first_seen, last_seen)
               VALUES (?, ?, ?, ?, ?, ?, ?, ?)""",
            [
                ("active", "main-model", "", 100, 20, 3, self.timestamp, self.timestamp),
                ("active", "helper-model", "approval", 12, 4, 0, self.timestamp, self.timestamp),
                ("active", "helper-model", "title_generation", 8, 1, 0, self.timestamp, self.timestamp),
            ],
        )
        connection.commit()
        connection.close()

        ranges = self.scan(db_path)

        self.assertEqual(ranges["today"]["in"], 120)
        self.assertEqual(ranges["today"]["out"], 25)
        self.assertEqual(ranges["today"]["reason"], 3)
        self.assertEqual(ranges["today"]["sessions"], 1)
        self.assertEqual(ranges["today"]["cost"], 1.25)
        rows = self.models(ranges["today"])
        self.assertEqual(rows["main-model"]["in"], 100)
        self.assertEqual(rows["helper-model"]["in"], 20)

    def test_partial_v22_migration_merges_legacy_orphans_and_current_usage(self):
        tmp = self.hermes_dir()
        db_path = Path(tmp) / "state.db"
        connection = sqlite3.connect(db_path)
        connection.execute(SESSION_SCHEMA)
        connection.execute(USAGE_SCHEMA.format(table="session_model_usage_v21"))
        connection.execute(USAGE_SCHEMA.format(table="session_model_usage"))
        connection.executemany(
            "INSERT INTO sessions VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            [
                ("legacy-valid", "legacy", self.timestamp, 100, 10, 0, 0, 0, 0, None),
                ("current", "current", self.timestamp, 200, 20, 0, 0, 0, 0, None),
            ],
        )
        connection.executemany(
            """INSERT INTO session_model_usage_v21
               (session_id, model, task, input_tokens, output_tokens, first_seen, last_seen)
               VALUES (?, ?, '', ?, ?, ?, ?)""",
            [
                ("legacy-valid", "legacy", 100, 10, self.timestamp, self.timestamp),
                ("deleted-history", "old-model", 300, 30, self.timestamp, self.timestamp),
            ],
        )
        connection.executemany(
            """INSERT INTO session_model_usage
               (session_id, model, task, input_tokens, output_tokens, first_seen, last_seen)
               VALUES (?, ?, ?, ?, ?, ?, ?)""",
            [
                ("current", "current", "", 200, 20, self.timestamp, self.timestamp),
                ("current", "helper", "approval", 10, 2, self.timestamp, self.timestamp),
            ],
        )
        connection.commit()
        connection.close()

        ranges = self.scan(db_path)

        self.assertEqual(ranges["today"]["in"], 610)
        self.assertEqual(ranges["today"]["out"], 62)
        self.assertEqual(ranges["today"]["sessions"], 2)

    def test_duplicate_legacy_and_current_rows_use_larger_cumulative_record(self):
        tmp = self.hermes_dir()
        db_path = Path(tmp) / "state.db"
        connection = sqlite3.connect(db_path)
        connection.execute(SESSION_SCHEMA)
        connection.execute(USAGE_SCHEMA.format(table="session_model_usage_v21"))
        connection.execute(USAGE_SCHEMA.format(table="session_model_usage"))
        connection.execute(
            "INSERT INTO sessions VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            ("same", "model", self.timestamp, 120, 12, 0, 0, 0, 0, None),
        )
        for table, inp, out in (
            ("session_model_usage_v21", 100, 10),
            ("session_model_usage", 120, 12),
        ):
            connection.execute(
                f"""INSERT INTO {table}
                    (session_id, model, task, input_tokens, output_tokens, first_seen, last_seen)
                    VALUES (?, ?, '', ?, ?, ?, ?)""",
                ("same", "model", inp, out, self.timestamp, self.timestamp),
            )
        connection.commit()
        connection.close()

        ranges = self.scan(db_path)

        self.assertEqual(ranges["today"]["in"], 120)
        self.assertEqual(ranges["today"]["out"], 12)
        self.assertEqual(ranges["today"]["sessions"], 1)


if __name__ == "__main__":
    unittest.main()
