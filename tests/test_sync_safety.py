"""同步快照写入与 App 同步入口的安全约束（规格见 docs/app-spec/sync.md）。"""
import contextlib
import copy
import io
import json
import os
import stat
import sys
import tempfile
import unittest
from datetime import date
from pathlib import Path
from unittest import mock

try:
    from .test_codex_limits import USAGE
    from ._swift_harness import SRC, sync_source_text
except ImportError:
    from test_codex_limits import USAGE
    from _swift_harness import SRC, sync_source_text


def _snapshot_config(sync_dir, device="test-device"):
    return {"sync_dir": str(sync_dir), "device_id": device}


@contextlib.contextmanager
def _collector_stubbed(config, ledger=None, anchors=None):
    """write_sync_snapshot 所需的采集结果全部打桩，只留快照拼装与落盘是真的。"""
    with mock.patch.object(USAGE, "compute", return_value={}), \
         mock.patch.object(USAGE, "_pricing_metadata", return_value={}), \
         mock.patch.object(USAGE, "_load_quota_anchors", return_value=anchors or {}), \
         mock.patch.object(USAGE, "_load_tokei_config", return_value=config), \
         mock.patch.object(USAGE, "_load_scan_cache", return_value={}), \
         mock.patch.object(USAGE, "_load_ledger", return_value=ledger if ledger is not None else {"tools": {}}):
        yield


