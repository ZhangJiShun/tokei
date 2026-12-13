"""采集器容错：账本备份轮转、账本损坏降级、同步脱敏（Claude 多账号）、等锁超时、
供应商额度整体限时、scan memo 脚本指纹。"""
import fcntl
import hashlib
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

from test_codex_limits import USAGE, SCRIPT


def _ledger(n):
    return {"v": 1, "tools": {"claude": {"2026-10-03": {"in": n}}}}


class LedgerBackupRotationTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.path = Path(self.tmp.name, "ledger.json")
        patcher = mock.patch.object(USAGE, "_LEDGER_FILE", str(self.path))
        patcher.start()
        self.addCleanup(patcher.stop)

    def baks(self):
        return sorted(p.name for p in Path(self.tmp.name).glob("ledger.json.bak.*"))

    def test_first_save_has_nothing_to_back_up(self):
        self.assertTrue(USAGE._save_ledger(_ledger(1)))
        self.assertEqual(self.baks(), [])

    def test_rotation_keeps_three_newest_with_private_mode(self):
        with mock.patch.object(USAGE, "_LEDGER_BACKUP_MIN_INTERVAL", 0):
            for n in range(1, 7):
                self.assertTrue(USAGE._save_ledger(_ledger(n)))
        self.assertEqual(self.baks(), ["ledger.json.bak.1", "ledger.json.bak.2", "ledger.json.bak.3"])
        for i, expect in ((1, 5), (2, 4), (3, 3)):
            bak = Path(self.tmp.name, f"ledger.json.bak.{i}")
            self.assertEqual(json.loads(bak.read_text())["tools"]["claude"]["2026-10-03"]["in"], expect)
            self.assertEqual(bak.stat().st_mode & 0o777, 0o600)
        self.assertEqual(json.loads(self.path.read_text())["tools"]["claude"]["2026-10-03"]["in"], 6)

    def test_rotation_is_throttled_by_time(self):
        USAGE._save_ledger(_ledger(1))
        USAGE._save_ledger(_ledger(2))          # 建出 bak.1
        for n in range(3, 8):                   # 一小时内反复写盘不再轮转
            USAGE._save_ledger(_ledger(n))
        self.assertEqual(self.baks(), ["ledger.json.bak.1"])
        bak = Path(self.tmp.name, "ledger.json.bak.1")
        self.assertEqual(json.loads(bak.read_text())["tools"]["claude"]["2026-10-03"]["in"], 1)

    def test_unchanged_content_does_not_duplicate_backups(self):
        with mock.patch.object(USAGE, "_LEDGER_BACKUP_MIN_INTERVAL", 0):
            for _ in range(5):
                USAGE._save_ledger(_ledger(1))
        self.assertEqual(self.baks(), ["ledger.json.bak.1"])

    def test_corrupt_current_ledger_is_not_backed_up(self):
        USAGE._save_ledger(_ledger(1))
        USAGE._save_ledger(_ledger(2))
        good = Path(self.tmp.name, "ledger.json.bak.1").read_bytes()
        self.path.write_text("{")
        with mock.patch.object(USAGE, "_LEDGER_BACKUP_MIN_INTERVAL", 0):
            USAGE._save_ledger(_ledger(3))
        self.assertEqual(Path(self.tmp.name, "ledger.json.bak.1").read_bytes(), good)
        self.assertEqual(self.baks(), ["ledger.json.bak.1"])


