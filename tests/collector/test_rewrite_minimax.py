"""MiniMax Code 采集：库里没有模型名，靠日志里的 turn → 模型对上号；证据、挂起轮次跨轮次保存在缓存里。"""

import os
import shutil
import sqlite3

from collector.tools import minimax
from rewrite_support import CollectorTestCase

DB = (".minimax", "v2", "sqlite", "runtime-state.sqlite")
LOGS = (".minimax", "v2", "observability", "logs")


class MiniMaxTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.install_home("minimax")

    def scan(self):
        return minimax.scan(self.book, self.ranges, cache_dir=self.cache)

    def models_of(self, result, day):
        return sorted(result["days"][day]["models"])

    def insert(self, *rows):
        db = sqlite3.connect(self.path(*DB))
        db.executemany("INSERT INTO local_runtime_token_usage (id, session_id, turn_id, model, ts, input_tokens, "
                       "output_tokens, reasoning_tokens, cache_read_tokens, cache_write_tokens, raw) "
                       "VALUES (?, ?, ?, NULL, ?, ?, ?, 0, 0, 0, NULL)", rows)
        db.commit()
        db.close()

    def test_fixture_totals(self):
        result = self.scan()
        total = result["ranges"]["all"]
        self.assertEqual((total["in"], total["out"], total["cr"], total["cw"], total["reason"]),
                         (22500, 3820, 97000, 1800, 150))
        self.assertEqual(total["sessions"], 3)
        self.assertEqual(sorted(result["days"]), ["2026-11-28", "2026-12-03", "2026-12-14", "2026-12-15"])

    def test_models_from_logs_column_and_session_fallback(self):
        result = self.scan()
        rows = {row["model_id"]: row for row in result["ranges"]["all"]["models"]}
        # 今天：t1、t2×2、t5（会话里 M3 最多，兜底）→ M3；t3（日志）、t4（列）→ M2.5
        self.assertEqual(rows["MiniMax-M3"]["in"], 3000 + 1000 + 1000 + 1200)
        self.assertEqual(rows["minimax"]["in"], 4000 + 2500 + 700)   # mm-s2 哪里都没有模型
        # 12-03：t9 那行日志没写完，用同会话的 M2.5 兜底
        self.assertEqual(self.models_of(result, "2026-12-03"), ["MiniMax-M2.5"])

    def test_reasoning_counts_only_when_raw_total_agrees(self):
        today = self.scan()["days"]["2026-12-15"]
        self.assertEqual(today["reason"], 150)   # t5 那行 80 对不上 totalTokens，不计

    def test_request_timings(self):
        perf = self.scan()["ranges"]["all"]["perf"]
        # 单次调用 1 + 同桶两次 2 + 旧回复落盘 1 + t4 1 + 只有总耗时 1 + 12-03 1
        self.assertEqual((perf["n"], perf["tn"], perf["en"]), (7, 2, 2))

    def test_evidence_survives_log_rotation_and_pending_turns_match_later(self):
        cold = self.scan()
        self.assertEqual(self.scan(), cold)
        shutil.rmtree(self.path(*LOGS))
        # 日志删了以后库又写了一行：已对上号的行模型不丢；早先挂起的 t99 这时对上
        self.insert((14, "mm-s9", "t99", 1797310000000, 40, 30))
        warm = self.scan()
        self.assertEqual(self.models_of(warm, "2026-12-15"),
                         ["MiniMax-M2.5", "MiniMax-M3"])
        self.assertEqual(warm["days"]["2026-12-15"]["models"]["MiniMax-M3"]["in"],
                         cold["days"]["2026-12-15"]["models"]["MiniMax-M3"]["in"] + 40)

    def test_half_written_log_line_is_read_once_complete(self):
        self.scan()
        with open(self.path(*LOGS, "2026-12-03T09.log"), "a", encoding="utf-8") as handle:
            handle.write('el":"MiniMax-M3"}\n')
        result = self.scan()
        self.assertEqual(self.models_of(result, "2026-12-03"), ["MiniMax-M2.5", "MiniMax-M3"])
        self.assertEqual(result["days"]["2026-12-03"]["models"]["MiniMax-M3"]["in"], 600)

    def test_rebuilt_database_drops_old_evidence(self):
        self.scan()
        os.remove(self.path(*DB))
        shutil.rmtree(self.path(*LOGS))
        db = sqlite3.connect(self.path(*DB))
        db.execute("CREATE TABLE local_runtime_token_usage (id INTEGER PRIMARY KEY, session_id TEXT, turn_id TEXT, "
                   "model TEXT, ts INTEGER, input_tokens INTEGER, output_tokens INTEGER, reasoning_tokens INTEGER, "
                   "cache_read_tokens INTEGER, cache_write_tokens INTEGER, raw TEXT)")
        db.commit()
        db.close()
        self.insert((1, "mm-new", "tx", 1797310000000, 10, 5))
        result = self.scan()
        self.assertEqual(list(result["days"]["2026-12-15"]["models"]), ["minimax"])

    def test_broken_database_raises(self):
        with open(self.path(*DB), "wb") as handle:
            handle.write(b"not a database" * 100)
        with self.assertRaises(Exception):
            self.scan()
