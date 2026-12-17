import importlib.util
import os
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "test-parallel.py"


def load():
    spec = importlib.util.spec_from_file_location("test_parallel_script", SCRIPT)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class ParallelRunnerTests(unittest.TestCase):
    def test_serial_list_only_names_existing_modules(self):
        mod = load()
        names = {p.stem for p in (ROOT / "tests").rglob("test_*.py")}
        self.assertEqual(sorted(set(mod.SERIAL_MODULES) - names), [])

    def test_runs_a_module_and_reports_failures_and_missing_run_line(self):
        """造一个小测试目录：通过的模块算过，失败的模块原样打印报错，退出码非零。"""
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            (d / "test_ok.py").write_text("import unittest\nclass T(unittest.TestCase):\n    def test_a(self): pass\n")
            (d / "test_bad.py").write_text("import unittest\nclass T(unittest.TestCase):\n    def test_b(self): self.fail('boom-marker')\n")
            env = dict(os.environ, TOKEI_TEST_PARALLEL_CACHE=str(d / "cache"))
            proc = subprocess.run([sys.executable, str(SCRIPT), "--tests-dir", str(d), "-j", "2"],
                                  capture_output=True, text=True, stdin=subprocess.DEVNULL, env=env)
            self.assertEqual(proc.returncode, 1)
            self.assertIn("boom-marker", proc.stdout)
            self.assertIn("Ran 2 tests", proc.stdout)
            (d / "test_bad.py").unlink()
            proc = subprocess.run([sys.executable, str(SCRIPT), "--tests-dir", str(d)],
                                  capture_output=True, text=True, stdin=subprocess.DEVNULL, env=env)
            self.assertEqual(proc.returncode, 0, proc.stdout)
            self.assertIn("Ran 1 tests", proc.stdout)


if __name__ == "__main__":
    unittest.main()
