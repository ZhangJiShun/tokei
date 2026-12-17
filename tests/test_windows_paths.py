"""Windows 目录的发现：环境变量里的候选路径、AppData 下的默认位置。"""
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import codex_support  # noqa: F401  先把 tests/collector 放进导入路径
from collector.core import paths
from collector.tools import devin, grok_bot


class WindowsPathDiscoveryTests(unittest.TestCase):
    def test_configured_candidates_are_expanded_prioritized_and_deduped(self):
        with tempfile.TemporaryDirectory() as tmp:
            first = Path(tmp) / "first"
            second = Path(tmp) / "second"
            configured = os.pathsep.join((str(first), str(second), str(first)))
            with mock.patch.dict(os.environ, {
                "TOKEI_TEST_ROOT": tmp,
                "TOKEI_TEST_PATHS": configured,
            }):
                found = paths.candidates("TOKEI_TEST_PATHS", "$TOKEI_TEST_ROOT/second")

        self.assertEqual(found, [os.path.abspath(first), os.path.abspath(second)])

    def test_appdata_candidates_feed_each_supported_discovery_layer(self):
        # 新采集器只有 Devin 数据库、Grok Bot 目录、豆包 Work 还会去 AppData 里找；
        # 旧脚本的 Gemini / OpenCode / Qoder / Claude 缓存的 AppData 位置在新采集器里没有对应，见提交说明。
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            roaming = root / "AppData" / "Roaming"
            local = root / "AppData" / "Local"

            devin_db = local / "devin" / "cli" / "sessions.db"
            devin_db.parent.mkdir(parents=True)
            devin_db.write_bytes(b"sqlite")

            bot_root = roaming / "Grok Bot" / "sand-client-persistence"
            bot_root.mkdir(parents=True)

            env = {"HOME": str(root), "APPDATA": str(roaming), "LOCALAPPDATA": str(local),
                   "TOKEI_DEVIN_CLI_DB": "", "TOKEI_GROK_BOT_DIR": ""}
            with mock.patch.dict(os.environ, env):
                self.assertEqual(devin.database(), str(devin_db.resolve()))
                self.assertEqual(grok_bot.roots(), [str(bot_root.resolve())])


if __name__ == "__main__":
    unittest.main()
