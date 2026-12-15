"""MiMoCode 采集：OpenCode 表结构；样本含新旧两张消息表、步骤计时、DeepSeek 官方价、无价模型、坏 JSON 行，
以及 ~/.local/share 里一份不该被读的库（macOS 先看 Application Support）。"""

import os
import shutil
import sqlite3

from collector.tools import mimocode
from rewrite_support import CollectorTestCase

APP_SUPPORT = ("Library", "Application Support", "mimocode")


class MiMoCodeTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.install_home("mimocode")

    def scan(self, cache=None):
        return mimocode.scan(self.book, self.ranges, cache_dir=cache or self.cache)

    def test_fixture_totals(self):
        result = self.scan()
        total = result["ranges"]["all"]
        self.assertEqual((total["in"], total["out"], total["cr"], total["cw"], total["reason"], total["sessions"]),
                         (15500, 3050, 80000, 3500, 350, 3))
        self.assertEqual(sorted(result["days"]), ["2026-11-30", "2026-12-12", "2026-12-15"])
        self.assertEqual(result["ranges"]["today"]["sessions"], 2)
        self.assertEqual(self.scan(), result)   # 热缓存

    def test_rows_repriced_including_deepseek_official(self):
        rows = {row["model_id"]: row for row in self.scan()["ranges"]["all"]["models"]}
        # 官方直连的消息逐日记人民币，范围里和其他模型一样按美元价重算
        deepseek = rows["deepseek/deepseek-v4-pro"]
        self.assertGreater(deepseek["cost_cny"], 0)
        self.assertGreater(deepseek["cost"], 0)
        self.assertGreater(deepseek["pin"], 0)
        # 没有价格的模型保留自带成本、单价 0
        mimo = [row for model_id, row in rows.items() if "mimo" in model_id.lower()][0]
        self.assertEqual((mimo["cost"], mimo["pin"]), (0.0123, 0))

    def test_perf_stream_timing_and_bad_row_disables_steps(self):
        # 新版消息自带流式时刻 → 1 个样本；老表里有一行坏 JSON，json_extract 整句出错，步骤计时整库作废（同旧脚本）
        perf = self.scan()["ranges"]["all"]["perf"]
        self.assertEqual((perf["n"], perf["ttft"]), (1, 1.22))
        connection = sqlite3.connect(self.path(*APP_SUPPORT, "mimocode.db"))
        connection.execute("DELETE FROM message WHERE id = 'msg_06'")
        connection.commit()
        connection.close()
        self.assertEqual(self.scan()["ranges"]["all"]["perf"]["n"], 2)

    def test_xdg_and_mimocode_home(self):
        target = os.path.join(self.work, "xdg", "mimocode")
        shutil.copytree(self.path(*APP_SUPPORT), target)
        shutil.rmtree(self.path(*APP_SUPPORT))
        # 没有 Application Support 时退到 ~/.local/share 那份
        self.assertEqual(self.scan()["ranges"]["all"]["in"], 999999)
        os.environ["XDG_DATA_HOME"] = os.path.join(self.work, "xdg")
        self.assertEqual(self.scan()["ranges"]["all"]["in"], 15500)
        os.makedirs(os.path.join(self.work, "mh"))
        os.rename(target, os.path.join(self.work, "mh", "data"))
        os.environ["MIMOCODE_HOME"] = os.path.join(self.work, "mh")
        self.assertEqual(self.scan()["ranges"]["all"]["in"], 15500)
        os.environ["TOKEI_MIMOCODE_DB"] = os.path.join(self.work, "missing.db")
        self.assertEqual(self.scan()["ranges"]["all"]["in"], 0)

    def test_channel_databases_pick_most_recent(self):
        folder = self.path(*APP_SUPPORT)
        os.rename(os.path.join(folder, "mimocode.db"), os.path.join(folder, "mimocode-beta.db"))
        shutil.copy(self.path(".local", "share", "mimocode", "mimocode.db"), os.path.join(folder, "mimocode-stable.db"))
        os.utime(os.path.join(folder, "mimocode-beta.db"), (2_000_000_000, 2_000_000_000))
        os.utime(os.path.join(folder, "mimocode-stable.db"), (1_000_000_000, 1_000_000_000))
        self.assertEqual(self.scan()["ranges"]["all"]["in"], 15500)
        os.utime(os.path.join(folder, "mimocode-stable.db"), (2_100_000_000, 2_100_000_000))
        self.assertEqual(self.scan()["ranges"]["all"]["in"], 999999)

    def test_database_change_invalidates_cache(self):
        self.scan()
        connection = sqlite3.connect(self.path(*APP_SUPPORT, "mimocode.db"))
        connection.execute("DELETE FROM session_message WHERE id = 'msg_07'")
        connection.commit()
        connection.close()
        self.assertEqual(self.scan()["ranges"]["all"]["in"], 12500)
