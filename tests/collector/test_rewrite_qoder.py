"""Qoder 系列采集：QoderWork、Qoder IDE（要在配置里打开）、Qoder CLI 国际版和国内版。"""

import json
import os

from collector.tools import qoder
from rewrite_support import CollectorTestCase


class QoderTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.install_home("qoder")

    def test_qoderwork(self):
        result = qoder.scan_work(self.book, self.ranges, cache_dir=self.cache)
        total = result["ranges"]["all"]
        self.assertEqual((total["in"], total["out"], total["calls"], total["sessions"], total["sub_agents"]),
                         (37000, 2640, 4, 3, 3))
        self.assertAlmostEqual(total["ctx"], 30.0)
        self.assertEqual(result["ranges"]["today"]["calls"], 2)

    def test_qoder_ide_enabled_and_disabled(self):
        result = qoder.scan_ide(self.book, self.ranges, cache_dir=self.cache)
        total = result["ranges"]["all"]
        self.assertEqual((total["in"], total["cached"], total["sessions"], total["sub_agents"], total["calls"]),
                         (21500 + 1200 - 15000, 15000, 2, 1, 3))
        with open(self.path(".tokei", "config.json"), "w") as handle:
            json.dump({"qoder_ide_enabled": False}, handle)
        off = qoder.scan_ide(self.book, self.ranges, cache_dir=self.cache)
        self.assertNotIn("days", off)
        self.assertEqual(off["ranges"]["all"]["calls"], 0)

    def test_qoder_cli(self):
        result = qoder.scan_cli(self.book, self.ranges, cache_dir=self.cache)
        total = result["ranges"]["all"]
        self.assertEqual((total["in"], total["out"], total["cr"], total["cw"], total["calls"], total["usage_calls"]),
                         (10100, 1580, 27500, 2400, 5, 4))
        self.assertEqual((total["sessions"], total["sub_agents"], total["turns"]), (1, 1, 2))
        self.assertAlmostEqual(total["credits"], 3.1)
        self.assertTrue(all(row["pin"] == 0.0 and row["cost"] == 0 for row in total["models"]))
        self.assertEqual(qoder.scan_cli(self.book, self.ranges, cache_dir=self.cache), result)

    def test_qoder_cli_cn_reads_its_own_folder(self):
        total = qoder.scan_cli_cn(self.book, self.ranges, cache_dir=self.cache)["ranges"]["all"]
        self.assertEqual((total["in"], total["out"], total["calls"]), (3000, 60, 1))

    def test_cli_skips_non_object_lines(self):
        # 旧脚本遇到 JSON 数组行会整个采集出错；新代码只跳过这一行
        path = self.path(".qoder", "projects", "-work-extra", "extra.jsonl")
        os.makedirs(os.path.dirname(path))
        with open(path, "w") as handle:
            handle.write("[1, 2]\n")
            handle.write(json.dumps({"type": "assistant", "timestamp": "2026-12-15T03:00:00Z", "message": {
                "id": "m-x", "model": "qwen3.8-max", "usage": {"input_tokens": 70, "output_tokens": 7}}}) + "\n")
        before = 10100
        total = qoder.scan_cli(self.book, self.ranges, cache_dir=self.cache)["ranges"]["all"]
        self.assertEqual(total["in"], before + 70)

    def test_merge_response_keeps_bigger_tokens_and_union(self):
        first = {"id": "r", "in": 10, "out": 1, "cr": 0, "cw": 0, "credits": 0.5, "tools": ["a"], "est": 3,
                 "usage_available": True, "model": None, "start": 5, "end": 9}
        second = {"id": "r", "in": 10, "out": 50, "cr": 0, "cw": 0, "credits": 0.2, "tools": ["b"], "est": 1,
                  "usage_available": False, "model": "m", "start": 4, "end": 12}
        merged = qoder.merge_response(first, second)
        self.assertEqual((merged["out"], merged["credits"], merged["tools"], merged["est"], merged["start"],
                          merged["end"], merged["model"]), (50, 0.5, ["a", "b"], 3, 4, 12, "m"))

    def test_estimate_tokens(self):
        self.assertEqual(qoder.estimate_tokens("你好abcd"), 3)
        self.assertEqual(qoder.estimate_tokens(None), 0.0)
