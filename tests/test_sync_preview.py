import argparse
import importlib.util
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SPEC = importlib.util.spec_from_file_location("sync_preview", Path(__file__).resolve().parents[1] / "scripts/sync_preview.py")
P = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(P)


class SyncPreviewTests(unittest.TestCase):
    def fake_git(self, repo, *args, check=True):
        self.calls.append(args)
        text, status = "", 0
        if args[0] == "rev-parse":
            text = ("a" if args[-1] == "HEAD^{commit}" else "b") * 40 + "\n"
        elif args[0] == "for-each-ref":
            text = "refs/heads/glass-redesign " + "a" * 40 + "\n"
        elif args[0] == "status":
            text = " M usage.30s.py\n"
        elif args[0] == "config":
            status = 1
        elif args[:2] == ("worktree", "list"):
            text = "" if self.removed else "worktree " + self.generated + "\n"
        elif args[:2] == ("worktree", "remove"):
            self.removed = True
        elif args[:2] == ("worktree", "add"):
            self.generated = args[-2]
            Path(self.generated).mkdir()
            Path(self.generated, "example.swift").write_bytes(b"<<<<<<< HEAD\na\n=======\nb\n>>>>>>> upstream\n")
        elif args[0] == "merge":
            if self.merge_failure:
                raise RuntimeError("mock merge failed")
            status = 1
        elif args[0] == "diff" and "--diff-filter=U" in args:
            text = "example.swift\0"
        return subprocess.CompletedProcess(args, status, text, "")

    def setUp(self):
        self.calls, self.generated, self.merge_failure, self.removed = [], "", False, False
        self.args = argparse.Namespace(repo=".", remote="upstream", ref="upstream/main", offline=True, dry_run=False)

    def test_dry_run_never_creates_worktree_or_fetches(self):
        self.args.dry_run = True
        with mock.patch.object(P, "git", side_effect=self.fake_git):
            report = P.preview(self.args)
        self.assertTrue(report["refs_unchanged"])
        self.assertTrue(report["uncommitted_excluded"])
        self.assertFalse(any(call[0] in {"worktree", "fetch", "merge"} for call in self.calls))

    def test_conflicts_are_reported_and_only_generated_worktree_removed(self):
        with mock.patch.object(P, "git", side_effect=self.fake_git):
            report = P.preview(self.args)
        self.assertEqual(report["conflicts"], [{"file": "example.swift", "blocks": 1}])
        self.assertIn(("merge", "--no-commit", "--no-ff", "b" * 40), self.calls)
        removals = [call for call in self.calls if call[:2] == ("worktree", "remove")]
        self.assertEqual(removals, [("worktree", "remove", "--force", self.generated)])
        self.assertFalse(Path(self.generated).exists())

    def test_cleanup_also_runs_on_trial_error(self):
        self.merge_failure = True
        with mock.patch.object(P, "git", side_effect=self.fake_git):
            with self.assertRaisesRegex(RuntimeError, "mock merge"):
                P.preview(self.args)
        self.assertTrue(any(call[:2] == ("worktree", "remove") for call in self.calls))

    def test_reference_cannot_be_a_command_option(self):
        self.args.ref = "--bad"
        with mock.patch.object(P, "git") as git:
            with self.assertRaises(RuntimeError):
                P.preview(self.args)
            git.assert_not_called()

    def test_git_disables_hooks_and_hides_transport_errors(self):
        with mock.patch.object(P.subprocess, "run", return_value=subprocess.CompletedProcess([], 1, "", "secret-url")) as run:
            with self.assertRaisesRegex(RuntimeError, r"^git fetch failed \(exit 1\)$"):
                P.git(Path("."), "fetch", "upstream")
        command = run.call_args.args[0]
        self.assertIn("core.hooksPath=/dev/null", command)
        self.assertIn("--no-optional-locks", command)

    def test_conflict_marker_count_does_not_count_middle_or_end(self):
        self.assertEqual(P.conflict_blocks(b"<<<<<<< HEAD\n=======\n>>>>>>> upstream\n<<<<<<< branch\n"), 2)

    def test_worktree_registration_resolves_directory_alias(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "real").mkdir()
            (root / "alias").symlink_to(root / "real", target_is_directory=True)
            self.assertTrue(P.is_registered(["worktree " + str(root / "real/checkout")], root / "alias/checkout"))
