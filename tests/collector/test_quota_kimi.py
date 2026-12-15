"""Kimi 额度：place() 照旧脚本 _compute_locked 把读数拆进 result["kimicode"]（回放样本只比 fetch 的返回值）。"""

import unittest

from collector.quotas import kimi

IDENTITY = "b" * 64


class KimiPlaceTest(unittest.TestCase):
    def test_fields_and_identity(self):
        result = {"kimicode": {"ranges": {}}}
        kimi.place(result, {"p5": 42.0, "pw": 100.0, "r5": 1, "rw": 2, "p5_stale": False, "pw_stale": True,
                            "q_updated": 1765760400, "plan": "LEVEL_ADVANCED", "_identity": IDENTITY})
        self.assertEqual(result["kimicode"], {"ranges": {}, "p5": 42.0, "pw": 100.0, "r5": 1, "rw": 2,
                                              "q_updated": 1765760400, "p5_stale": False, "pw_stale": True,
                                              "plan": "LEVEL_ADVANCED"})
        self.assertEqual(result["quota_identity"], {"kimicode": IDENTITY})

    def test_no_reading_matches_old_defaults(self):
        # 旧脚本查询出错或没有读数时用 _kimi_quota_values(None)：百分比和时刻为空、过期标记为 False
        result = {}
        kimi.place(result, {})
        self.assertEqual(result["kimicode"], {"p5": None, "pw": None, "r5": None, "rw": None, "q_updated": None,
                                              "p5_stale": False, "pw_stale": False, "plan": None})
        self.assertNotIn("quota_identity", result)


if __name__ == "__main__":
    unittest.main()
