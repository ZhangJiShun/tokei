"""WorkBuddy / 国际版 / CodeBuddy 采集：样本含输入含缓存的写法、只有点数的记录、坏行、会话分叉的重复记录、
运行日志里的耗时、CodeBuddy 跨会话同一请求 ID 和只认精确价。"""

import builtins
import json
import os
import shutil
from unittest import mock

from collector.tools import workbuddy
from rewrite_support import CollectorTestCase


class WorkBuddyTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.install_home("workbuddy")

    def scan(self, fn=workbuddy.scan):
        return fn(self.book, self.ranges, cache_dir=self.cache)

    def test_fixture_totals(self):
        result = self.scan()
        total = result["ranges"]["all"]
        self.assertEqual((total["in"], total["out"], total["cr"], total["cw"]), (19800, 2600, 46000, 700))
        self.assertAlmostEqual(total["credits"], 1.05)
        self.assertEqual(total["sessions"], 3)
        self.assertEqual(sorted(result["days"]), ["2026-11-20", "2026-12-01", "2026-12-10", "2026-12-14",
                                                  "2026-12-15"])
        self.assertEqual(result["ranges"]["today"]["sessions"], 1)
        self.assertNotIn("sessions", result["days"]["2026-12-15"])

    def test_inclusive_input_minus_cache_and_credit_only_record(self):
        day = self.scan()["days"]["2026-12-15"]
        # 40000 含缓存 30000 → 新输入 10000；Anthropic 写法不带 total，原样；只有点数的那条只加点数；
        # 坏行、没时间、全 0 的不算
        self.assertEqual((day["in"], day["out"], day["cr"], day["cw"]), (10000 + 1200, 600 + 480, 39000, 700))
        self.assertAlmostEqual(day["credits"], 0.38 + 0.5)

    def test_forked_duplicates_keep_the_larger_copy(self):
        days = self.scan()["days"]
        # 分叉文件里同一调用一份相同（算一次）、一份输出更多（留多的）；两条没有任何 ID 的按行各算
        self.assertEqual(days["2026-12-14"]["out"], 420)
        self.assertAlmostEqual(days["2026-12-14"]["credits"], 0.15)
        self.assertEqual(days["2026-12-01"]["in"], 600)

    def test_speed_prefers_log_timing_then_end_to_end(self):
        perf = self.scan()["days"]["2026-12-15"]["perf"]
        self.assertEqual(perf["GLM-5.3-Flash"]["g"], 4.0)        # 日志：4850 - 850 ms
        self.assertIn("th", perf["GLM-5.3-Flash"])
        self.assertEqual(perf["Claude Sonnet 4.6"]["g"], 8.0)    # 日志只有首字：退回工具结果后 8 秒

    def test_unpriced_models_cost_zero(self):
        rows = {row["model_id"]: row for row in self.scan()["ranges"]["all"]["models"]}
        self.assertEqual(rows["GLM-5.3-Flash"]["cost"], 0)
        self.assertEqual(rows["GLM-5.3-Flash"]["pin"], 0)
        self.assertGreater(rows["anthropic/claude-sonnet-4.6"]["cost"], 0)

    def test_international_edition_is_separate(self):
        result = self.scan(workbuddy.scan_ai)
        total = result["ranges"]["all"]
        self.assertEqual((total["in"], total["out"], total["cr"]), (2500, 330, 2000))
        self.assertEqual(total["sessions"], 1)

    def test_codebuddy_dedupes_request_ids_and_needs_exact_price(self):
        result = self.scan(workbuddy.scan_codebuddy)
        total = result["ranges"]["all"]
        self.assertEqual((total["in"], total["out"], total["cr"]), (2000 + 100 + 900, 600 + 40 + 100, 12000))
        self.assertEqual(total["sessions"], 2)
        rows = {row["model_id"]: row for row in total["models"]}
        # 型号 ID 优先于展示名；claude-sonnet-4-5 不在价格表里，不借家族价
        self.assertEqual(rows["claude-sonnet-4-5"]["cost"], 0.0)
        self.assertIsNone(rows["claude-sonnet-4-5"]["pref"])
        self.assertGreater(rows["anthropic/claude-sonnet-4.6"]["cost"], 0)
        self.assertEqual(result["days"]["2026-12-15"]["perf"]["claude-sonnet-4.6"]["g"], 8.0)

    def test_codebuddy_dir_from_environment(self):
        moved = os.path.join(self.work, "elsewhere", "projects")
        shutil.copytree(self.path(".codebuddy", "projects"), moved)
        shutil.rmtree(self.path(".codebuddy"))
        os.environ["TOKEI_CODEBUDDY_DIR"] = moved
        self.assertEqual(self.scan(workbuddy.scan_codebuddy)["ranges"]["all"]["in"], 3000)

    def test_cache_is_reused_and_refreshed_on_change(self):
        cold = self.scan()
        self.assertEqual(self.scan(), cold)
        session = self.path(".workbuddy", "projects", "Users-demo-alpha", "sess-wb-a1.jsonl")
        with open(session, "a") as handle:
            handle.write(json.dumps({"id": "new-1", "timestamp": 1797310000000, "type": "function_call",
                                     "providerData": {"usage": {"inputTokens": 5, "outputTokens": 7}}}) + "\n")
        os.utime(session, None)
        warm = self.scan()
        self.assertEqual(warm["ranges"]["all"]["in"], cold["ranges"]["all"]["in"] + 5)
        self.assertEqual(warm["ranges"]["all"]["out"], cold["ranges"]["all"]["out"] + 7)
        os.remove(self.path(".workbuddy", "logs", "2026-12-15", "agent.log"))
        perf = self.scan()["days"]["2026-12-15"]["perf"]
        self.assertNotIn("th", perf["GLM-5.3-Flash"])   # 日志没了，退回端到端（不含首字）

    def test_hot_scan_opens_no_session_logs_and_append_reads_only_changed_file(self):
        # 性能守卫：缓存命中的刷新不能再打开会话日志；只追加一个文件时只重读这一个。
        projects = self.path(".workbuddy", "projects")
        real_open = builtins.open
        opened = []

        def counting_open(path, *args, **kwargs):
            if isinstance(path, (str, os.PathLike)) and str(path).startswith(projects):
                opened.append(str(path))
            return real_open(path, *args, **kwargs)

        def counted_scan():
            opened.clear()
            with mock.patch("builtins.open", counting_open):
                result = self.scan()
            return result, list(opened)

        cold, cold_opened = counted_scan()
        self.assertGreater(len(cold_opened), 0)
        hot, hot_opened = counted_scan()
        self.assertEqual(hot, cold)
        self.assertEqual(hot_opened, [])
        session = self.path(".workbuddy", "projects", "Users-demo-alpha", "sess-wb-a1.jsonl")
        with open(session, "a") as handle:
            handle.write(json.dumps({"id": "new-2", "timestamp": 1797310000000, "type": "function_call",
                                     "providerData": {"usage": {"inputTokens": 1, "outputTokens": 1}}}) + "\n")
        os.utime(session, None)
        _, appended_opened = counted_scan()
        self.assertEqual(appended_opened, [session])

    def test_unreadable_session_keeps_last_good_result(self):
        cold = self.scan()
        session = self.path(".workbuddy", "projects", "Users-demo-alpha", "sess-wb-a1.jsonl")
        with open(session, "a") as handle:
            handle.write("\n")   # 文件变了，下一轮要重读
        os.chmod(session, 0)
        self.addCleanup(os.chmod, session, 0o644)
        # 这一轮读不了：沿用上次读好的结果，而不是让这个会话的用量消失
        self.assertEqual(self.scan()["ranges"]["all"]["in"], cold["ranges"]["all"]["in"])

    def test_deeply_nested_line_is_skipped(self):
        cold = self.scan()
        session = self.path(".workbuddy", "projects", "Users-demo-alpha", "sess-wb-a1.jsonl")
        with open(session, "a") as handle:   # 合法 JSON，但嵌套深到解析器递归超限
            handle.write('{"usage": ' + "[" * 1000000 + "]" * 1000000 + "}\n")
        self.assertEqual(self.scan()["ranges"]["all"]["in"], cold["ranges"]["all"]["in"])
