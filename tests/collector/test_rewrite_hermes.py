"""Hermes 采集：样本有旧布局（只有会话表）、profile 布局（新旧两张明细表并存）、没有会话表的库、坏库，
以及两份 agent.log。"""

import os
import sqlite3

from collector.core.pricing import PriceBook
from collector.tools import hermes
from rewrite_support import CollectorTestCase

WORK_DB = (".hermes", "profiles", "work", "state.db")


class HermesTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.install_home("hermes")

    def scan(self, book=None, cache=None):
        return hermes.scan(book or self.book, self.ranges, cache_dir=cache or self.cache)

    def test_fixture_totals(self):
        result = self.scan()
        total = result["ranges"]["all"]
        self.assertEqual((total["in"], total["out"], total["cr"], total["cw"], total["reason"]),
                         (64600, 4810, 161000, 4000, 500))
        # 会话数是整数：只数会话表里有的（明细里孤立的会话、没有开始时间的会话不算）
        self.assertEqual(total["sessions"], 8)
        self.assertNotIn("cost_cny", total)
        self.assertEqual({day: v["sessions"] for day, v in result["days"].items()},
                         {"2026-12-02": 1, "2026-12-09": 2, "2026-12-11": 1, "2026-12-13": 1,
                          "2026-12-14": 1, "2026-12-15": 2})
        self.assertEqual(self.scan(), result)   # 热缓存

    def test_usage_tables_deduplicated_and_fallbacks(self):
        days = self.scan()["days"]
        # w-1：新表 20000 替换 v21 的 19000，另加子任务 3000；s-old-1 12000（旧布局只有会话表）
        self.assertEqual(days["2026-12-15"]["in"], 35000)
        # w-2：新表那条 token 比 v21 少，保留 v21 的 9000
        self.assertEqual(days["2026-12-14"]["in"], 9000)
        # w-5：会话没有开始时间，用明细的 first_seen；孤立明细也按 first_seen 计 token
        self.assertEqual(days["2026-12-11"]["in"], 3500)

    def test_logged_cost_kept_and_session_cost_attached(self):
        days = self.scan()["days"]
        # w-3 明细没有成本：会话表的实际成本挂到同模型的那条上
        self.assertAlmostEqual(days["2026-12-13"]["models"]["openai/gpt-5.5"]["cost"], 0.0444)
        # 实际成本 0 优先于估算 0.031
        self.assertEqual(days["2026-12-14"]["cost"], 0.0)
        rows = {row["model_id"]: row for row in self.scan()["ranges"]["all"]["models"]}
        self.assertEqual(rows["anthropic/claude-sonnet-5.5"]["cost"], 0.12)
        self.assertEqual(rows["anthropic/claude-sonnet-5.5"]["pin"], 2.0)
        self.assertEqual(rows["mystery-agent-9"]["pin"], 0.0)

    def test_unlogged_rows_priced(self):
        week = {row["model_id"]: row for row in self.scan()["ranges"]["week"]["models"]}
        gpt = week["openai/gpt-5.5"]   # 本周的 GPT 行全来自实际成本 0 的会话：按价格表算
        expected = (gpt["in"] * 5.0 + (gpt["out"] + gpt["reason"]) * 30.0 + gpt["cr"] * 0.5) / 1e6
        self.assertAlmostEqual(gpt["cost"], round(expected, 6))

    def test_perf_from_logs(self):
        result = self.scan()
        self.assertEqual(result["ranges"]["all"]["perf"]["n"], 4)
        self.assertEqual(result["ranges"]["today"]["perf"]["n"], 2)
        self.assertNotIn("perf", result["days"]["2026-12-15"])

    def test_broken_and_tableless_databases_ignored(self):
        self.assertTrue(os.path.isfile(self.path(".hermes", "profiles", "broken", "state.db")))
        os.remove(self.path(".hermes", "profiles", "broken", "state.db"))
        os.remove(self.path(".hermes", "profiles", "legacy", "state.db"))
        self.assertEqual(self.scan(cache=self.cache + "-2")["ranges"]["all"]["in"], 64600)

    def test_database_change_invalidates_cache(self):
        self.scan()
        connection = sqlite3.connect(self.path(*WORK_DB))
        connection.execute("UPDATE session_model_usage SET input_tokens = input_tokens + 5 WHERE task = 'explore'")
        connection.commit()
        connection.close()
        self.assertEqual(self.scan()["ranges"]["all"]["in"], 64605)

    def test_price_change_with_warm_cache_matches_cold_start(self):
        self.scan()
        book = PriceBook(catalog={}, official={}, overrides={"models": {
            "openai/gpt-5.5": {"in": 50.0, "out": 300.0, "cache_read": 5.0, "cache_write": 50.0}}})
        self.assertEqual(self.scan(book), self.scan(book, cache=self.cache + "-cold"))