class DegradedCollectorProcessTests(unittest.TestCase):
    def test_truncated_ledger_still_outputs_json_and_keeps_bytes(self):
        with tempfile.TemporaryDirectory() as home:
            Path(home, ".tokei").mkdir()
            ledger = Path(home, ".tokei", "ledger.json")
            ledger.write_bytes(b'{"v":1,"tools":{"claude":{"2026-')
            before = hashlib.sha256(ledger.read_bytes()).hexdigest()
            env = dict(os.environ, HOME=home, USERPROFILE=home, TOKEI_AUTO_PRICING="0")
            result = subprocess.run([sys.executable, str(SCRIPT), "--json", "--local-only", "--no-sync-snapshot"],
                                    env=env, capture_output=True, text=True, timeout=120)
            self.assertEqual(result.returncode, 0, result.stderr)
            payload = json.loads(result.stdout)
            self.assertIn("ledger", payload["_errors"])
            self.assertEqual(hashlib.sha256(ledger.read_bytes()).hexdigest(), before)
            self.assertEqual([p.name for p in Path(home, ".tokei").glob("ledger.json.bak*")], [])

    def test_degraded_run_does_not_write_sync_snapshot(self):
        with mock.patch.dict(USAGE._LEDGER_CACHE, readonly=True), \
             mock.patch.object(USAGE, "compute", return_value={"claude": {}}), \
             mock.patch.object(USAGE, "_pricing_metadata", return_value={}), \
             mock.patch.object(USAGE, "_schedule_pricing_refresh"), \
             mock.patch.object(USAGE, "_write_configured_sync_snapshot") as write, \
             mock.patch.object(sys, "argv", ["usage.30s.py", "--json"]):
            import contextlib, io
            with contextlib.redirect_stdout(io.StringIO()):
                USAGE.main_json()
            write.assert_not_called()
            self.assertEqual(USAGE.write_sync_snapshot(), 1)
            write.assert_not_called()


class SyncRedactionTests(unittest.TestCase):
    def test_claude_accounts_and_identity_are_dropped(self):
        payload = {"claude": {"q5": 12.0, "q7": 30.0, "q7_reset": 99, "ranges": {"today": {}},
                              "accounts": [{"org": "org-123", "number": 1, "live": True,
                                            "email": "a@example.com", "q5": 10.0}],
                              "email": "a@example.com"}}
        snapshot = USAGE._sync_safe_usage_payload(payload)
        self.assertNotIn("accounts", snapshot["claude"])
        self.assertNotIn("email", snapshot["claude"])
        self.assertEqual(snapshot["claude"]["q5"], 12.0)
        self.assertEqual(snapshot["claude"]["q7_reset"], 99)
        text = json.dumps(snapshot)
        self.assertNotIn("a@example.com", text)
        self.assertNotIn("org-123", text)
        self.assertIn("accounts", payload["claude"])   # 不改入参


class LockTimeoutTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        patcher = mock.patch.object(USAGE, "_SCAN_CACHE_FILE", str(Path(self.tmp.name, "cache.json")))
        patcher.start()
        self.addCleanup(patcher.stop)
        self.lock_path = f"{USAGE._SCAN_CACHE_FILE}.lock"

    def hold(self):
        fd = os.open(self.lock_path, os.O_WRONLY | os.O_CREAT, 0o600)
        fcntl.flock(fd, fcntl.LOCK_EX)
        self.addCleanup(os.close, fd)
        return fd

    def test_lock_file_times_out_instead_of_blocking(self):
        fd = self.hold()
        other = os.open(self.lock_path, os.O_WRONLY)
        self.addCleanup(os.close, other)
        started = time.monotonic()
        with self.assertRaises(OSError):
            USAGE._lock_file(other, timeout=0.3)
        self.assertLess(time.monotonic() - started, 3)
        fcntl.flock(fd, fcntl.LOCK_UN)
        USAGE._lock_file(other, timeout=0.3)    # 放开后能拿到

    def test_lock_file_gets_lock_released_during_wait(self):
        fd = self.hold()
        other = os.open(self.lock_path, os.O_WRONLY)
        self.addCleanup(os.close, other)
        threading.Timer(0.2, lambda: fcntl.flock(fd, fcntl.LOCK_UN)).start()
        USAGE._lock_file(other, timeout=5)

    def test_wrapper_runs_unlocked_and_flags_when_holder_is_stuck(self):
        self.hold()
        calls = []
        with mock.patch.object(USAGE, "_LOCK_WAIT_SECONDS", 0.3), \
             mock.patch.dict(USAGE._SCAN_LOCK_STATE, timed_out=False):
            result = USAGE._with_scan_cache_lock(lambda: calls.append(1) or "ran")()
            self.assertEqual(result, "ran")
            self.assertTrue(USAGE._SCAN_LOCK_STATE["timed_out"])

    def test_compute_reports_scan_lock_error(self):
        root = Path(self.tmp.name)
        self.hold()
        with mock.patch.object(USAGE, "_LOCK_WAIT_SECONDS", 0.3), \
             mock.patch.object(USAGE, "_LEDGER_FILE", str(root / "ledger.json")), \
             mock.patch.object(USAGE, "_DEFAULT_SCAN_CACHE_FILE", str(root / "cache.json")), \
             mock.patch.object(USAGE, "_LEGACY_SCAN_CACHE_FILE", str(root / "absent.json")), \
             mock.patch.dict(USAGE._LEDGER_CACHE, data=None, dirty=False, readonly=False):
            result = USAGE.compute(local_only=True)
        self.assertIn("scan_lock", result["_errors"])

    def test_compute_skips_cache_and_memo_writes_when_scan_lock_times_out(self):
        root = Path(self.tmp.name)
        self.hold()
        with mock.patch.object(USAGE, "_LOCK_WAIT_SECONDS", 0.3), \
             mock.patch.object(USAGE, "_LEDGER_FILE", str(root / "ledger.json")), \
             mock.patch.object(USAGE, "_DEFAULT_SCAN_CACHE_FILE", str(root / "cache.json")), \
             mock.patch.object(USAGE, "_LEGACY_SCAN_CACHE_FILE", str(root / "absent.json")), \
             mock.patch.object(USAGE, "_save_scan_cache") as save_cache, \
             mock.patch.object(USAGE, "_scan_memo_flush") as memo_flush, \
             mock.patch.dict(USAGE._LEDGER_CACHE, data=None, dirty=False, readonly=False):
            result = USAGE.compute(local_only=True)
        self.assertIn("scan_lock", result["_errors"])
        save_cache.assert_not_called()
        memo_flush.assert_not_called()
        self.assertFalse((root / "cache.json").exists())
        self.assertFalse((root / "scan_memo.json").exists())

    def test_default_wait_is_below_app_timeout(self):
        self.assertLess(USAGE._LOCK_WAIT_SECONDS, 180)

    def test_scan_lock_timeout_skips_codex_event_writes_checkpoints_and_gc(self):
        root = Path(self.tmp.name)
        sessions = root / "codex_sessions" / "2026" / "12" / "13"
        sessions.mkdir(parents=True)
        now_iso = USAGE.datetime.now(USAGE.timezone.utc).isoformat()
        rollout = sessions / "rollout-2026-12-13T10-00-00-lock.jsonl"
        rollout.write_text(
            "\n".join([
                json.dumps({"timestamp": now_iso, "type": "session_meta",
                            "payload": {"id": "lock-s1", "cwd": "/tmp/p"}}),
                json.dumps({"timestamp": now_iso, "type": "turn_context",
                            "payload": {"model": "gpt-5.5"}}),
                json.dumps({"timestamp": now_iso, "type": "event_msg", "payload": {
                    "type": "token_count",
                    "info": {
                        "total_token_usage": {"input_tokens": 120, "cached_input_tokens": 0,
                                              "output_tokens": 15, "reasoning_output_tokens": 0},
                        "last_token_usage": {"input_tokens": 120, "cached_input_tokens": 0,
                                             "output_tokens": 15, "reasoning_output_tokens": 0},
                    },
                }}),
            ]) + "\n",
            encoding="utf-8",
        )
        # 预置一个孤儿 Codex 事件文件（超过 30 天）与一个不兼容版本的 manifest，
        # 验证无锁时既不会写入新事件，也不会清理孤儿或整目录删掉。
        events_dir = Path(USAGE._codex_event_cache_dir())
        events_dir.mkdir(parents=True)
        orphan = events_dir / ("a" * 64 + ".jsonl")
        orphan.write_text('["old"]\n', encoding="utf-8")
        old_stamp = time.time() - 30 * 86400
        os.utime(orphan, (old_stamp, old_stamp))

        shard_dir = Path(USAGE._scan_shard_dir())
        shard_dir.mkdir(parents=True)
        manifest = shard_dir / "manifest.json"
        manifest.write_text(json.dumps({"format": 1, "shards": {}, "meta": {"v": 1}}), encoding="utf-8")

        dsh_dir = root / "dsh_sessions"
        stray = dsh_dir / "p1" / "s1" / "session.jsonl"
        stray.parent.mkdir(parents=True)
        stray.write_text("{}\n", encoding="utf-8")
        os.utime(stray, (old_stamp, old_stamp))
        (dsh_dir / "manifest.json").write_text("{}", encoding="utf-8")

        self.hold()
        with mock.patch.object(USAGE, "_LOCK_WAIT_SECONDS", 0.2), \
             mock.patch.object(USAGE, "_CODEX_SCAN_CHECKPOINT_INTERVAL", 0.0), \
             mock.patch.object(USAGE, "CODEX_DIR", str(root / "codex_sessions")), \
             mock.patch.object(USAGE, "CODEX_ARCHIVED_DIR", str(root / "absent_archived")), \
             mock.patch.object(USAGE, "DEEPSEEK_HARNESS_DIR", str(dsh_dir)), \
             mock.patch.object(USAGE, "_LEDGER_FILE", str(root / "ledger.json")), \
             mock.patch.object(USAGE, "_DEFAULT_SCAN_CACHE_FILE", str(root / "cache.json")), \
             mock.patch.object(USAGE, "_LEGACY_SCAN_CACHE_FILE", str(root / "absent.json")), \
             mock.patch.object(USAGE, "_write_sharded_scan_cache") as write_shards, \
             mock.patch.dict(USAGE._LEDGER_CACHE, data={"v": 1, "tools": {}},
                             dirty=False, urgent=False, readonly=False):
            result = USAGE.compute(local_only=True)

        self.assertIn("scan_lock", result["_errors"])
        self.assertEqual(result["codex"]["ranges"]["all"]["in"], 120)
        write_shards.assert_not_called()
        self.assertEqual([p.name for p in events_dir.iterdir()], [orphan.name])
        self.assertTrue(stray.exists())
        self.assertFalse((root / "cache_gc.json").exists())
        self.assertFalse((root / "scan_memo.json").exists())
        self.assertEqual(json.loads(manifest.read_text())["meta"]["v"], 1)

    def test_record_pricing_changes_skips_write_when_lock_times_out(self):
        self.hold()
        with mock.patch.object(USAGE, "_LOCK_WAIT_SECONDS", 0.2), \
             mock.patch.object(USAGE, "_write_sharded_scan_cache") as write_shards:
            USAGE._record_pricing_changes(["claude-sonnet-4.6"])
        write_shards.assert_not_called()
        self.assertFalse(Path(USAGE._scan_shard_dir()).exists())


