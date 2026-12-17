"""采集器容错（新采集器 collector/）：账本备份轮转、账本损坏降级、同步脱敏（Claude 多账号）、
等账本锁超时、供应商额度整体限时、整工具结果复用的代码指纹。

新采集器没有旧脚本那把“扫描缓存锁”：各工具的增量缓存各自原子写，只有历史账本（core/ledger.py）持锁写盘，
所以锁超时的几条改测账本锁；逐条对照见 docs/collector-spec/coverage.md。"""
import fcntl
import hashlib
import io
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

_HERE = os.path.dirname(os.path.abspath(__file__))
for _path in (os.path.join(_HERE, "collector"), os.path.dirname(_HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)

from collector import quotas as quota_sources  # noqa: E402
from collector import shell, sync  # noqa: E402
from collector.core import ledger as ledger_module  # noqa: E402
from collector.core import memo  # noqa: E402
from collector.core.ledger import Ledger  # noqa: E402
from collector.core.output import collect  # noqa: E402
from collector.quotas.context import Context  # noqa: E402
from collector.tools import SCANNERS  # noqa: E402
from rewrite_support import (CODEX_FIXTURE, CollectorTestCase, fixed_book, fixed_ranges,  # noqa: E402
                             read_lines, write_lines)

REPO = os.path.dirname(_HERE)


def _ledger(n):
    return {"v": 1, "tools": {"claude": {"2026-10-03": {"in": n}}}}


class LedgerBackupRotationTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.path = Path(self.tmp.name, "ledger.json")
        self.ledger = Ledger(str(self.path))

    def save(self, n):
        return self.ledger._save(_ledger(n))

    def baks(self):
        return sorted(p.name for p in Path(self.tmp.name).glob("ledger.json.bak.*"))

    def test_first_save_has_nothing_to_back_up(self):
        self.assertTrue(self.save(1))
        self.assertEqual(self.baks(), [])

    def test_rotation_keeps_three_newest_with_private_mode(self):
        with mock.patch.object(ledger_module, "BACKUP_MIN_INTERVAL", 0):
            for n in range(1, 7):
                self.assertTrue(self.save(n))
        self.assertEqual(self.baks(), ["ledger.json.bak.1", "ledger.json.bak.2", "ledger.json.bak.3"])
        for i, expect in ((1, 5), (2, 4), (3, 3)):
            bak = Path(self.tmp.name, f"ledger.json.bak.{i}")
            self.assertEqual(json.loads(bak.read_text())["tools"]["claude"]["2026-10-03"]["in"], expect)
            self.assertEqual(bak.stat().st_mode & 0o777, 0o600)
        self.assertEqual(json.loads(self.path.read_text())["tools"]["claude"]["2026-10-03"]["in"], 6)

    def test_rotation_is_throttled_by_time(self):
        self.save(1)
        self.save(2)                    # 建出 bak.1
        for n in range(3, 8):           # 一小时内反复写盘不再轮转
            self.save(n)
        self.assertEqual(self.baks(), ["ledger.json.bak.1"])
        bak = Path(self.tmp.name, "ledger.json.bak.1")
        self.assertEqual(json.loads(bak.read_text())["tools"]["claude"]["2026-10-03"]["in"], 1)

    def test_unchanged_content_does_not_duplicate_backups(self):
        with mock.patch.object(ledger_module, "BACKUP_MIN_INTERVAL", 0):
            for _ in range(5):
                self.save(1)
        self.assertEqual(self.baks(), ["ledger.json.bak.1"])

    def test_corrupt_current_ledger_is_not_backed_up(self):
        self.save(1)
        self.save(2)
        good = Path(self.tmp.name, "ledger.json.bak.1").read_bytes()
        self.path.write_text("{")
        with mock.patch.object(ledger_module, "BACKUP_MIN_INTERVAL", 0):
            self.save(3)
        self.assertEqual(Path(self.tmp.name, "ledger.json.bak.1").read_bytes(), good)
        self.assertEqual(self.baks(), ["ledger.json.bak.1"])


class DegradedCollectorProcessTests(CollectorTestCase):
    def test_truncated_ledger_still_outputs_json_and_keeps_bytes(self):
        with tempfile.TemporaryDirectory() as home:
            Path(home, ".tokei").mkdir()
            ledger = Path(home, ".tokei", "ledger.json")
            ledger.write_bytes(b'{"v":1,"tools":{"claude":{"2026-')
            before = hashlib.sha256(ledger.read_bytes()).hexdigest()
            env = {key: value for key, value in os.environ.items()
                   if key not in ("TOKEI_HOME", "TOKEI_COLLECTOR_CACHE_DIR")}
            env.update(HOME=home, USERPROFILE=home, TOKEI_AUTO_PRICING="0", TOKEI_NO_SCAN_MEMO="1")
            result = subprocess.run([sys.executable, "-m", "collector", "--json", "--local-only",
                                     "--no-sync-snapshot"],
                                    cwd=REPO, env=env, capture_output=True, text=True, timeout=120)
            self.assertEqual(result.returncode, 0, result.stderr)
            payload = json.loads(result.stdout)
            self.assertIn("ledger", payload["_errors"])
            self.assertEqual(hashlib.sha256(ledger.read_bytes()).hexdigest(), before)
            self.assertEqual([p.name for p in Path(home, ".tokei").glob("ledger.json.bak*")], [])

    def test_degraded_run_does_not_write_sync_snapshot(self):
        tokei_home = os.path.join(self.work, "tokei-home")
        sync_dir = os.path.join(self.work, "sync")
        os.makedirs(tokei_home)
        os.makedirs(sync_dir)
        with open(os.path.join(tokei_home, "config.json"), "w", encoding="utf-8") as handle:
            json.dump({"device_id": "mac", "sync_dir": sync_dir}, handle)
        Path(tokei_home, "ledger.json").write_bytes(b'{"v":1,"tools":{"claude":')
        out = io.StringIO()
        with mock.patch.dict(os.environ, {"TOKEI_HOME": tokei_home, "TOKEI_AUTO_PRICING": "0"}):
            code = shell.run_json(["--json", "--local-only"], {"claude": SCANNERS["claude"]},
                                  out=out, cache_dir=self.cache)
            self.assertEqual(code, 0)
            self.assertIn("ledger", json.loads(out.getvalue())["_errors"])
            self.assertEqual(os.listdir(sync_dir), [])
            # --write-sync 同样拒绝：账本没读出来时本轮数据不完整
            self.assertEqual(shell.run_write_sync({"claude": SCANNERS["claude"]}, cache_dir=self.cache), 1)
            self.assertEqual(os.listdir(sync_dir), [])


class SyncRedactionTests(unittest.TestCase):
    def test_claude_accounts_and_identity_are_dropped(self):
        payload = {"claude": {"q5": 12.0, "q7": 30.0, "q7_reset": 99, "ranges": {"today": {}},
                              "accounts": [{"org": "org-123", "number": 1, "live": True,
                                            "email": "a@example.com", "q5": 10.0}],
                              "email": "a@example.com"}}
        snapshot = sync.safe_payload(payload)
        self.assertNotIn("accounts", snapshot["claude"])
        self.assertNotIn("email", snapshot["claude"])
        self.assertEqual(snapshot["claude"]["q5"], 12.0)
        self.assertEqual(snapshot["claude"]["q7_reset"], 99)
        text = json.dumps(snapshot)
        self.assertNotIn("a@example.com", text)
        self.assertNotIn("org-123", text)
        self.assertIn("accounts", payload["claude"])   # 不改入参


class LockTimeoutTests(CollectorTestCase):
    """账本锁（<账本>.lock）被别的进程占着：等一阵就放弃，绝不无限阻塞，也绝不在没拿到锁时写账本。"""

    def setUp(self):
        super().setUp()
        self.ledger_path = os.path.join(self.work, "ledger.json")
        self.lock_path = f"{self.ledger_path}.lock"

    def hold(self):
        fd = os.open(self.lock_path, os.O_WRONLY | os.O_CREAT, 0o600)
        fcntl.flock(fd, fcntl.LOCK_EX)
        self.addCleanup(os.close, fd)
        return fd

    def test_lock_times_out_instead_of_blocking(self):
        fd = self.hold()
        other = os.open(self.lock_path, os.O_WRONLY)
        self.addCleanup(os.close, other)
        started = time.monotonic()
        with mock.patch.object(ledger_module, "LOCK_WAIT_SECONDS", 0.3):
            with self.assertRaises(OSError):
                ledger_module._lock(other)
            self.assertLess(time.monotonic() - started, 3)
            fcntl.flock(fd, fcntl.LOCK_UN)
            ledger_module._lock(other)    # 放开后能拿到

    def test_lock_gets_lock_released_during_wait(self):
        fd = self.hold()
        other = os.open(self.lock_path, os.O_WRONLY)
        self.addCleanup(os.close, other)
        threading.Timer(0.2, lambda: fcntl.flock(fd, fcntl.LOCK_UN)).start()
        with mock.patch.object(ledger_module, "LOCK_WAIT_SECONDS", 5):
            ledger_module._lock(other)

    def test_flush_gives_up_quietly_and_stays_pending_when_holder_is_stuck(self):
        """旧脚本“无锁照跑并标记超时”：新采集器没有扫描锁，账本写盘拿不到锁就不写、保持待写，下一轮再试。"""
        self.hold()
        book = Ledger(self.ledger_path).open()
        book.reconcile("claude", {"2026-10-03": {"in": 5}})
        self.assertTrue(book.dirty)
        with mock.patch.object(ledger_module, "LOCK_WAIT_SECONDS", 0.3):
            self.assertIsNone(book.flush())
        self.assertTrue(book.dirty)
        self.assertFalse(os.path.exists(self.ledger_path))

    def test_collect_stays_complete_and_leaves_the_ledger_alone_when_lock_times_out(self):
        self.hold()
        book = Ledger(self.ledger_path)
        with mock.patch.object(ledger_module, "LOCK_WAIT_SECONDS", 0.3):
            result = collect(SCANNERS, ["claude"], cache_dir=self.cache, ledger=book)
        self.assertEqual(result["errors"], {})            # 拿不到锁只是这一轮不落盘，不算出错
        self.assertIn("ranges", result["claude"])
        self.assertTrue(book.dirty)
        self.assertFalse(os.path.exists(self.ledger_path))

    def test_default_wait_is_below_app_timeout(self):
        self.assertLess(ledger_module.LOCK_WAIT_SECONDS, 180)

    def test_lock_timeout_keeps_codex_data_and_cache_writes_working(self):
        """旧脚本锁超时要跳过 Codex 事件文件、分片和清理；新采集器的缓存各工具自己原子写，不受账本锁影响。"""
        write_lines(os.path.join(self.codex_sessions(), "2026", "12", "10", os.path.basename(CODEX_FIXTURE)),
                    read_lines(CODEX_FIXTURE))
        self.hold()
        book = Ledger(self.ledger_path)
        with mock.patch.object(ledger_module, "LOCK_WAIT_SECONDS", 0.2):
            result = collect(SCANNERS, ["codex"], cache_dir=self.cache, ledger=book)
        self.assertEqual(result["errors"], {})
        self.assertEqual(result["codex"]["ranges"]["all"]["in"], 71706 - 49280)
        self.assertTrue(os.path.isfile(os.path.join(self.cache, "codex.json")))   # 增量缓存照常写
        self.assertFalse(os.path.exists(self.ledger_path))
        self.assertTrue(book.dirty)

    def test_unfinished_flush_is_written_by_the_next_round_once_the_lock_is_free(self):
        fd = self.hold()
        book = Ledger(self.ledger_path).open()
        book.reconcile("claude", {"2026-10-03": {"in": 5}})
        with mock.patch.object(ledger_module, "LOCK_WAIT_SECONDS", 0.2):
            self.assertIsNone(book.flush())
        fcntl.flock(fd, fcntl.LOCK_UN)
        self.assertIsNone(book.flush())
        self.assertFalse(book.dirty)
        self.assertEqual(json.loads(Path(self.ledger_path).read_text())["tools"]["claude"]["2026-10-03"]["in"], 5)


class ProviderQuotaDeadlineTests(unittest.TestCase):
    def test_stuck_provider_does_not_block_the_rest(self):
        release = threading.Event()
        self.addCleanup(release.set)
        zed = mock.Mock(fetch=lambda ctx: release.wait(30) or {})
        zai = mock.Mock(fetch=lambda ctx: {"plan": "ok"})
        modules = {"zed": zed, "zai": zai}
        with mock.patch.object(quota_sources, "module", side_effect=lambda name: modules[name]):
            started = time.monotonic()
            values, errors = quota_sources.run(["zed", "zai"], Context({}), timeout=0.3)
        self.assertLess(time.monotonic() - started, 5)
        self.assertEqual(values["zai"], {"plan": "ok"})
        self.assertEqual(values["zed"], {})
        self.assertIn("TimeoutError", errors["zed_quota"])

    def test_total_timeout_default_leaves_room_below_the_app_timeout(self):
        self.assertLess(quota_sources.TOTAL_TIMEOUT + ledger_module.LOCK_WAIT_SECONDS, 180)


class ScanMemoCodeIdentityTests(unittest.TestCase):
    """旧脚本的“脚本内容指纹”换成 core/memo.py 的采集器代码指纹：只认内容，不认修改时间。"""

    def fingerprint(self, root):
        with mock.patch.object(memo, "__file__", os.path.join(root, "core", "memo.py")), \
             mock.patch.dict(memo._CODE, clear=True):
            return memo.code_fingerprint()

    def make_tree(self, tmp, name, text):
        root = Path(tmp, name)
        (root / "core").mkdir(parents=True)
        (root / "core" / "memo.py").write_text("# memo\n")
        (root / "tools.py").write_text(text)
        return str(root)

    def test_identity_follows_content_not_mtime(self):
        with tempfile.TemporaryDirectory() as tmp:
            a = self.make_tree(tmp, "a", "# same\n")
            b = self.make_tree(tmp, "b", "# same\n")
            os.utime(os.path.join(b, "tools.py"), (1, 1))
            self.assertEqual(self.fingerprint(a), self.fingerprint(b))
            Path(b, "tools.py").write_text("# changed parser\n")
            self.assertNotEqual(self.fingerprint(b), self.fingerprint(a))

    def test_fingerprint_is_stable_for_the_real_collector_and_context_has_no_mtime(self):
        value = memo.code_fingerprint()
        self.assertIsInstance(value, str)
        self.assertEqual(memo.code_fingerprint(), value)
        context = memo._context(fixed_book(), fixed_ranges())
        self.assertEqual(context["code"], value)
        self.assertNotIn("mtime", json.dumps(context))


if __name__ == "__main__":
    unittest.main()
