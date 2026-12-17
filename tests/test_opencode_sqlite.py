"""OpenCode 采集（collector.tools.opencode）：SQLite 库压过旧 JSON、零成本时按价目估价、库签名跟随 -wal、V2 表。"""
import json, os, sqlite3, sys, unittest
import unittest.mock as mock
from datetime import date, datetime
HERE = os.path.dirname(os.path.abspath(__file__))
for entry in (os.path.join(HERE, "collector"), os.path.dirname(HERE)):
    if entry not in sys.path:
        sys.path.insert(0, entry)

from collector.commands import daily, wrapped  # noqa: E402
from collector.commands.inputs import Inputs  # noqa: E402
from collector.core.cache import ToolCache  # noqa: E402
from collector.core.pricing import PriceBook  # noqa: E402
from collector.tools import _shared, hermes, openclaw, opencode  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402

CREATED = int(datetime(2026, 12, 15, 9, 0).astimezone().timestamp() * 1000)
V1_TABLE = "CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT)"
V2_TABLE = ("CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT, type TEXT, "
            "seq INTEGER, time_created INTEGER, time_updated INTEGER, data TEXT)")


def v1_message(msg_id, sess_id, stamp, prompt, completion=0, cost=0.25, model_id="claude-sonnet-4.6"):
    counts = {"input": prompt, "output": completion, "reasoning": 3, "cache": {"read": 4, "write": 5}}
    return {"id": msg_id, "sessionID": sess_id, "role": "assistant", "modelID": model_id,
            "time": {"created": stamp}, "tokens": counts, "cost": cost}


def touch(path, payload):
    with open(path, "wb") as out:
        out.write(payload)