class ProviderQuotaDeadlineTests(unittest.TestCase):
    def test_stuck_provider_does_not_block_the_rest(self):
        release = threading.Event()
        self.addCleanup(release.set)
        errors = {}
        with mock.patch.object(USAGE, "_PROVIDER_QUOTA_TOTAL_TIMEOUT", 0.3), \
             mock.patch.object(USAGE, "_provider_quota_enabled", side_effect=lambda n: n in ("zed", "zai")), \
             mock.patch.object(USAGE, "scan_zed_quota", side_effect=lambda: release.wait(30) or {}), \
             mock.patch.object(USAGE, "scan_zai_quota", return_value={"plan": "ok"}):
            started = time.monotonic()
            result = USAGE.scan_provider_quotas(errors)
        self.assertLess(time.monotonic() - started, 5)
        self.assertEqual(result["zai"], {"plan": "ok"})
        self.assertEqual(result["zed"], {})
        self.assertIn("TimeoutError", errors["zed_quota"])


class ScanMemoScriptIdentityTests(unittest.TestCase):
    def test_identity_follows_content_not_mtime(self):
        with tempfile.TemporaryDirectory() as tmp:
            a = Path(tmp, "a.py"); b = Path(tmp, "b.py")
            a.write_text("# same\n"); b.write_text("# same\n")
            os.utime(b, (1, 1))
            ids = []
            for path in (a, b):
                with mock.patch.object(USAGE, "__file__", str(path)):
                    ids.append(USAGE._script_content_identity())
            self.assertEqual(ids[0], ids[1])
            b.write_text("# changed parser\n")
            USAGE._SCRIPT_IDENTITY.pop(str(b), None)
            with mock.patch.object(USAGE, "__file__", str(b)):
                self.assertNotEqual(USAGE._script_content_identity(), ids[0])

    def test_context_no_longer_contains_mtime(self):
        context = USAGE._scan_memo_context()
        self.assertIsInstance(context["script"], str)


if __name__ == "__main__":
    unittest.main()
