"""ZCode 与 MiMoCode 采集（新采集器 collector.tools.zcode / mimocode）：数据库拆缓存、缓存复用、统计页与回顾页。"""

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
from collector.core.pricing import PriceBook  # noqa: E402
from collector.tools import mimocode, zcode  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402


class ZCodeMiMoCodeTests(CollectorTestCase):
    def create_zcode_db(self, path, created):
        connection = sqlite3.connect(path)
        connection.execute("""
            CREATE TABLE model_usage (
                id TEXT PRIMARY KEY, session_id TEXT, model_id TEXT,
                input_tokens INTEGER, output_tokens INTEGER, reasoning_tokens INTEGER,
                cache_creation_input_tokens INTEGER, cache_read_input_tokens INTEGER,
                started_at INTEGER, completed_at INTEGER
            )
        """)
        connection.execute(
            "INSERT INTO model_usage VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            ("req-1", "z-session", "GLM-5.2", 100, 20, 5, 10, 30, created, created),
        )
        connection.commit()
        connection.close()

    def create_mimo_db(self, path, created):
        connection = sqlite3.connect(path)
        connection.execute(
            "CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT)"
        )
        message = {
            "id": "msg-1", "sessionID": "m-session", "role": "assistant",
            "modelID": "MiMo-V2.5-Pro", "time": {"created": created},
            "tokens": {"input": 40, "output": 8, "reasoning": 2,
                       "cache": {"read": 10, "write": 5}},
            "cost": 0,
        }
        connection.execute(
            "INSERT INTO message VALUES (?, ?, ?, ?)",
            ("msg-1", "m-session", created, json.dumps(message)),
        )
        connection.commit()
        connection.close()

    def test_sqlite_sources_split_tokens_cache_and_feed_dashboard(self):
        created = int(datetime(2026, 12, 15, 9, 0).astimezone().timestamp() * 1000)
        zcode_db = self.path("zcode.sqlite")
        mimo_data = self.path("mimo-home", "data")
        os.makedirs(mimo_data)
        mimo_db = os.path.join(mimo_data, "mimocode-nightly.db")
        self.create_zcode_db(zcode_db, created)
        self.create_mimo_db(mimo_db, created)
        os.environ["TOKEI_ZCODE_DB"] = zcode_db
        os.environ["MIMOCODE_HOME"] = self.path("mimo-home")

        zscan = zcode.scan(self.book, self.ranges, cache_dir=self.cache)
        # MiMo 没有内置价；库里成本记 0 时按价格表估算——这里给一份目录价，验证估算走通
        priced = PriceBook(catalog={"models": {"xiaomi/mimo-v2.5-pro": {
            "in": 1.0, "out": 3.0, "cache_read": 0.1, "cache_write": 1.25}}}, overrides={}, official={})
        mscan = mimocode.scan(priced, self.ranges, cache_dir=self.cache)
        self.assertEqual(mimocode.database(), os.path.realpath(mimo_db))
        with mock.patch.object(zcode, "read_database", side_effect=AssertionError("ZCode database was rescanned")), \
             mock.patch.object(mimocode, "read_database", side_effect=AssertionError("MiMoCode database was rescanned"),
                               create=True):
            self.assertEqual(zcode.scan(self.book, self.ranges, cache_dir=self.cache), zscan)
            self.assertEqual(mimocode.scan(priced, self.ranges, cache_dir=self.cache), mscan)

        zrange = zscan["ranges"]["all"]
        self.assertEqual((zrange["in"], zrange["out"], zrange["reason"], zrange["cr"], zrange["cw"]),
                         (60, 15, 5, 30, 10))
        self.assertEqual(zrange["in"] + zrange["out"] + zrange["reason"] + zrange["cr"] + zrange["cw"], 120)
        self.assertEqual(zscan["days"]["2026-12-15"]["sessions"], ["z-session"])
        glm_price = self.book.price(self.book.pricing_id("GLM-5.2"))
        expected_zcode_cost = (60 * glm_price["in"] + 20 * glm_price["out"]
                               + 30 * glm_price["cache_read"] + 10 * glm_price["cache_write"]) / 1_000_000
        self.assertAlmostEqual(zrange["cost"], expected_zcode_cost, places=12)

        mrange = mscan["ranges"]["all"]
        self.assertEqual(mrange["in"] + mrange["out"] + mrange["reason"] + mrange["cr"] + mrange["cw"], 65)
        self.assertEqual(mscan["days"]["2026-12-15"]["sessions"], ["m-session"])
        self.assertAlmostEqual(mrange["cost"], (40 * 1.0 + 10 * 3.0 + 10 * 0.1 + 5 * 1.25) / 1e6, places=6)

        inputs = Inputs({"zcode": zscan, "mimocode": mscan}, {}, {}, date(2026, 12, 15))
        report = daily.build_daily_costs(inputs, "30d")
        self.assertEqual(report["daily"][0]["tokens"], 185)
        self.assertIn("zcode", report["daily"][0])
        self.assertIn("mimocode", report["daily"][0])
        self.assertEqual({model["tool"] for model in report["models"]}, {"zcode", "mimocode"})
        review = wrapped.build_wrapped(inputs, "30d")
        self.assertEqual(review["total_tokens"], 185)
        self.assertEqual(sum(review["hours"]), 185)


if __name__ == "__main__":
    unittest.main()
