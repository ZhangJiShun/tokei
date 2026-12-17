"""旧脚本 usage.30s.py 的加载器（临时文件，等旧脚本删除时一起删）。

别组的老测试还在 `from test_codex_limits import USAGE`，由发起会话统一改成从这里导入。
"""
import atexit
import importlib.util
import json
import os
import shutil
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "usage.30s.py"

# usage.30s.py 在导入时就把 HOME 展开成 ~/.codex、~/.tokei/ledger.json 等路径常量,
# 必须在 exec_module 之前换成沙箱,否则真实账本会把毕生用量并进 scan 结果。
_SANDBOX_HOME = tempfile.mkdtemp(prefix="tokei-test-home-")
os.environ["HOME"] = _SANDBOX_HOME
os.environ["USERPROFILE"] = _SANDBOX_HOME
os.environ.setdefault("TOKEI_AUTO_PRICING", "0")
# 测试里绝不启动真实的 agy：/usage 探测只认这个（不存在的）路径。子进程会继承它。
os.environ["TOKEI_AGY_BIN"] = os.path.join(_SANDBOX_HOME, "no-agy-in-tests")
atexit.register(shutil.rmtree, _SANDBOX_HOME, True)

SPEC = importlib.util.spec_from_file_location("tokei_usage", SCRIPT)
USAGE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(USAGE)

# ledger_reconcile 会兜底回填"仅账本有"的天,进程内缓存不清会让前一个用例的天数漏进后一个。
_TESTCASE_RUN = unittest.TestCase.run


def _run_with_clean_ledger(self, *args, **kwargs):
    USAGE._LEDGER_CACHE["data"] = None
    USAGE._LEDGER_CACHE["dirty"] = False
    USAGE._LEDGER_CACHE["readonly"] = False
    return _TESTCASE_RUN(self, *args, **kwargs)


unittest.TestCase.run = _run_with_clean_ledger


class _Response:
    def __init__(self, payload, url=None):
        self.payload = json.dumps(payload).encode()
        self.url = url or USAGE._CODEX_USAGE_URL

    def __enter__(self):
        return self

    def __exit__(self, *_):
        return False

    def geturl(self):
        return self.url

    def read(self, limit):
        return self.payload[:limit]
