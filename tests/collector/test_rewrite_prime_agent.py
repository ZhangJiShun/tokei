"""Prime Agent 采集：样本含 sessions 与 session-artifacts 两处副本、model_change、按 id / 行号去重和只有用户消息的会话。"""

import json
import os
import shutil

from collector.tools import prime_agent
from rewrite_support import CollectorTestCase


class PrimeAgentTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.install_home("prime_agent")

    def scan(self):
        return prime_agent.scan(self.book, self.ranges, cache_dir=self.cache)

    def test_fixture_totals(self):
        result = self.scan()
        total = result["ranges"]["all"]
        self.assertEqual((total["in"], total["out"], total["cr"], total["cw"]), (6100, 1150, 12000, 200))
        # prime-1、prime-2、prime-3（没有用量也算）、loose.jsonl
        self.assertEqual(total["sessions"], 4)
        self.assertIsNone(total["perf"])   # 与旧脚本一致：不出速度
        self.assertEqual(result["days"]["2026-11-20"]["sessions"], ["loose.jsonl"])

    def test_dedupes_by_record_id_and_keeps_line_keys(self):
        day = self.scan()["days"]["2026-12-15"]
        # q0（没有模型行）+ q1 一次 + 两条无 id 的各算一次
        self.assertEqual(day["in"], 300 + 2000 + 100 + 100)
        self.assertEqual(self.scan()["days"]["2026-12-14"]["in"], 700)   # message.id 重复只算一次
        self.assertEqual(sorted(day["models"]), ["anthropic/claude-sonnet-5.5", "openai/gpt-5.5"])

    def test_model_change_fills_missing_model_and_cost_is_estimated(self):
        row = self.scan()["days"]["2026-12-15"]["models"]["openai/gpt-5.5"]
        price = self.book.price(self.book.pricing_id("openai/gpt-5.5"))
        self.assertAlmostEqual(row["cost"], (2000 * price["in"] + 500 * price["out"]
                                             + 8000 * price["cache_read"]) / 1e6, places=9)

    def test_fuller_copy_of_a_session_wins(self):
        days = self.scan()["days"]
        # prime-2：session-artifacts 下那份多一条 12-02
        self.assertEqual(days["2026-12-02"]["in"], 800)
        self.assertEqual(days["2026-12-10"]["in"], 1500)

    def test_cache_is_reused_and_refreshed_on_change(self):
        cold = self.scan()
        self.assertEqual(self.scan(), cold)
        path = self.path(".prime", "agent", "sessions", "p3.jsonl")
        with open(path, "a", encoding="utf-8") as handle:
            handle.write(json.dumps({"type": "message", "id": "n1", "timestamp": "2026-12-15T04:00:00Z", "message": {
                "role": "assistant", "provider": "openai", "model": "gpt-5.5",
                "usage": {"input": 17, "output": 3, "cost": {"total": 0.1}}}}) + "\n")
        os.utime(path, None)
        warm = self.scan()
        self.assertEqual(warm["ranges"]["today"]["in"], cold["ranges"]["today"]["in"] + 17)
        self.assertEqual(warm["ranges"]["today"]["sessions"], 2)

    def test_explicit_session_dir(self):
        os.environ["TOKEI_PRIME_AGENT_SESSION_DIR"] = self.path(".prime", "agent", "session-artifacts")
        result = self.scan()
        self.assertEqual(result["ranges"]["all"]["sessions"], 2)   # prime-1 残缺副本、prime-2

    def test_unreadable_file_is_not_cached(self):
        reference = self.scan()
        shutil.rmtree(self.cache)
        path = self.path(".prime", "agent", "sessions", "p1.jsonl")
        os.chmod(path, 0)
        self.addCleanup(os.chmod, path, 0o644)
        self.assertNotEqual(self.scan(), reference)   # 这一轮读不了
        os.chmod(path, 0o644)
        # 文件没变、权限恢复：不能沿用“读不了”时的空结果，要重读
        self.assertEqual(self.scan(), reference)
