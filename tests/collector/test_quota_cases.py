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



class DeveloperEnvironmentTest(unittest.TestCase):
    """守卫：开发机导出的密钥和目录变量不能影响样本结果，也不能进到请求里。"""

    def test_real_environment_is_not_passed_through(self):
        import os
        from unittest import mock
        planted = {"Z_AI_API_KEY": "planted-secret", "SUB2API_API_KEY": "planted-secret",
                   "OPENCODE_API_KEY": "planted-secret", "GROK_HOME": "/nonexistent/grok",
                   "XDG_DATA_HOME": "/nonexistent/xdg", "KIMI_CODE_HOME": "/nonexistent/kimi"}
        for source in ("zai", "sub2api", "opencode_go", "grok"):
            case_dir = quota_replay.case_dirs(source)[0]
            case = quota_replay.load_case(case_dir)
            with mock.patch.dict(os.environ, planted):
                actual = quota_replay.run_new(case)
            self.assertEqual(quota_replay.differences(quota_replay.load_expected(case_dir), actual), [])
            self.assertNotIn("planted-secret", repr(actual))


if __name__ == "__main__":
    unittest.main()
