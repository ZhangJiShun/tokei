"""速度样本的新参数（第 2 批加的）：含等待、合并样本数、推算标记；默认行为不变。"""

import unittest

from collector.core import perf


class PerfSampleTests(unittest.TestCase):
    def test_default_counts_one_plain_sample(self):
        stats = {}
        self.assertTrue(perf.add_sample(stats, "m", 500, 5.0, 1.0))
        self.assertEqual(stats["m"]["n"], 1)
        self.assertNotIn("en", stats["m"])
        self.assertNotIn("estimated", stats["m"])

    def test_wait_samples_and_estimated(self):
        stats = {}
        self.assertTrue(perf.add_sample(stats, "m", 900, 9.0, includes_wait=True, samples=3, estimated=True))
        self.assertEqual((stats["m"]["n"], stats["m"]["en"], stats["m"]["estimated"]), (3, 3, 3))

    def test_samples_below_one_rejected(self):
        stats = {}
        self.assertFalse(perf.add_sample(stats, "m", 500, 5.0, samples=0))
        self.assertEqual(stats, {})
