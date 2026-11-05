"""采集器空闲路径：干净扫描缓存不再走 compute()；锁住 MiniMax 仍只按文件名/offset。"""
import contextlib
import io
import json
import os
import tempfile
import unittest
from unittest import mock

try:
    from .test_codex_limits import USAGE
    from .test_minimax import MiniMaxHome, log_line
except ImportError:
    from test_codex_limits import USAGE
    from test_minimax import MiniMaxHome, log_line


class CollectorIdleGuardTests(unittest.TestCase):
    def test_dashboard_skips_compute_when_scan_cache_is_clean(self):
        cache = {"v": USAGE._SCAN_CACHE_VERSION, "_dirty": False}
        with mock.patch.object(USAGE, "_load_scan_cache", return_value=cache), \
             mock.patch.object(USAGE, "compute") as collect, \
             mock.patch.object(USAGE, "build_daily_costs", return_value={}), \
             mock.patch.object(USAGE, "build_wrapped", return_value={}):
            USAGE.build_dashboard()
        collect.assert_not_called()

    def test_dashboard_computes_when_scan_cache_is_dirty(self):
        with mock.patch.object(USAGE, "_load_scan_cache", side_effect=[
                 {"_dirty": True}, {"_dirty": False},
             ]), \
             mock.patch.object(USAGE, "compute") as collect, \
             mock.patch.object(USAGE, "build_daily_costs", return_value={}), \
             mock.patch.object(USAGE, "build_wrapped", return_value={}):
            USAGE.build_dashboard()
        collect.assert_called_once_with()

    def test_projects_skips_compute_when_scan_cache_is_clean(self):
        cache = {"v": USAGE._SCAN_CACHE_VERSION, "_dirty": False}
        with mock.patch.object(USAGE, "_load_scan_cache", return_value=cache), \
             mock.patch.object(USAGE, "compute") as collect, \
             contextlib.redirect_stdout(io.StringIO()):
            USAGE.projects()
        collect.assert_not_called()

    def test_projects_computes_when_scan_cache_is_dirty(self):
        with mock.patch.object(USAGE, "_load_scan_cache", side_effect=[
                 {"_dirty": True}, {"_dirty": False},
             ]), \
             mock.patch.object(USAGE, "compute") as collect, \
             contextlib.redirect_stdout(io.StringIO()):
            USAGE.projects()
        collect.assert_called_once_with()

    def test_quota_detail_skips_compute_when_snapshot_and_cache_are_fresh(self):
        payload = {tool: {} for tool, _ in USAGE._QUOTA_TOOLS}
        cache = {"_dirty": False}
        with tempfile.TemporaryDirectory() as home:
            path = os.path.join(home, ".tokei", "last_usage.json")
            os.makedirs(os.path.dirname(path))
            with open(path, "w", encoding="utf-8") as handle:
                json.dump(payload, handle)
            with mock.patch.object(USAGE, "HOME", home), \
                 mock.patch.object(USAGE, "_load_scan_cache", return_value=cache), \
                 mock.patch.object(USAGE, "compute") as collect:
                actual, actual_cache = USAGE._quota_detail_inputs()
        self.assertEqual(actual, payload)
        self.assertIs(actual_cache, cache)
        collect.assert_not_called()


class MiniMaxLogIdentityTests(unittest.TestCase):
    def test_same_name_same_size_rewrite_is_not_reread(self):
        """模型日志只记文件名/offset：同名同长轮转不会从头再读（10 月审查 P2，现行为）。"""
        with tempfile.TemporaryDirectory() as tmp:
            home = MiniMaxHome(tmp)
            first = log_line("s1", "t1", "MiniMax-M3")
            home.log("runtime-same.log", first)
            offsets, pending = {}, {}
            USAGE._minimax_read_turn_models(str(home.logs), offsets, pending, now=1)
            self.assertEqual(set(pending), {"t1"})
            rewritten = log_line("s1", "t2", "MiniMax-M3")
            self.assertEqual(len(rewritten), len(first))
            (home.logs / "runtime-same.log").write_text(rewritten, encoding="utf-8")
            USAGE._minimax_read_turn_models(str(home.logs), offsets, pending, now=2)
            self.assertNotIn("t2", pending)
            self.assertEqual(set(pending), {"t1"})
            self.assertEqual(offsets["runtime-same.log"], len(first))


if __name__ == "__main__":
    unittest.main()
