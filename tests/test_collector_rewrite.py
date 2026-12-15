"""把 tests/collector/ 里新采集器的测试并进全量测试和 scripts/test-fast.sh。

tests/collector/ 故意不放 __init__.py：否则它会以包名 collector 被导入，遮住仓库根目录的
collector 包。这里按文件逐个载入它的测试模块。
"""

import glob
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
