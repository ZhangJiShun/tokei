"""Antigravity 额度：样本回放覆盖不到的几处——会话库 WAL 的各种写入判断、真实起进程与超时清理。"""

import os
import sys
import tempfile
import time
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))

from collector.quotas import antigravity, antigravity_probe as probe  # noqa: E402


class WalActivityTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.wal = os.path.join(self.dir, "a.db-wal")
        with open(self.wal, "wb") as handle:
            handle.write(b"x" * 10)
        os.utime(self.wal, (1000.0, 1000.0))

    def test_first_run_only_sets_baseline(self):
        state = {}
        self.assertEqual(probe.wal_activity(state, 1100.0, [self.dir]),
                         {"in_use": False, "became_active": False})
        self.assertEqual(state["wal_stamps"], {self.wal: {"size": 10, "mtime": 1000.0}})
        self.assertTrue(state["wal_primed"])

    def test_new_wal_after_baseline_counts_if_recent(self):
        state = {"wal_primed": True}
        self.assertTrue(probe.wal_activity(state, 1200.0, [self.dir])["became_active"])
        state = {"wal_primed": True}
        self.assertFalse(probe.wal_activity(state, 1400.0, [self.dir])["in_use"])

    def test_mtime_advance_with_same_size_counts(self):
        state = {"wal_stamps": {self.wal: {"size": 10, "mtime": 999.0}}}
        result = probe.wal_activity(state, 5000.0, [self.dir])
        self.assertEqual(result, {"in_use": True, "became_active": True})
        self.assertEqual(state["last_growth_at"], 5000.0)
        # 下一轮没再写：仍在 300 秒内算在用，但不是“刚转为在用”
        self.assertEqual(probe.wal_activity(state, 5100.0, [self.dir]),
                         {"in_use": True, "became_active": False})

    def test_legacy_size_only_state(self):
        state = {"wal_sizes": {self.wal: 4}}
        self.assertTrue(probe.wal_activity(state, 5000.0, [self.dir])["in_use"])
        self.assertNotIn("wal_sizes", state)

    def test_empty_wal_ignored(self):
        open(self.wal, "wb").close()
        state = {"wal_stamps": {self.wal: {"size": 10, "mtime": 1.0}}}
        self.assertFalse(probe.wal_activity(state, 5000.0, [self.dir])["in_use"])


class ProcessParsingTest(unittest.TestCase):
    def test_modes(self):
        self.assertEqual(antigravity.process_mode("/x/agy acp --gemini-dir /d"), "acp")
        self.assertEqual(antigravity.process_mode("/x/agy -p /usage --output-format json"), "print")
        self.assertEqual(antigravity.process_mode("agy"), "cli")
        self.assertIsNone(antigravity.process_mode("/bin/zsh -c agy -p hi"))
        self.assertEqual(antigravity.process_mode(
            "/Applications/Antigravity.app/Contents/Resources/bin/language_server --standalone"), "ide")

    def test_probe_flag(self):
        rows = antigravity.parse_processes("7 /x/agy -p /usage --output-format json\n8 /x/agy -p hello\n")
        self.assertEqual([row["probe"] for row in rows], [True, False])


class SpawnTest(unittest.TestCase):
    """真实起一个自己的子进程：超时后整组被清掉，不留孙进程。"""

    def test_timeout_kills_own_group(self):
        system = probe.System()
        started = {}
        result = system.spawn(["/bin/sh", "-c", "sleep 30 & echo hi; wait"], 0.5, None, dict(os.environ),
                              on_start=lambda proc: started.setdefault("pgid", proc.pid))
        self.assertTrue(result["timed_out"])
        self.assertIn(b"hi", result["stdout"])
        deadline = time.monotonic() + 3
        while system.group_alive(started["pgid"]) and time.monotonic() < deadline:
            time.sleep(0.05)
        self.assertFalse(system.group_alive(started["pgid"]))

    def test_normal_exit(self):
        result = probe.System().spawn(["/bin/echo", "agy 1.2.3"], 5, None, dict(os.environ))
        self.assertFalse(result["timed_out"])
        self.assertEqual(probe.parse_version(result["stdout"]), (1, 2, 3))


if __name__ == "__main__":
    unittest.main()
