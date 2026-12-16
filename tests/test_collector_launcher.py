"""App 启动采集器的那段前置代码（DataLoader.swift 里的 scriptLauncherPython / syncSnapshotPython）。

App 包里的 collector 目录以 `python3 -m collector` 的方式运行；字节码缓存要有（省掉每轮重新编译），
但不能写进 App 包——写出 __pycache__ 会让 App 签名失效。"""

import os
import re
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCE = (ROOT / "Tokei/Sources/Tokei/DataLoader.swift").read_text(encoding="utf-8")


def swift_block(name):
    """取出 `static let <name> = \"\"\" ... \"\"\"` 里的 Python，去掉 Swift 的缩进。"""
    match = re.search(r"static let " + name + r' = """\n(.*?)\n\s*"""', SOURCE, re.S)
    lines = match.group(1).splitlines()
    indent = min(len(line) - len(line.lstrip()) for line in lines if line.strip())
    return "\n".join(line[indent:] for line in lines)


LAUNCHER = swift_block("scriptLauncherPython")
# syncSnapshotPython = 前置几行 + "\n" + scriptLauncherPython
SYNC_PREFIX = swift_block("syncSnapshotPython")

FAKE_MAIN = ("import json, os, sys\n"
             "print(json.dumps({'argv': sys.argv[1:], 'quota': os.environ.get('TOKEI_CLAUDE_QUOTA_JSON')}))\n")


class CollectorLauncherTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = Path(self.tmp.name)
        self.bundle = self.home / "Tokei.app" / "Contents" / "Resources"
        package = self.bundle / "collector"
        package.mkdir(parents=True)
        (package / "__init__.py").write_text("", encoding="utf-8")
        (package / "__main__.py").write_text(FAKE_MAIN, encoding="utf-8")
        (package / "helper.py").write_text("VALUE = 1\n", encoding="utf-8")
        self.env = {k: v for k, v in os.environ.items() if k != "TOKEI_CLAUDE_QUOTA_JSON"}
        self.env.update(HOME=str(self.home), PYTHONDONTWRITEBYTECODE="1")

    def tearDown(self):
        self.tmp.cleanup()

    def run_code(self, code, *args):
        result = subprocess.run([sys.executable, "-c", code, str(self.bundle / "collector"), *args],
                                capture_output=True, text=True, env=self.env, cwd=str(self.home))
        self.assertEqual(result.returncode, 0, result.stderr)
        import json
        return json.loads(result.stdout)

    def test_runs_the_package_and_passes_arguments_through(self):
        out = self.run_code(LAUNCHER, "--json", "--no-sync-snapshot")
        self.assertEqual(out["argv"], ["--json", "--no-sync-snapshot"])

    def test_bytecode_is_cached_outside_the_app_bundle(self):
        (self.bundle / "collector" / "__main__.py").write_text(
            "from collector import helper\nprint('{\"argv\": [], \"quota\": null}')\n", encoding="utf-8")
        for _ in range(2):
            self.run_code(LAUNCHER)
        self.assertFalse(any(self.bundle.rglob("__pycache__")), "App 包里不能出现 __pycache__")
        self.assertFalse(any(self.bundle.rglob("*.pyc")), "App 包里不能出现字节码")
        cached = list((self.home / ".tokei" / "cache" / "pycache").rglob("helper.*.pyc"))
        self.assertEqual(len(cached), 1, "字节码缓存写在 ~/.tokei/cache/pycache")

    def test_sync_helper_moves_the_claude_quota_into_the_environment(self):
        code = SYNC_PREFIX + "\n" + LAUNCHER
        out = self.run_code(code, '{"five_hour": 1}', "--write-sync", "--device-id", "mac", "--sync-dir", "/s")
        self.assertEqual(out["argv"], ["--write-sync", "--device-id", "mac", "--sync-dir", "/s"])
        self.assertEqual(out["quota"], '{"five_hour": 1}')
        self.assertFalse(any(self.bundle.rglob("__pycache__")))

    def test_sync_helper_with_empty_quota_sets_nothing(self):
        out = self.run_code(SYNC_PREFIX + "\n" + LAUNCHER, "", "--write-sync")
        self.assertEqual(out["argv"], ["--write-sync"])
        self.assertIsNone(out["quota"])

    def test_modules_in_the_current_directory_are_not_imported(self):
        """同步时当前目录是同步仓库：里面同名的标准库模块不能被导入执行。"""
        repo = self.home / "sync-repo"
        repo.mkdir()
        for name in ("json", "runpy", "os", "importlib", "hashlib"):
            (repo / f"{name}.py").write_text("raise SystemExit('HIJACKED')\n", encoding="utf-8")
        for code in (LAUNCHER, SYNC_PREFIX + "\n" + LAUNCHER):
            args = [""] if code is not LAUNCHER else []
            result = subprocess.run([sys.executable, "-c", code, str(self.bundle / "collector"), *args, "--json"],
                                    capture_output=True, text=True, env=self.env, cwd=str(repo))
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn("HIJACKED", result.stdout + result.stderr)

    def test_sync_supervisor_ignores_modules_in_the_sync_repo(self):
        """同步事务的监督进程也在同步仓库里运行 python3 -c：同名的 signal.py 之类不能被导入。"""
        source = (ROOT / "Tokei" / "Sources" / "Tokei" / "SyncGitTransaction.swift").read_text(encoding="utf-8")
        body = re.search(r'static let supervisorProgram = #"""\n(.*?)\n\s*"""#', source, re.S).group(1)
        program = textwrap.dedent(body)
        repo = self.home / "sync-repo"
        repo.mkdir()
        for name in ("signal", "subprocess", "fcntl", "errno", "time", "json"):
            (repo / f"{name}.py").write_text("raise SystemExit('HIJACKED')\n", encoding="utf-8")
        result = subprocess.run([sys.executable, "-c", program, str(self.home / "sync.lock"), "10",
                                 "/bin/sh", "-c", "echo SUPERVISED"],
                                capture_output=True, text=True, cwd=str(repo), timeout=60)
        self.assertNotIn("HIJACKED", result.stdout + result.stderr)
        self.assertIn("SUPERVISED", result.stdout, result.stderr)

    def test_swift_side_builds_the_sync_helper_from_both_blocks(self):
        self.assertIn('""" + "\\n" + scriptLauncherPython', SOURCE)


if __name__ == "__main__":
    unittest.main()