class SyncSnapshotSafetyTests(unittest.TestCase):
    def test_app_starts_auto_sync_later_and_surfaces_the_git_outcome(self):
        store = (SRC / "AppStore.swift").read_text(encoding="utf-8")
        sync = sync_source_text()
        # 启动后延迟 5 秒才第一次自动同步，结果显示在界面上
        self.assertIn("autoSyncStartupWorkItem", store)
        self.assertIn("DispatchQueue.main.asyncAfter(deadline: .now() + 5", store)
        self.assertIn('@Published var syncStatus = ""', store)
        # 同步结果带退出原因回到界面；推送只推审计过的提交号，不再盲推 HEAD、不吞错误
        self.assertIn("completion: @escaping (GitSyncResult) -> Void", sync)
        self.assertIn('g push origin "${audited}:refs/heads/main"', sync)
        self.assertNotIn("push origin HEAD", sync)
        self.assertNotIn("2>/dev/null; git push", sync)

    def test_symlinked_snapshot_is_replaced_not_followed(self):
        with tempfile.TemporaryDirectory() as tmp:
            outside = Path(tmp) / "outside.json"
            outside.write_text("untouched", encoding="utf-8")
            sync_dir = Path(tmp) / "repo"
            sync_dir.mkdir()
            link = sync_dir / "mac.json"
            link.symlink_to(outside)

            self.assertTrue(USAGE._write_sync_snapshot(str(sync_dir), "mac", {"n": 1}))

            self.assertEqual(outside.read_text(encoding="utf-8"), "untouched")
            self.assertTrue(link.is_file() and not link.is_symlink())
            self.assertEqual(json.loads(link.read_text(encoding="utf-8")), {"n": 1})
            if not USAGE._IS_WINDOWS:
                self.assertEqual(stat.S_IMODE(link.stat().st_mode), 0o600)

    def test_device_names_that_escape_or_break_the_file_name_are_refused(self):
        with tempfile.TemporaryDirectory() as tmp:
            sync_dir = Path(tmp) / "repo"
            sync_dir.mkdir()
            for bad in ("../outside", "nested/name", "back\\slash", "tab\tname", "nul\0name", ".", "..", "", "x" * 129):
                with self.subTest(name=bad):
                    self.assertFalse(USAGE._write_sync_snapshot(str(sync_dir), bad, {"n": 1}))
            self.assertFalse((Path(tmp) / "outside.json").exists())
            self.assertEqual([p for p in os.listdir(sync_dir)], [])

    def test_unicode_and_spaces_are_valid_device_names(self):
        with tempfile.TemporaryDirectory() as tmp:
            sync_dir = Path(tmp)
            self.assertTrue(USAGE._write_sync_snapshot(str(sync_dir), "家里的 MacBook", {"n": 2}))
            self.assertEqual(json.loads((sync_dir / "家里的 MacBook.json").read_text(encoding="utf-8")), {"n": 2})

    def test_snapshot_reuses_existing_file_name_case(self):
        # macOS 文件系统不分大小写：已有 Mac-A.json 时写 mac-a，要覆盖原文件而不是另起一个
        with tempfile.TemporaryDirectory() as tmp:
            sync_dir = Path(tmp)
            (sync_dir / "Mac-A.json").write_text("{}", encoding="utf-8")
            self.assertTrue(USAGE._write_sync_snapshot(str(sync_dir), "mac-a", {"n": 3}))
            names = sorted(p.name for p in sync_dir.iterdir())
            self.assertEqual(names, ["Mac-A.json"])
            self.assertEqual(json.loads((sync_dir / "Mac-A.json").read_text(encoding="utf-8")), {"n": 3})

    def test_no_sync_snapshot_flag_skips_writer_but_json_output_is_unchanged(self):
        for argv, expect_write in ((["usage.30s.py", "--json", "--no-sync-snapshot"], False),
                                   (["usage.30s.py", "--json"], True)):
            with self.subTest(argv=argv), \
                 mock.patch.object(USAGE, "compute", return_value={"n": 4}), \
                 mock.patch.object(USAGE, "_load_json", return_value={}), \
                 mock.patch.object(USAGE, "_write_configured_sync_snapshot") as writer, \
                 mock.patch.object(sys, "argv", argv), \
                 contextlib.redirect_stdout(io.StringIO()) as out:
                USAGE.main_json()
            self.assertEqual(json.loads(out.getvalue())["n"], 4)
            self.assertEqual(writer.called, expect_write)

    def test_write_sync_snapshot_exit_code_follows_the_writer(self):
        for written, code in ((True, 0), (False, 1)):
            with self.subTest(written=written), \
                 mock.patch.object(USAGE, "compute", return_value={}), \
                 mock.patch.object(USAGE, "_load_json", return_value={}), \
                 mock.patch.object(USAGE, "_write_configured_sync_snapshot", return_value=written):
                self.assertEqual(USAGE.write_sync_snapshot(), code)

    def test_snapshot_carries_ledger_and_copilot_daily_cost(self):
        today = date.today().isoformat()
        for cost in (0, 1.25):
            with self.subTest(cost=cost), tempfile.TemporaryDirectory() as tmp:
                ledger = {"tools": {"copilot": {today: {"out": 13, "reason": 7, "credits": 2, "cost": cost}}}}
                with _collector_stubbed(_snapshot_config(tmp), ledger=ledger):
                    self.assertEqual(USAGE.write_sync_snapshot(), 0)
                snap = json.loads((Path(tmp) / "test-device.json").read_text(encoding="utf-8"))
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
        sanitized = USAGE._sync_safe_usage_payload({"_quota_anchors": anchors})
        self.assertEqual(sanitized["_quota_anchors"], {"codex": anchors["codex"]})
        self.assertEqual(
            USAGE._sync_safe_usage_payload({"_quota_anchors": {"claude@org-uuid-1": [{"reset": 1}]}}),
            {},
        )

        with tempfile.TemporaryDirectory() as tmp:
            config = {"sync_dir": tmp, "device_id": "test-device"}
            with mock.patch.object(USAGE, "compute", return_value={}), \
                 mock.patch.object(USAGE, "_pricing_metadata", return_value={}), \
                 mock.patch.object(USAGE, "_load_quota_anchors", return_value=anchors), \
                 mock.patch.object(USAGE, "_load_tokei_config", return_value=config), \
                 mock.patch.object(USAGE, "_load_scan_cache", return_value={}), \
                 mock.patch.object(USAGE, "_load_ledger", return_value={"tools": {}}):
                self.assertEqual(USAGE.write_sync_snapshot(), 0)
            snapshot = json.loads((Path(tmp) / "test-device.json").read_text(encoding="utf-8"))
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
        sanitized = USAGE._sync_safe_usage_payload(payload)
        self.assertEqual(payload, original, "_sync_safe_usage_payload 不得原地修改调用方传入的字典")
        self.assertEqual(sanitized["_errors"], {"claude": "network timeout"})
        self.assertNotIn("account", sanitized["codex"])
        self.assertNotIn("accounts", sanitized["claude"])
        self.assertEqual(sanitized["kimicode"], {"ranges": {"today": {"in": 30}}})

        malformed = {"_errors": "not-a-dict", "kimicode": None, "codex": []}
        malformed_copy = copy.deepcopy(malformed)
        out = USAGE._sync_safe_usage_payload(malformed)
        self.assertEqual(malformed, malformed_copy)
        self.assertEqual(out["_errors"], "not-a-dict")


if __name__ == "__main__":
    unittest.main()