class SqliteSourceTests(CollectorTestCase):
    def setUp(self) -> None:
        super().setUp()
        self.root = self.path(".local", "share", "opencode")
        os.makedirs(self.root)
        self.db_path = os.path.join(self.root, "opencode.db")
    def populate(self, messages):
        conn = sqlite3.connect(self.db_path)
        conn.execute(V1_TABLE)
        conn.executemany("INSERT INTO message VALUES (?, ?, ?, ?)",
                         [(m["id"], m["sessionID"], CREATED, json.dumps(m)) for m in messages])
        conn.commit()
        conn.close()
    def scan(self):
        return opencode.scan(self.book, self.ranges, cache_dir=self.cache)
    def test_database_wins_over_duplicate_legacy_json_and_is_cached(self):
        self.populate([v1_message("msg-db", "ses-db", CREATED, 100, 10)])
        folder = os.path.join(self.root, "storage", "message", "ses_legacy")
        os.makedirs(folder)
        old_files = {"msg_db.json": v1_message("msg-db", "ses-legacy", CREATED, 999, 99),
                     "msg_file.json": v1_message("msg-file", "ses-legacy", CREATED, 50, 5)}
        for name, body in old_files.items():
            with open(os.path.join(folder, name), "w", encoding="utf-8") as out:
                json.dump(body, out)
        first = self.scan()
        with mock.patch.object(opencode, "read_database", side_effect=AssertionError("unchanged SQLite database was rescanned")):
            second = self.scan()

        total = first["ranges"]["all"]
        self.assertEqual([total[k] for k in ("in", "out", "cr", "cw", "reason")], [150, 15, 8, 10, 6])
        self.assertEqual(total["cost"], 0.5)
        self.assertEqual(first["days"]["2026-12-15"]["sessions"], ["ses-db", "ses-legacy"])
        self.assertEqual(second["ranges"]["all"]["in"], 150)
        feed = Inputs({"opencode": first}, {}, {}, date(2026, 12, 15))
        costs = daily.build_daily_costs(feed, "30d")
        self.assertEqual(len(costs["daily"]), 1)
        self.assertEqual(costs["daily"][0]["tokens"], 189)
        recap = wrapped.build_wrapped(feed, "30d")
        self.assertEqual((recap["total_tokens"], sum(recap["hours"])), (189, 189))

    def test_free_looking_messages_are_estimated_and_old_cache_is_refreshed(self):
        # GLM-5.2 还没有公开价：按价目表里等价的 GLM-5.1 估算
        glm = {"in": 1.0, "out": 3.2, "cache_read": 0.2, "cache_write": 0.0}
        self.book = PriceBook(catalog={"models": {"z-ai/glm-5.1": glm}}, overrides={}, official={})
        self.populate([v1_message("msg-zero-cost", "ses-zero-cost", CREATED, 1_000_000, 100_000,
                                  cost=0, model_id="glm-5.2")])
        # 缓存里是旧口径的条目（签名对不上）：必须重读并按现价估算
        previous = ToolCache(opencode.TOOL, opencode.RULES_VERSION, self.cache, valid_entry=opencode.valid_entry).load()
        previous.put(os.path.realpath(self.db_path), {"sig": "old", "days": {}, "ids": []})
        previous.save()
        got = self.scan()
        with mock.patch.object(opencode, "read_database", side_effect=AssertionError("repriced OpenCode cache was rescanned")):
            again = self.scan()
        rate = self.book.price(self.book.pricing_id("glm-5.2"))
        want = ((1_000_000 * rate["in"] + (100_000 + 3) * rate["out"] + 4 * rate["cache_read"]
                 + 5 * rate["cache_write"]) / 1e6)
        self.assertGreater(want, 0)
        for run in (got, again):
            self.assertAlmostEqual(run["ranges"]["all"]["cost"], want, places=6)

    def test_signature_changes_whenever_the_wal_changes(self):
        db = self.path("usage.db")
        touch(db, b"db")
        sigs = [_shared.sqlite_signature(db)]
        for content in (b"wal-1", b"wal-2-longer"):
            touch(db + "-wal", content)
            sigs.append(_shared.sqlite_signature(db))
        self.assertNotEqual(sigs[0], sigs[1])
        self.assertNotEqual(sigs[1], sigs[2])

    def test_signature_is_blind_to_shm_changes(self):
        db = self.path("usage.db")
        touch(db, b"db")
        sigs = [_shared.sqlite_signature(db)]
        for content in (b"shm-1", b"shm-2-longer"):
            touch(db + "-shm", content)
            sigs.append(_shared.sqlite_signature(db))
        self.assertEqual(len(set(sigs)), 1)

    def test_hermes_cache_goes_stale_when_the_wal_changes(self):
        db = self.path(".hermes", "state.db")
        os.makedirs(os.path.dirname(db))
        touch(db, b"db")
        with mock.patch.object(hermes, "read_database", return_value={}) as reader:
            for _ in range(2):
                hermes.scan(self.book, self.ranges, cache_dir=self.cache)
            self.assertEqual(reader.call_count, 1)
            touch(db + "-wal", b"new-wal-data")
            hermes.scan(self.book, self.ranges, cache_dir=self.cache)
            self.assertEqual(reader.call_count, 2)

    def test_openclaw_task_counts_follow_rows_added_to_the_wal(self):
        db = self.path("runs.sqlite")
        conn = sqlite3.connect(db)
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute("CREATE TABLE task_runs (created_at INTEGER, status TEXT)")
        conn.execute("INSERT INTO task_runs VALUES (?, ?)", (CREATED, "completed"))
        conn.commit()
        os.environ["TOKEI_OPENCLAW_DB"] = db
        before = openclaw.scan(self.book, self.ranges, cache_dir=self.cache)
        conn.execute("INSERT INTO task_runs VALUES (?, ?)", (CREATED, "failed"))
        conn.commit()
        after = openclaw.scan(self.book, self.ranges, cache_dir=self.cache)
        conn.close()
        self.assertEqual(before["ranges"]["all"]["tasks"], 1)
        self.assertEqual([after["ranges"]["all"]["tasks"], after["ranges"]["all"]["failed"]], [2, 1])


