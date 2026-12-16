"""打包与命令行：scripts/build-collector.sh 打出的单文件包和源码运行结果一致。"""

import json
import os
import shutil
import subprocess
import sys
import unittest

from rewrite_support import CODEX_FIXTURE, CollectorTestCase, write_lines, read_lines

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))


class PackageTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.install_claude_fixture()
        write_lines(os.path.join(self.codex_sessions(), "2026", "12", "10", os.path.basename(CODEX_FIXTURE)),
                    read_lines(CODEX_FIXTURE))
        # 两种运行方式读同一份价格表
        self.tokei_home = os.path.join(self.work, "tokei-home")
        os.makedirs(self.tokei_home)
        for name in ("pricing.json", "pricing_overrides.json"):
            source = os.path.join(REPO, name)
            if os.path.isfile(source):
                shutil.copyfile(source, os.path.join(self.tokei_home, name))

    def run_collector(self, command, cache):
        env = dict(os.environ, TOKEI_HOME=self.tokei_home, PYTHONDONTWRITEBYTECODE="1")
        env.pop("PYTHONPATH", None)
        # 每次运行用自己的账本：两次运行共用一份的话，第二次会读到第一次留下的历史
        output = subprocess.run(command + ["--with-days", "--cache-dir", cache,
                                           "--ledger-file", os.path.join(cache + "-ledger", "ledger.json")],
                                cwd=self.work, env=env,
                                check=True, stdout=subprocess.PIPE).stdout
        result = json.loads(output)
        result["_meta"].pop("generated_at")
        return result

    def test_pyz_matches_source_run(self):
        archive = os.path.join(self.work, "tokei-collector.pyz")
        subprocess.run(["bash", os.path.join(REPO, "scripts", "build-collector.sh"), archive],
                       check=True, stdout=subprocess.DEVNULL)
        packed = self.run_collector([sys.executable, archive], os.path.join(self.work, "cache-pyz"))
        source = self.run_collector([sys.executable, "-c", "import sys; sys.path.insert(0, %r); "
                                     "from collector.__main__ import main; sys.exit(main())" % REPO],
                                    os.path.join(self.work, "cache-src"))
        self.assertEqual(packed, source)
        self.assertEqual(packed["errors"], {})
        self.assertEqual(packed["claude"]["ranges"]["all"]["out"], 1123 + 1485)
        self.assertEqual(packed["codex"]["ranges"]["all"]["out"], 323)
        self.assertIn("2026-10-21", packed["claude"]["days"])

    def test_days_are_left_out_unless_asked(self):
        env = dict(os.environ, TOKEI_HOME=self.tokei_home)
        output = subprocess.run([sys.executable, "-m", "collector", "--tools", "codex",
                                 "--cache-dir", self.cache], cwd=REPO, env=env, check=True,
                                stdout=subprocess.PIPE).stdout
        result = json.loads(output)
        self.assertNotIn("claude", result)
        self.assertNotIn("days", result["codex"])
        self.assertNotIn("reserve_days", result["codex"])
        self.assertIn("ranges", result["codex"])

    def test_unknown_tool_is_rejected(self):
        done = subprocess.run([sys.executable, "-m", "collector", "--tools", "nope"], cwd=REPO,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.assertEqual(done.returncode, 2)


if __name__ == "__main__":
    unittest.main()
