"""DeepSeek Harness 采集：样本含解压目录与原始 .zstd、usage 块与最终消息去重、跨文件同一步去重、
网关分组按真正作答的模型归因、新旧官方价切换和 Flash 降价前后、峰谷两档、坏行和坏压缩文件。"""

import json
import os
import shutil
import unittest

from collector.core import compressed
from collector.tools import deepseek_harness
from rewrite_support import FIXTURES, CollectorTestCase

DECOMPRESSED = (".tokei", "cache", "dsh-sessions")
SESSION_A = DECOMPRESSED + ("--Users-demo-sample-project--", "session-0000000a-0000-4000-8000-00000000000a")
GOOD_ZSTD = os.path.join(FIXTURES, "deepseek_harness", "home", ".dsh", "sessions", "--Users-demo-sample-project--",
                         "session-0000000e-0000-4000-8000-00000000000e", "session.v4.jsonl.zstd")


def zstd_decoder_available():
    """Python 3.14 自带解码器，更老的要有 zstandard 模块或 zstd 命令；都没有时原始 .zstd 读不了。"""
    try:
        with compressed.open_zstd(GOOD_ZSTD) as stream:
            stream.read()
        return True
    except OSError:
        return False


class DeepSeekHarnessTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.install_home("deepseek_harness")

    def scan(self):
        return deepseek_harness.scan(self.book, self.ranges, cache_dir=self.cache)

    def test_fixture_totals(self):
        result = self.scan()
        today, total = result["ranges"]["today"], result["ranges"]["all"]
        self.assertEqual((today["in"], today["out"], today["cr"], today["cw"], today["reason"]),
                         (3250, 1390, 24000, 100, 380))
        self.assertEqual((total["in"], total["out"], total["cr"]), (11150, 7700, 107800))
        self.assertEqual(total["sessions"], 4)   # sess-a、sess-c、sess-d、没有 session 事件的 "session"
        self.assertEqual(sorted(result["days"]), ["2026-08-16", "2026-08-17", "2026-09-10", "2026-12-02",
                                                  "2026-12-09", "2026-12-14", "2026-12-15"])
        self.assertNotIn("sessions", result["days"]["2026-12-15"])

    def test_decompressed_dir_wins_over_raw_zstd(self):
        # 原始目录里那条 777000 不读
        self.assertLess(self.scan()["ranges"]["all"]["in"], 777000)

    @unittest.skipUnless(zstd_decoder_available(), "本机没有 zstd 解码器（Python 3.14 以下且没装 zstandard、zstd 命令）")
    def test_raw_zstd_is_read_when_no_decompressed_dir(self):
        shutil.rmtree(self.path(*DECOMPRESSED))
        today = self.scan()["ranges"]["today"]
        # 坏的 .zstd 整个跳过，好的那份照读
        self.assertEqual((today["in"], today["sessions"]), (777000, 1))

    def test_final_message_replaces_usage_chunk_and_duplicates_across_files(self):
        day = self.scan()["days"]["2026-12-15"]
        # t1s1 块和消息只算一次、v4 文件里更晚的重复也不算；t1s2 只有块，照算；全 0 和缺 turn 的不算
        self.assertEqual(day["in"], 1000 + 300 + 800 + 500 + 200 + 50 + 400)

    def test_gateway_group_is_attributed_to_served_model_and_priced_in_usd(self):
        rows = {row["model_id"]: row for row in self.scan()["ranges"]["today"]["models"]}
        self.assertNotIn("group/demo-group", rows)
        pro = rows["deepseek/deepseek-v4-pro"]
        self.assertGreater(pro["cost"], 0)       # 网关那步按价格表计美元
        self.assertGreater(pro["cost_cny"], 0)   # t5s1 官方直连按人民币
        self.assertIn("deepseek-flash", rows)    # 回包模型是 auto 时沿用请求名
        for row in rows.values():
            self.assertEqual((row["pin"], row["pout"], row["pcr"]), (0, 0, 0))
        self.assertEqual(rows["deepseek-v4-flash"]["pref"], "Deepseek V4 Pro")
        self.assertEqual(rows["mystery-model-x"]["cost"], 0.0)

    def test_official_price_switches_by_call_time(self):
        days = self.scan()["days"]
        self.assertAlmostEqual(days["2026-08-16"]["cost_cny"], 0.0032)    # 切换前旧价
        self.assertAlmostEqual(days["2026-08-17"]["cost_cny"], 0.0065)    # 切换后周日低谷
        # 9-10：Flash 降价前高峰 0.013、降价后低谷 0.0052、Pro 低谷 0.0195
        self.assertAlmostEqual(days["2026-09-10"]["cost_cny"], 0.013 + 0.0052 + 0.0195)
        self.assertEqual(days["2026-09-10"]["cost"], 0.0)

    def test_speed_uses_retry_start(self):
        perf = self.scan()["ranges"]["today"]["perf"]
        self.assertEqual(perf["n"], 7)

    def test_cache_is_reused_and_refreshed_on_change(self):
        cold = self.scan()
        self.assertEqual(self.scan(), cold)
        path = self.path(*SESSION_A, "session.v4.jsonl")
        with open(path, "a", encoding="utf-8") as handle:
            handle.write(json.dumps({"type": "assistant/message", "time": 1797310000000, "data": {
                "turn": 9, "step": 1, "usage": {"inputTokens": 5, "outputTokens": 7},
                "message": {"source": {"model": "deepseek-v4-pro", "provider": "deepseek-official"}}}}) + "\n")
        os.utime(path, None)
        warm = self.scan()
        self.assertEqual(warm["ranges"]["all"]["in"], cold["ranges"]["all"]["in"] + 5)

    def test_configured_dirs(self):
        os.environ["TOKEI_DSH_DECOMPRESSED_DIR"] = self.path("missing")
        # 解压目录不在就读原始 .zstd；没有解码器时那份也读不了
        self.assertEqual(self.scan()["ranges"]["all"]["in"], 777000 if zstd_decoder_available() else 0)
        os.environ["TOKEI_DSH_DIR"] = self.path("missing-too")
        self.assertEqual(self.scan()["ranges"]["all"]["in"], 0)

    def test_unreadable_file_keeps_last_good_result(self):
        cold = self.scan()
        path = self.path(*SESSION_A, "session.jsonl")
        with open(path, "a", encoding="utf-8") as handle:
            handle.write("\n")   # 文件变了，下一轮要重读
        os.chmod(path, 0)
        self.addCleanup(os.chmod, path, 0o644)
        # 这一轮读不了：沿用上次读好的结果，而不是让这个会话的用量消失
        self.assertEqual(self.scan()["ranges"]["all"]["in"], cold["ranges"]["all"]["in"])