class V2TableTests(CollectorTestCase):
    """OpenCode 新版把消息写进 session_message：角色在 type 列，模型是 {id, providerID} 引用。
    迁移过来的历史在两张表里都有，且消息 ID 相同。"""

    def v2_body(self, stamp, prompt, model="claude-sonnet-4.6", provider="anthropic"):
        return {"type": "assistant", "agent": "build", "model": {"id": model, "providerID": provider},
                "content": [], "cost": 0.25,
                "tokens": {"input": prompt, "output": 10, "reasoning": 3, "cache": {"read": 4, "write": 5}},
                "time": {"created": stamp}}

    def build(self, v1=(), v2=(), sessions=(), name="opencode.db"):
        file = self.path(name)
        conn = sqlite3.connect(file)
        conn.execute("CREATE TABLE session (id TEXT PRIMARY KEY, directory TEXT)")
        conn.execute(V1_TABLE)
        conn.execute(V2_TABLE)
        conn.executemany("INSERT INTO session VALUES (?, ?)", sessions)
        conn.executemany("INSERT INTO message VALUES (?, ?, ?, ?)",
                         [(mid, sid, stamp, json.dumps(body)) for mid, sid, stamp, body in v1])
        conn.executemany("INSERT INTO session_message VALUES (?, ?, ?, ?, ?, ?, ?)",
                         [(mid, sid, kind, seq, stamp, stamp, json.dumps(body))
                          for seq, (mid, sid, kind, stamp, body) in enumerate(v2)])
        conn.commit()
        conn.close()
        return file

    def load(self, file):
        return opencode.read_database(file, self.book, with_projects=True)

    def test_sessions_that_exist_only_in_v2_are_counted(self):
        file = self.build(v2=[
            ("msg-1", "ses-1", "user", CREATED, {"type": "user", "text": "hi"}),
            ("msg-2", "ses-1", "assistant", CREATED, self.v2_body(CREATED, 100)),
        ], sessions=[("ses-1", "/work/tokei")])
        by_day, ids = self.load(file)
        day = next(iter(by_day.values()))
        self.assertEqual([day[k] for k in ("in", "out", "cr", "cw", "reason")], [100, 10, 4, 5, 3])
        self.assertEqual(list(day["models"]), ["claude-sonnet-4.6"])
        self.assertEqual((day["sessions"], list(day["projects"])), (["ses-1"], ["/work/tokei"]))
        self.assertEqual(list(ids), ["msg-2"], "用户消息不计")

    def test_message_in_both_tables_is_counted_once_using_v2(self):
        file = self.build(
            v1=[("msg-old", "ses-1", CREATED, v1_message("msg-old", "ses-1", CREATED, 999)),
                ("msg-v1-only", "ses-1", CREATED, v1_message("msg-v1-only", "ses-1", CREATED, 7))],
            v2=[("msg-old", "ses-1", "assistant", CREATED, self.v2_body(CREATED, 100))])
        by_day, ids = self.load(file)
        self.assertEqual(next(iter(by_day.values()))["in"], 107, "重叠的以 V2 为准，V1 只补 V2 没有的")
        self.assertEqual(sorted(ids), ["msg-old", "msg-v1-only"])

    def test_v1_only_databases_keep_working(self):
        """MiMoCode 这类沿用 V1 结构的库不受影响。"""
        file = self.path("mimo.db")
        conn = sqlite3.connect(file)
        conn.execute(V1_TABLE)
        conn.execute("INSERT INTO message VALUES (?, ?, ?, ?)",
                     ("m", "s", CREATED, json.dumps(v1_message("m", "s", CREATED, 42))))
        conn.commit()
        conn.close()
        by_day, _ids = self.load(file)
        self.assertEqual(next(iter(by_day.values()))["in"], 42)


if __name__ == '__main__':
    raise SystemExit(unittest.main())
