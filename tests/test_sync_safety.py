"""同步快照写入与 App 同步入口的安全约束（规格见 docs/app-spec/sync.md）。"""
import copy, datetime, io, json, os, pathlib, stat
import unittest.mock as mock
import codex_support  # noqa: F401  先把 tests/collector 放进导入路径
from _swift_harness import SRC, sync_source_text
from collector import pricing_update, shell, sync
from collector.tools import SCANNERS
from rewrite_support import CollectorTestCase


class SnapshotCase(CollectorTestCase):
    """HOME 和状态目录都在临时目录，配置、账本、周期锚点都是真文件。"""

    def setUp(self):
        super().setUp()
        self.state = os.path.join(self.work, "state")
        os.makedirs(self.state)
        patcher = mock.patch.dict(os.environ, {"TOKEI_HOME": self.state, "TOKEI_AUTO_PRICING": "0"})
        patcher.start()
        self.addCleanup(patcher.stop)

    def configure(self, sync_dir, device="test-device"):
        pathlib.Path(self.state, "config.json").write_text(
            json.dumps({"sync_dir": str(sync_dir), "device_id": device}), encoding="utf-8")
class SyncSnapshotSafetyTests(SnapshotCase):
    def test_app_starts_auto_sync_later_and_surfaces_the_git_outcome(self):
        store = (SRC / "AppStore.swift").read_text(encoding="utf-8")
        sync = sync_source_text()
        # 启动后延迟 5 秒才第一次自动同步，结果显示在界面上
        self.assertIn("autoSyncStartupWorkItem", store)
        self.assertIn("DispatchQueue.main.asyncAfter(deadline: .now() + 5", store)
        self.assertIn('@Published var syncStatus = ""', store)
        # 同步结果带退出原因回到界面；推送只推审计过的提交号，不再盲推 HEAD、不吞错误
        for needle in ("completion:", "@escaping (GitSyncResult) -> Void"):
            self.assertIn(needle, sync)
        self.assertIn('g push origin "${audited}:refs/heads/main"', sync)
        self.assertNotIn("push origin HEAD", sync)
        self.assertNotIn("2>/dev/null; git push", sync)
    def test_symlinked_snapshot_is_replaced_not_followed(self):
        outside = pathlib.Path(self.work) / "outside.json"
        outside.write_text("untouched", encoding="utf-8")
        sync_dir = pathlib.Path(self.work) / "repo"
        sync_dir.mkdir()
        link = sync_dir / "mac.json"
        link.symlink_to(outside)

        self.assertTrue(sync.write_file(str(sync_dir), "mac", {"n": 1}))

        self.assertEqual(outside.read_text(encoding="utf-8"), "untouched")
        self.assertTrue(link.is_file() and not link.is_symlink())
        self.assertEqual(json.loads(link.read_text(encoding="utf-8")), {"n": 1})
        self.assertEqual(stat.S_IMODE(link.stat().st_mode), 0o600)
    def test_device_names_that_escape_or_break_the_file_name_are_refused(self):
        sync_dir = pathlib.Path(self.work) / "repo"
        sync_dir.mkdir()
        for bad in ("../outside", "nested/name", "back\\slash", "tab\tname", "nul\0name", ".", "..", "", "x" * 129):
            with self.subTest(name=bad):
                self.assertFalse(sync.write_file(str(sync_dir), bad, {"n": 1}))
        self.assertFalse((pathlib.Path(self.work) / "outside.json").exists())
        self.assertEqual(os.listdir(sync_dir), [])
    def test_unicode_and_spaces_are_valid_device_names(self):
        sync_dir = pathlib.Path(self.work)
        self.assertTrue(sync.write_file(str(sync_dir), "家里的 MacBook", {"n": 2}))
        self.assertEqual(json.loads((sync_dir / "家里的 MacBook.json").read_text(encoding="utf-8")), {"n": 2})
    def test_snapshot_reuses_existing_file_name_case(self):
        # macOS 文件系统不分大小写：已有 Mac-A.json 时写 mac-a，要覆盖原文件而不是另起一个
        sync_dir = pathlib.Path(self.work) / "repo"
        sync_dir.mkdir()
        (sync_dir / "Mac-A.json").write_text("{}", encoding="utf-8")
        self.assertTrue(sync.write_file(str(sync_dir), "mac-a", {"n": 3}))
        self.assertEqual(sorted(p.name for p in sync_dir.iterdir()), ["Mac-A.json"])
        self.assertEqual(json.loads((sync_dir / "Mac-A.json").read_text(encoding="utf-8")), {"n": 3})

    def test_no_sync_snapshot_flag_skips_writer_but_json_output_is_unchanged(self):
        for flag, expect_write in (("--no-sync-snapshot", False), (None, True)):
            args = ["--json", "--local-only"] + ([flag] if flag else [])
            with self.subTest(args=args), mock.patch.object(sync, "write_configured") as writer, \
                    mock.patch.object(pricing_update, "schedule_refresh"):
                out = io.StringIO()
                self.assertEqual(shell.dispatch(args, {"claude": SCANNERS["claude"]}, out=out), 0)
            self.assertIn("claude", json.loads(out.getvalue()))
            self.assertEqual(writer.called, expect_write)

    def test_write_sync_exit_code_follows_the_writer(self):
        for written, code in ((True, 0), (False, 1)):
            with self.subTest(written=written), mock.patch.object(sync, "write_configured", return_value=written):
                self.assertEqual(sync.write_sync({}), code)

    def test_snapshot_carries_ledger_and_copilot_daily_cost(self):
        today = datetime.date.today().isoformat()
        for cost in (0.0, 1.25):
            with self.subTest(copilot_cost=cost):
                sync_dir = pathlib.Path(self.work) / f"sync-{cost}"
                sync_dir.mkdir()
                self.configure(sync_dir)
                ledger = {"tools": {"copilot": {today: {"out": 13, "reason": 7, "credits": 2, "cost": cost}}}}
                pathlib.Path(self.state, "ledger.json").write_text(json.dumps(ledger), encoding="utf-8")
                self.assertEqual(sync.write_sync({}), 0)
                snap = json.loads((sync_dir / "test-device.json").read_text(encoding="utf-8"))
                self.assertEqual((snap["_device"], snap["_ledger"]), ("test-device", ledger))
                self.assertIsInstance(snap["_ts"], int)
                self.assertIn("today", snap["_range_bounds"])
                [row] = snap["_dashboard"]["daily"]
                self.assertEqual((row["date"], row["copilot"], row["total"], row["tokens"]), (today, cost, cost, 20))
    def test_sync_snapshot_strips_claude_account_anchors_and_keeps_tool_anchors(self):
        anchors = {
            "codex": [{"reset": 1700000000, "max_used": 40.0}],
            "claude@org-uuid-1": [{"reset": 1700000000, "max_used": 77.0}],
            "claude@org-uuid-2": [{"reset": 1700000000, "max_used": 15.0}],
        }
        sanitized = sync.safe_payload({"_quota_anchors": anchors})
        self.assertEqual(sanitized["_quota_anchors"], {"codex": anchors["codex"]})
        self.assertEqual(sync.safe_payload({"_quota_anchors": {"claude@org-uuid-1": [{"reset": 1}]}}), {})

        sync_dir = pathlib.Path(self.work) / "sync"
        sync_dir.mkdir()
        self.configure(sync_dir)
        pathlib.Path(self.state, "quota_cycles.json").write_text(json.dumps({"anchors": anchors}), encoding="utf-8")
        self.assertEqual(sync.write_sync({}), 0)
        snapshot = json.loads((sync_dir / "test-device.json").read_text(encoding="utf-8"))
        self.assertEqual(snapshot["_quota_anchors"], {"codex": anchors["codex"]})

    def test_sync_safe_payload_never_mutates_input_and_handles_malformed_fields(self):
        payload = {
            "_errors": {
                "antigravity_quota": "http://127.0.0.1:9999/secret",
                "opencode_go_quota": "token=abc",
                "claude": "network timeout",
            },
            "codex": {"account": {"email": "alice@example.invalid"}, "ranges": {"today": {"in": 10}}},
            "claude": {"accounts": [{"org": "org-1"}], "q5": 12, "ranges": {"today": {"in": 20}}},
            "kimicode": {"p5": 10, "pw": 20, "plan": "pro", "ranges": {"today": {"in": 30}}},
            "devin": {"quota": {"email": "devin@example.invalid"}, "ranges": {}},
            "minimax": {"quota": {"account": "acct"}, "ranges": {}},
            "opencode": {"quota": {"pct": 50}, "ranges": {}},
            "_quota_anchors": {
                "claude@org-uuid-1": [{"reset": 1700000000}],
                "codex": [{"reset": 1700000000}],
            },
        }
        original = copy.deepcopy(payload)
        sanitized = sync.safe_payload(payload)
        self.assertEqual(payload, original, "safe_payload 不得原地修改调用方传入的字典")
        self.assertEqual(sanitized["_errors"], {"claude": "network timeout"})
        self.assertNotIn("account", sanitized["codex"])
        self.assertNotIn("accounts", sanitized["claude"])
        self.assertEqual(sanitized["kimicode"], {"ranges": {"today": {"in": 30}}})

        malformed = {"_errors": "not-a-dict", "kimicode": None, "codex": []}
        malformed_copy = copy.deepcopy(malformed)
        out = sync.safe_payload(malformed)
        self.assertEqual(malformed, malformed_copy)
        self.assertEqual(out["_errors"], "not-a-dict")
