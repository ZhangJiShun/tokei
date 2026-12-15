"""Pi 采集：样本含 ~/.pi 与 ~/.omp 两个会话目录、子目录、网关路由组、显式 0 成本、按价估、计时和坏行。"""

import json
import os

from collector.tools import pi
from rewrite_support import CollectorTestCase


class PiTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.install_home("pi")

    def scan(self):
        return pi.scan(self.book, self.ranges, cache_dir=self.cache)

    def test_fixture_totals(self):
        result = self.scan()
        total = result["ranges"]["all"]
        self.assertEqual((total["in"], total["out"], total["cr"], total["cw"], total["reason"]),
                         (15700, 3710, 59000, 2000, 30))
        # pi-sess-1、nested.jsonl（没有 session 行）、omp-sess-1；. 开头的目录不读
        self.assertEqual(total["sessions"], 3)
        self.assertEqual(sorted(result["days"]), ["2026-11-20", "2026-12-02", "2026-12-10", "2026-12-14",
                                                  "2026-12-15"])

    def test_today_counts_repeated_lines_and_skips_bad_ones(self):
        day = self.scan()["days"]["2026-12-15"]
        # a1 + a2 两次（Pi 不去重）+ a3 + a4 + a5 + a6；全 0、坏行、没时间的跳过
        self.assertEqual(day["in"], 1500 + 200 * 2 + 3000 + 900 + 1000 + 400)

    def test_models_and_costs(self):
        models = self.scan()["days"]["2026-12-15"]["models"]
        # 网关路由组按 responseModel 归因；auto 退回请求名，两条都记在 openai/gpt-5.5
        self.assertEqual(models["openai/gpt-5.5"]["in"], 3000 + 900)
        price = self.book.price(self.book.pricing_id("openai/gpt-5.5"))
        estimate = (3000 * price["in"] + 600 * price["out"] + 10000 * price["cache_read"]) / 1e6
        self.assertAlmostEqual(models["openai/gpt-5.5"]["cost"], estimate + 0.002, places=9)
        self.assertEqual(models["anthropic/claude-haiku-5.5"]["cost"], 0.0)   # 显式 total=0 为准
        self.assertEqual(models["local/mystery-coder-7b"]["cost"], 0.0)       # 没有价
        self.assertNotIn("group/fast", models)

    def test_perf_prefers_duration_and_ttft(self):
        perf = self.scan()["ranges"]["today"]["perf"]
        # a1、a2×2 用时间戳差（含等待），a3 用 duration-ttft，a4 只有 duration（含等待）
        self.assertEqual((perf["n"], perf["en"], perf["tn"]), (5, 4, 1))

    def test_cache_is_reused_and_refreshed_on_change(self):
        cold = self.scan()
        self.assertEqual(self.scan(), cold)
        path = self.path(".omp", "agent", "sessions", "--work-other--", "2026-12-02_omp.jsonl")
        with open(path, "a", encoding="utf-8") as handle:
            handle.write(json.dumps({"type": "message", "timestamp": "2026-12-15T04:00:00Z", "message": {
                "role": "assistant", "provider": "openai", "model": "gpt-5.5",
                "usage": {"input": 13, "output": 5, "cost": {"total": 0.25}}}}) + "\n")
        os.utime(path, None)
        warm = self.scan()
        self.assertEqual(warm["ranges"]["today"]["in"], cold["ranges"]["today"]["in"] + 13)
        self.assertEqual(warm["ranges"]["today"]["sessions"], 2)

    def test_session_dir_env(self):
        os.environ["PI_CODING_AGENT_DIR"] = self.path("nowhere")
        os.environ["OMP_CODING_AGENT_SESSION_DIR"] = self.path("nowhere")
        # 默认的 ~/.pi/agent/sessions 始终在候选里
        self.assertEqual(self.scan()["ranges"]["all"]["sessions"], 2)
