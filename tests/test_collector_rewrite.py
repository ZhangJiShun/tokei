"""把 tests/collector/ 里新采集器的测试并进全量测试和 scripts/test-fast.sh。

tests/collector/ 故意不放 __init__.py：否则它会以包名 collector 被导入，遮住仓库根目录的
collector 包。这里按文件逐个载入它的测试模块。
"""

import glob
import subprocess
import unittest
import importlib
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
SUITE_DIR = os.path.join(HERE, "collector")
REPO = os.path.dirname(HERE)


def load_tests(loader, standard_tests, pattern):
    for path in (SUITE_DIR, REPO):
        if path in sys.path:
            sys.path.remove(path)
        sys.path.insert(0, path)
    for path in sorted(glob.glob(os.path.join(SUITE_DIR, "test_*.py"))):
        module = importlib.import_module(os.path.splitext(os.path.basename(path))[0])
        standard_tests.addTests(loader.loadTestsFromModule(module))
    return standard_tests


class FixturesAreCommittedTests(unittest.TestCase):
    """测试样本必须全部入库：被 .gitignore 挡住的样本只在作者本机存在，别人那里测试会失败。"""

    def test_no_fixture_is_ignored(self):
        try:
            out = subprocess.run(
                ["git", "ls-files", "--others", "--ignored", "--exclude-standard", "--", "tests/collector/fixtures"],
                cwd=REPO, capture_output=True, text=True, check=True,
            ).stdout.split()
        except (OSError, subprocess.CalledProcessError):
            self.skipTest("不在 git 仓库里")
        ignored = [p for p in out if "__pycache__" not in p]
        self.assertEqual(ignored, [], "这些测试样本被 .gitignore 忽略了，改忽略规则让它们能提交：%s" % ignored)

