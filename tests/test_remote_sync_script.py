"""远程设备同步脚本（install.sh 与 README 生成的同一份）只提交本机快照。"""
import json
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

FAKE_COLLECTOR = """\
import json, os
cfg = json.load(open(os.path.expanduser("~/.tokei/config.json")))
path = os.path.join(os.path.expanduser(cfg["sync_dir"]), cfg["device_id"] + ".json")
with open(path, "w") as f:
    json.dump({"_device": cfg["device_id"], "value": 1}, f)
"""


def extract_install_script(text):
    match = re.search(r"<<'TOKEI_SYNC_SCRIPT_EOF'\n(.*?)\nTOKEI_SYNC_SCRIPT_EOF\n", text, re.S)
    assert match, "install.sh 中找不到同步脚本"
    return match.group(1) + "\n"


def extract_readme_script(text):
    match = re.search(r"cat > ~/\.tokei/tokei-sync\.sh <<'TOKEI_SYNC_SCRIPT_EOF'\n(.*?)\nTOKEI_SYNC_SCRIPT_EOF\n", text, re.S)
    assert match, "README 中找不到同步脚本"
    return match.group(1) + "\n"


def git(args, cwd, env=None):
    return subprocess.run(["git", *args], cwd=cwd, env=env, check=True,
                          capture_output=True, text=True).stdout


class RemoteSyncScriptTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.home = self.root / "home"
        self.tokei = self.home / ".tokei"
        self.sync = self.tokei / "sync"
        self.origin = self.root / "origin.git"
        self.env = {
            "HOME": str(self.home),
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "GIT_CONFIG_GLOBAL": str(self.root / "gitconfig"),
            "GIT_CONFIG_NOSYSTEM": "1",
        }
        (self.root / "gitconfig").write_text(
            "[user]\n\tname = Tokei Test\n\temail = tokei-test@example.invalid\n"
            "[commit]\n\tgpgsign = false\n[init]\n\tdefaultBranch = main\n")
        self.tokei.mkdir(parents=True)
        git(["init", "--bare", "--initial-branch=main", str(self.origin)], self.root, self.env)
        git(["clone", str(self.origin), str(self.sync)], self.root, self.env)
        (self.sync / "peer.json").write_text('{"_device":"peer"}')
        git(["add", "peer.json"], self.sync, self.env)
        git(["commit", "-m", "seed"], self.sync, self.env)
        git(["push", "origin", "HEAD:main"], self.sync, self.env)
        (self.tokei / "tokei-collector.pyz").write_text(FAKE_COLLECTOR)
        (self.tokei / "config.json").write_text(json.dumps(
            {"sync_dir": str(self.sync), "device_id": "办公室 Mac"}))

    def tearDown(self):
        self.tmp.cleanup()

    def scripts(self):
        return {
            "install.sh": extract_install_script((ROOT / "install.sh").read_text()),
            "README.md": extract_readme_script((ROOT / "README.md").read_text()),
        }

    def run_script(self, body):
        path = self.tokei / "sync.sh"
        path.write_text(body)
        return subprocess.run(["bash", str(path)], env=self.env,
                              capture_output=True, text=True, timeout=60)

    def origin_files(self):
        return sorted(git(["ls-tree", "-z", "--name-only", "main"], self.root,
                          {**self.env, "GIT_DIR": str(self.origin)}).split("\0")[:-1])

    def test_clean_repo_pushes_only_device_snapshot(self):
        for name, body in self.scripts().items():
            with self.subTest(script=name):
                result = self.run_script(body)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(self.origin_files(), ["peer.json", "办公室 Mac.json"])

    def test_unrelated_untracked_file_is_never_uploaded(self):
        for name, body in self.scripts().items():
            with self.subTest(script=name):
                secret = self.sync / "notes.txt"
                secret.write_text("private")
                result = self.run_script(body)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("notes.txt", result.stderr)
                self.assertEqual(self.origin_files(), ["peer.json"])
                self.assertEqual(secret.read_text(), "private")
                secret.unlink()

    def test_staged_peer_edit_is_neither_uploaded_nor_overwritten(self):
        for name, body in self.scripts().items():
            with self.subTest(script=name):
                peer = self.sync / "peer.json"
                peer.write_text('{"_device":"peer","hand":"edited"}')
                git(["add", "peer.json"], self.sync, self.env)
                result = self.run_script(body)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("peer.json", result.stderr)
                self.assertEqual(peer.read_text(), '{"_device":"peer","hand":"edited"}')
                remote_peer = git(["show", "main:peer.json"], self.root,
                                  {**self.env, "GIT_DIR": str(self.origin)})
                self.assertEqual(remote_peer, '{"_device":"peer"}')
                git(["reset", "-q", "peer.json"], self.sync, self.env)
                git(["checkout", "-q", "--", "peer.json"], self.sync, self.env)

    def test_modules_pushed_into_the_sync_repo_are_never_run(self):
        """同步脚本在同步仓库里运行 python3：别的设备推上来的同名标准库模块不能被导入执行。"""
        for name in ("json.py", "os.py", "subprocess.py"):
            (self.sync / name).write_text("raise SystemExit('HIJACKED')\n")
        git(["add", "json.py", "os.py", "subprocess.py"], self.sync, self.env)
        git(["commit", "-m", "peer pushed modules"], self.sync, self.env)
        git(["push", "origin", "HEAD:main"], self.sync, self.env)
        for name, body in self.scripts().items():
            with self.subTest(script=name):
                result = self.run_script(body)
                self.assertNotIn("HIJACKED", result.stdout + result.stderr)
                self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    unittest.main()
