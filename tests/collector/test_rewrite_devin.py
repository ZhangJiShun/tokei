"""Devin CLI 采集：样本含兄弟节点重复、推理档位后缀、会话表模型、没有模型、坏行和不该读的第二个库。"""

import os
import sqlite3

from collector.tools import devin
from rewrite_support import CollectorTestCase

DB = (".local", "share", "devin", "cli", "sessions.db")


class DevinTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.install_home("devin")

    def scan(self, book=None):
        return devin.scan(book or self.book, self.ranges, cache_dir=self.cache)

    def test_fixture_totals(self):
        result = self.scan()
        total = result["ranges"]["all"]
        self.assertEqual((total["in"], total["out"], total["cr"], total["cw"]), (66786, 4274, 189450, 2000))
        self.assertEqual(total["sessions"], 4)
        self.assertEqual(sorted(result["days"]), ["2026-11-20", "2026-12-08", "2026-12-14", "2026-12-15"])
        self.assertAlmostEqual(total["cost"], 0.423214, places=6)

    def test_sibling_nodes_count_once_but_rows_without_own_time_do_not_merge(self):
        today = self.scan()["days"]["2026-12-15"]
        # 11486 只算一次；没带时刻的两条 500 都算；二进制消息体 900 照读；坏行、全 0、时间坏掉的不算
        self.assertEqual(today["in"], 11486 + 2400 + 500 + 500 + 900)
        self.assertEqual(today["cw"], 1200)
        self.assertEqual(today["sessions"], ["dv-sess-0001"])

    def test_effort_suffix_rows_and_fallback_models(self):
        rows = {row["model_id"]: row for row in self.scan()["ranges"]["all"]["models"]}
        self.assertEqual(rows["openai/gpt-5.5-high"]["name"], "GPT-5.5 · high")   # 模型取自会话表
        self.assertEqual(rows["openai/gpt-5.5-high"]["in"], 38000)
        self.assertEqual(rows["devin"]["in"], 4000)                                 # 哪里都没有模型
        self.assertEqual((rows["swe-1.6"]["cost"], rows["swe-1.6"]["pin"]), (0.0, 0))
        self.assertTrue(all(row["pref"] is None for row in rows.values()))
        # GPT-5.5 按 high 档的基础模型计价：输入 + 输出 + 缓存读
        price = self.book.price("openai/gpt-5.5")
        expected = (38000 * price["in"] + 2100 * price["out"] + 160000 * price["cache_read"]) / 1e6
        self.assertAlmostEqual(rows["openai/gpt-5.5-high"]["cost"], round(expected, 6), places=6)

    def test_reply_timing_becomes_speed_samples(self):
        perf = self.scan()["ranges"]["all"]["perf"]
        self.assertEqual((perf["n"], perf["tn"]), (4, 4))

    def test_only_first_existing_database_is_read(self):
        os.environ["TOKEI_DEVIN_CLI_DB"] = self.path("Library", "Application Support", "devin", "cli", "sessions.db")
        total = self.scan()["ranges"]["all"]
        self.assertEqual((total["in"], total["sessions"]), (99999, 1))

    def test_database_without_session_index_gives_same_numbers(self):
        indexed = self.scan()
        db = sqlite3.connect(self.path(*DB))
        db.execute("DROP INDEX idx_message_nodes_session")
        db.commit()
        db.close()
        legacy = devin.scan(self.book, self.ranges, cache_dir=os.path.join(self.work, "cache2"))
        self.assertEqual(legacy["days"], indexed["days"])
        self.assertEqual(legacy["ranges"]["all"]["in"], indexed["ranges"]["all"]["in"])

    def test_broken_database_raises(self):
        with open(self.path(*DB), "wb") as handle:
            handle.write(b"not a database" * 100)
        with self.assertRaises(Exception):
            self.scan()

    def test_cache_is_reused_and_refreshed_on_change_and_price_change(self):
        cold = self.scan()
        self.assertEqual(self.scan(), cold)
        db = sqlite3.connect(self.path(*DB))
        db.execute("INSERT INTO message_nodes (node_id, session_id, chat_message, created_at) VALUES (?, ?, ?, ?)",
                   ("n-new", "dv-sess-0001", '{"role":"assistant","metadata":{"created_at":1797310000,'
                    '"generation_model":"claude-opus-5-5","metrics":{"input_tokens":7,"output_tokens":3}}}',
                    1797310000))
        db.commit()
        db.close()
        warm = self.scan()
        self.assertEqual(warm["ranges"]["all"]["in"], cold["ranges"]["all"]["in"] + 7)
        cheaper = type(self.book)(catalog={}, overrides={"models": {"anthropic/claude-opus-5.5": {
            "in": 0.01, "out": 0.01, "cache_read": 0.01, "cache_write": 0.01}}}, official={})
        repriced = self.scan(cheaper)
        self.assertLess(repriced["days"]["2026-12-15"]["cost"], warm["days"]["2026-12-15"]["cost"])
