"""Kimi Code 采集：样本含协议 1（子代理、重复消息）、协议 1.5（state.json、毫秒时间）、两种并存的镜像会话和旧目录。"""

import json
import os

from collector.tools import kimicode
from rewrite_support import CollectorTestCase


class KimiCodeTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.install_home("kimicode")

    def scan(self):
        return kimicode.scan(self.book, self.ranges, cache_dir=self.cache)

    def test_fixture_totals(self):
        result = self.scan()
        total = result["ranges"]["all"]
        self.assertEqual((total["in"], total["out"], total["cr"], total["cw"]), (10360, 2220, 36100, 2300))
        self.assertEqual(total["sessions"], 4)
        self.assertEqual(total["cost"], 0.0)
        self.assertEqual(sorted(result["days"]), ["2026-10-01", "2026-11-20", "2026-12-02", "2026-12-10",
                                                  "2026-12-12", "2026-12-14", "2026-12-15"])
        # 今天：sess-p1 和 sess-p15 午夜后那条
        self.assertEqual(result["ranges"]["today"]["in"], 1730)
        self.assertEqual(result["ranges"]["today"]["sessions"], 2)

    def test_protocol_one_dedupes_messages_per_agent_and_skips_mirror_dirs(self):
        day = self.scan()["days"]["2026-12-15"]
        # 主代理 m-1 记一次（重复行不算），子代理同名 m-1 另算，无 ID 的照算，全 0 跳过；
        # 协议 1.5 那条模型名为空白的也在这天；server/events 里的 99999 不读
        self.assertEqual((day["in"], day["out"], day["cr"], day["cw"]), (1200 + 400 + 50 + 80, 300 + 90 + 20 + 10,
                                                                         6000, 800))
        self.assertEqual(day["sessions"], ["sess-p1", "sess-p15"])

    def test_protocol_one_point_five_uses_state_id_and_models(self):
        result = self.scan()
        self.assertEqual(result["days"]["2026-12-14"]["sessions"], ["sess-p15"])
        names = [row["name"] for row in result["ranges"]["all"]["models"]]
        self.assertEqual(names, ["Kimi K2.5", "Kimi K2.6"])

    def test_root_wire_drops_records_mirrored_from_agent_wire(self):
        day = self.scan()["days"]["2026-12-10"]
        # 代理 wire 两条各 500；根 wire 镜像了这两条，只多出 500（时刻不同）、60、70
        self.assertEqual(day["in"], 1000 + 500 + 60 + 70)
        self.assertEqual(day["cr"], 6000)

    def test_cache_is_reused_and_refreshed_on_change(self):
        cold = self.scan()
        self.assertEqual(self.scan(), cold)
        wire = self.path(".kimi-code", "sessions", "a1b2c3", "sess-p1", "wire.jsonl")
        with open(wire, "a") as handle:
            handle.write(json.dumps({"timestamp": cold_epoch(), "message": {"type": "StatusUpdate", "payload": {
                "message_id": "m-new", "token_usage": {"input_other": 5, "output": 7}}}}) + "\n")
        os.utime(wire, None)
        warm = self.scan()
        self.assertEqual(warm["ranges"]["all"]["in"], cold["ranges"]["all"]["in"] + 5)
        self.assertEqual(warm["ranges"]["all"]["out"], cold["ranges"]["all"]["out"] + 7)

    def test_configured_root_replaces_defaults(self):
        os.environ["TOKEI_KIMI_DIR"] = self.path(".kimi")
        result = self.scan()
        self.assertEqual(result["ranges"]["all"]["in"], 2300)
        self.assertEqual(result["ranges"]["all"]["sessions"], 1)


def cold_epoch():
    return 1797310000   # 2026-12-15 本地时间
