"""AppData 与环境变量形式的目录发现：候选路径的展开、排序、去重，以及几个工具的默认落点。"""
import os, tempfile, unittest
import unittest.mock as mock
import pathlib

import codex_support  # noqa: F401  让 tests/collector 先进入导入路径
from collector.core import paths
from collector.tools import devin, grok_bot
class AppDataDiscoveryTests(unittest.TestCase):
    def test_env_candidates_expand_keep_order_and_drop_repeats(self):
        with tempfile.TemporaryDirectory() as scratch:
            a_dir = pathlib.Path(scratch, "first")
            b_dir = pathlib.Path(scratch, "second")
            joined = os.pathsep.join([str(a_dir), str(b_dir), str(a_dir)])
            patched = {"TOKEI_TEST_ROOT": scratch, "TOKEI_TEST_PATHS": joined}
            with mock.patch.dict(os.environ, patched):
                got = paths.candidates("TOKEI_TEST_PATHS", "$TOKEI_TEST_ROOT/second")

        want = [os.path.abspath(a_dir), os.path.abspath(b_dir)]
        self.assertEqual(got, want)

    def test_appdata_locations_reach_devin_and_grok_bot_lookup(self):
        # 新采集器里只有 Devin 数据库和 Grok Bot 目录还会去 AppData 找位置。
        with tempfile.TemporaryDirectory() as scratch:
            home = pathlib.Path(scratch)
            roaming = home.joinpath("AppData", "Roaming")
            local = home.joinpath("AppData", "Local")

            sessions_db = local.joinpath("devin", "cli", "sessions.db")
            sessions_db.parent.mkdir(parents=True)
            sessions_db.write_bytes(b"sqlite")

            persistence = roaming.joinpath("Grok Bot", "sand-client-persistence")
            persistence.mkdir(parents=True)

            overrides = {
                "HOME": str(home),
                "APPDATA": str(roaming),
                "LOCALAPPDATA": str(local),
                "TOKEI_DEVIN_CLI_DB": "",
                "TOKEI_GROK_BOT_DIR": "",
            }
            with mock.patch.dict(os.environ, overrides):
                found_db = devin.database()
                found_roots = grok_bot.roots()

            self.assertEqual(found_db, str(sessions_db.resolve()))
            self.assertEqual(found_roots, [str(persistence.resolve())])

if __name__ == '__main__':
    raise SystemExit(unittest.main())
