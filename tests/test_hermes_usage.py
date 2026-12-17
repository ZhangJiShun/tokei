"""Hermes 采集（新采集器 collector.tools.hermes）：现造 state.db，覆盖只有会话表、v22 明细表、迁移到一半和新旧重复行。"""

import os, sqlite3, sys, unittest
import pathlib
Path = pathlib.Path

_HERE = os.path.dirname(os.path.abspath(__file__))
for _path in (os.path.join(_HERE, "collector"), os.path.dirname(_HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)

from collector.tools import hermes  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402
from datetime import datetime  # noqa: E402


SESSION_COLUMNS = ["id TEXT PRIMARY KEY", "model TEXT", "started_at REAL", "input_tokens INTEGER DEFAULT 0",
                   "output_tokens INTEGER DEFAULT 0", "cache_read_tokens INTEGER DEFAULT 0",
                   "cache_write_tokens INTEGER DEFAULT 0", "reasoning_tokens INTEGER DEFAULT 0",
                   "estimated_cost_usd REAL", "actual_cost_usd REAL"]
SESSION_SCHEMA = "CREATE TABLE sessions (%s)" % ", ".join(SESSION_COLUMNS)

USAGE_COLUMNS = ["session_id TEXT NOT NULL", "model TEXT NOT NULL", "billing_provider TEXT NOT NULL DEFAULT ''",
                 "billing_base_url TEXT NOT NULL DEFAULT ''", "billing_mode TEXT NOT NULL DEFAULT ''",
                 "task TEXT DEFAULT ''", "input_tokens INTEGER NOT NULL DEFAULT 0",
                 "output_tokens INTEGER NOT NULL DEFAULT 0", "cache_read_tokens INTEGER NOT NULL DEFAULT 0",
                 "cache_write_tokens INTEGER NOT NULL DEFAULT 0", "reasoning_tokens INTEGER NOT NULL DEFAULT 0",
                 "estimated_cost_usd REAL NOT NULL DEFAULT 0", "actual_cost_usd REAL", "first_seen REAL",
                 "last_seen REAL"]
USAGE_SCHEMA = "CREATE TABLE {table} (%s)" % ", ".join(USAGE_COLUMNS)


class HermesUsageTests(CollectorTestCase):
    def setUp(self) -> None:
        super().setUp()
        self.timestamp = datetime(2026, 12, 15, 9, 0).astimezone().timestamp()

    def hermes_dir(self):
        folder = self.path(".hermes")
        os.makedirs(folder, exist_ok=True)
        return folder

    def scan_ranges(self, db_path):
        self.assertEqual(hermes.databases(), [str(db_path)])  # 只应发现这一个库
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

        ranges = self.scan_ranges(db_path)

        today = ranges["today"]
        self.assertEqual([today[k] for k in ("in", "out", "cr", "reason", "sessions", "cost")],
                         [100, 20, 30, 5, 1, 1.25])

    def test_v22_detail_rows_add_helper_models_without_doubling_the_main_one(self):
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

        ranges = self.scan_ranges(db_path)

        today = ranges["today"]
        self.assertEqual([today[k] for k in ("in", "out", "reason", "sessions", "cost")],
                         [120, 25, 3, 1, 1.25])
        rows = self.models(ranges["today"])
        self.assertEqual(rows["main-model"]["in"], 100)
        self.assertEqual(rows["helper-model"]["in"], 20)

    def test_half_migrated_v22_merges_orphans_with_current_rows(self):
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

        ranges = self.scan_ranges(db_path)

        today = ranges["today"]
        self.assertEqual([today["in"], today["out"], today["sessions"]], [610, 62, 2])

    def test_same_session_in_old_and_new_tables_takes_the_larger_cumulative_row(self):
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
            insert = ("INSERT INTO %s (session_id, model, task, input_tokens, output_tokens, first_seen, last_seen) "
                      "VALUES (?, ?, '', ?, ?, ?, ?)" % table)
            connection.execute(insert, ("same", "model", inp, out, self.timestamp, self.timestamp))
        connection.commit()
        connection.close()

        ranges = self.scan_ranges(db_path)

        today = ranges["today"]
        self.assertEqual([today["in"], today["out"], today["sessions"]], [120, 12, 1])


if __name__ == '__main__':
    raise SystemExit(unittest.main())
