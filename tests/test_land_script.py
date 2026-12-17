import re
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "land.sh"


class LandScriptTests(unittest.TestCase):
    def setUp(self):
        self.text = SCRIPT.read_text(encoding="utf-8")

    def test_script_parses_and_is_executable(self):
        subprocess.run(["bash", "-n", str(SCRIPT)], check=True)
        self.assertTrue(SCRIPT.stat().st_mode & 0o111, "land.sh 要有执行权限")

    def test_never_touches_the_public_repo(self):
        """公开仓只走 scripts/publish-public.sh；land.sh 里连 origin 这个词都不该出现。"""
        self.assertIsNone(re.search(r"\borigin\b", self.text), "land.sh 不能出现 origin（公开仓只走 publish-public.sh）")
        self.assertIsNone(re.search(r"git[^\n]*\bpush\b(?![^\n]*\bprivate\b)", self.text), "push 只能推 private")
        self.assertIn("push -q private", self.text)

    def test_merge_is_fast_forward_only_and_history_is_never_rewritten(self):
        self.assertIn("merge --ff-only", self.text)
        code = "\n".join(l for l in self.text.splitlines() if not l.lstrip().startswith("#"))
        for banned in ("reset --hard", "push -f", "push --force", "push --force-with-lease", "git stash", "checkout .", "git clean", ".env"):
            self.assertNotIn(banned, code, f"land.sh 不该出现 {banned}")

    def test_dry_run_stops_before_merge_push_and_install(self):
        dry_exit = self.text.index('if [ "$DRY" -eq 1 ]; then\n    echo ""')
        for step in ("merge --ff-only", "push -q private", "dev-install.sh\""):
            self.assertGreater(self.text.index(step, dry_exit), dry_exit, f"{step} 必须在演习退出点之后")

    def test_checks_run_in_order(self):
        order = ["upstream_residue.py --check", "swift build", "test-parallel.py", "merge --ff-only", "push -q private", "dev-install.sh\""]
        positions = [self.text.index(o, self.text.index("STEP=\"第 3 步")) for o in order]
        self.assertEqual(positions, sorted(positions))


if __name__ == "__main__":
    unittest.main()
