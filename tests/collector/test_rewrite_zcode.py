"""ZCode 采集：样本库含推理多于输出、缓存多于输入、没有完成时刻、全 0 行、没有时间的行、无价模型。"""

import os
import sqlite3

from collector.core.pricing import PriceBook
from collector.tools import zcode
from rewrite_support import CollectorTestCase

GLM = {"in": 1.0, "out": 4.0, "cache_read": 0.1, "cache_write": 1.0}


class ZCodeTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.install_home("zcode")

    def scan(self, book=None, cache=None):
        return zcode.scan(book or self.book, self.ranges, cache_dir=cache or self.cache)

    def test_fixture_totals(self):
        result = self.scan()
        total = result["ranges"]["all"]
        # 输入去掉两类缓存（不低于 0），输出去掉推理；全 0 行、没有时间的行不算
        self.assertEqual((total["in"], total["out"], total["cr"], total["cw"], total["reason"], total["sessions"]),
                         (41500, 4400, 86000, 3500, 1800, 6))
        self.assertEqual(sorted(result["days"]), ["2026-11-28", "2026-12-08", "2026-12-10", "2026-12-14", "2026-12-15"])
        # 会话为空时用调用 ID 记会话；没有完成时刻按开始时刻归日
        self.assertEqual(result["days"]["2026-12-14"]["sessions"], ["mu-04", "ses-b"])
        self.assertEqual(result["ranges"]["today"]["sessions"], 1)
        self.assertEqual(total["perf"]["n"], 6)
        self.assertEqual(self.scan(), result)   # 热缓存

    def test_cost_estimated_and_repriced(self):
        book = PriceBook(catalog={}, official={}, overrides={"models": {"z-ai/glm-5.3": GLM}})
        result = self.scan(book)
        today = result["ranges"]["today"]
        rows = {row["model_id"]: row for row in today["models"]}
        glm = rows["z-ai/glm-5.3"]
        expected = (glm["in"] * 1.0 + (glm["out"] + glm["reason"]) * 4.0 + glm["cr"] * 0.1 + glm["cw"] * 1.0) / 1e6
        self.assertAlmostEqual(glm["cost"], round(expected, 6))
        self.assertEqual((glm["pin"], glm["pout"], glm["pcr"]), (1.0, 4.0, 0.1))
        # 逐日成本是按每次调用估的：输出按含推理的总数（mu-01：10000 新输入、1800 输出、40000 缓存读、2000 缓存写）
        day = result["days"]["2026-12-15"]["models"]["z-ai/glm-5.3"]
        self.assertAlmostEqual(day["cost"], (10000 * 1.0 + 1800 * 4.0 + 40000 * 0.1 + 2000 * 1.0) / 1e6)

    def test_price_change_with_warm_cache_matches_cold_start(self):
        self.scan()
        book = PriceBook(catalog={}, official={}, overrides={"models": {"z-ai/glm-5.3": GLM}})
        self.assertEqual(self.scan(book), self.scan(book, cache=self.cache + "-cold"))

    def test_env_database_and_missing_database(self):
        moved = os.path.join(self.work, "elsewhere.sqlite")
        os.rename(self.path(".zcode", "cli", "db", "db.sqlite"), moved)
        self.assertEqual(self.scan()["ranges"]["all"]["in"], 0)
        os.environ["TOKEI_ZCODE_DB"] = moved
        self.assertEqual(self.scan()["ranges"]["all"]["in"], 41500)

    def test_database_change_invalidates_cache(self):
        self.scan()
        path = self.path(".zcode", "cli", "db", "db.sqlite")
        connection = sqlite3.connect(path)
        connection.execute("UPDATE model_usage SET input_tokens = input_tokens + 7 WHERE id = 'mu-01'")
        connection.commit()
        connection.close()
        self.assertEqual(self.scan()["ranges"]["all"]["in"], 41507)

    def test_broken_database_raises(self):
        with open(self.path(".zcode", "cli", "db", "db.sqlite"), "wb") as handle:
            handle.write(b"not a database" * 10)
        with self.assertRaises(sqlite3.DatabaseError):
            self.scan()
