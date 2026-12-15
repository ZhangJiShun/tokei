"""额度来源：新采集器对每份录好的样本，结果必须与旧脚本当时算出的 expected.json 逐字段相同。

比的是返回值、发出的请求、跑过的命令和写下的状态文件。每份样本一个测试；样本和生成办法见 quota_replay.py。
"""

import re
import unittest

import quota_replay


class QuotaCaseTest(unittest.TestCase):
    def test_cases_exist(self):
        self.assertTrue(quota_replay.case_dirs(), "没有找到额度样本")


def _make_test(case_dir):
    def test(self):
        case = quota_replay.load_case(case_dir)
        expected = quota_replay.load_expected(case_dir)
        self.assertIsNotNone(expected, "缺 expected.json：先跑 scripts/collector_compare.py --quotas --write-golden")
        actual = quota_replay.run_new(case)
        diffs = quota_replay.differences(expected, actual, case["_name"])
        self.assertEqual(diffs, [], "\n".join(diffs))
    return test


for _dir in quota_replay.case_dirs():
    _name = re.sub(r"\W+", "_", quota_replay.load_case(_dir)["_name"]).strip("_")
    setattr(QuotaCaseTest, f"test_case_{_name}", _make_test(_dir))


if __name__ == "__main__":
    unittest.main()
