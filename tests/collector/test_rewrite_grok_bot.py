"""Grok Bot 采集：样本含花名册与三份会话快照（一份有同指纹的副本）、各种坏的和不相关的 blob。"""

import json
import os

from collector.tools import grok_bot
from rewrite_support import CollectorTestCase

ROOT = ("Library", "Application Support", "Grok Bot", "sand-client-persistence")


class GrokBotTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.install_home("grok_bot")
        # 默认让副本（少一条无 ID 提问）更新
        self.touch("demothread00alpha", 1_800_000_000)
        self.touch("demothread00alphacopy", 1_800_000_100)

    def touch(self, name, when):
        os.utime(self.path(*ROOT, name + ".blob"), (when, when))

    def scan(self):
        return grok_bot.scan(self.book, self.ranges, cache_dir=self.cache)

    def test_fixture_totals(self):
        ranges = self.scan()["ranges"]
        self.assertEqual(ranges["today"], {"in": 0, "out": 0, "sessions": 1, "calls": 3, "turns": 2,
                                           "tools": 1, "duration": 129})
        self.assertEqual(ranges["last_week"], {"in": 0, "out": 0, "sessions": 1, "calls": 2, "turns": 2,
                                               "tools": 1, "duration": 101})
        self.assertEqual((ranges["all"]["sessions"], ranges["all"]["calls"], ranges["all"]["turns"]), (3, 8, 7))

    def test_roster_markers_name_sessions(self):
        days = self.scan()["days"]
        self.assertEqual(days["2026-12-15"]["sessions"], ["conv-alpha"])
        self.assertEqual(days["2026-12-08"]["sessions"], ["conv-beta"])   # 标记在 lastEntry.id
        unmatched = days["2026-12-01"]["sessions"][0]
        self.assertEqual(len(unmatched), 64)                              # 认不出来的用指纹

    def test_newest_snapshot_of_same_transcript_wins(self):
        self.touch("demothread00alpha", 1_800_000_200)
        self.assertEqual(self.scan()["ranges"]["today"]["turns"], 3)

    def test_single_transcript_and_single_roster_row_pair_up(self):
        root = self.path(*ROOT)
        for name in os.listdir(root):
            if name not in ("demothread00gamma.blob",):
                os.unlink(os.path.join(root, name))
        with open(os.path.join(root, "solo-roster.blob"), "w") as handle:
            json.dump({"value": {"rows": [{"id": "conv-solo", "lastMessageId": "no-match"}]}}, handle)
        self.assertEqual(self.scan()["days"]["2026-12-01"]["sessions"], ["conv-solo"])

    def test_oversized_blob_is_ignored(self):
        original = grok_bot.MAX_BLOB_BYTES
        self.addCleanup(setattr, grok_bot, "MAX_BLOB_BYTES", original)
        grok_bot.MAX_BLOB_BYTES = 1000   # 会话甲两份快照都比这大
        ranges = self.scan()["ranges"]
        self.assertEqual(ranges["today"]["calls"], 0)
        self.assertEqual(ranges["last_week"]["calls"], 2)

    def test_symlink_outside_root_is_ignored(self):
        outside = self.path("elsewhere.blob")
        os.replace(self.path(*ROOT, "demothread000beta.blob"), outside)
        os.symlink(outside, self.path(*ROOT, "link.blob"))
        self.assertEqual(self.scan()["ranges"]["last_week"]["calls"], 0)

    def test_cache_is_reused_and_refreshed_on_change(self):
        cold = self.scan()
        self.assertEqual(self.scan(), cold)
        self.touch("demothread00alpha", 1_800_000_200)
        self.assertEqual(self.scan()["ranges"]["today"]["turns"], 3)

    def test_configured_dir(self):
        os.environ["TOKEI_GROK_BOT_DIR"] = self.path("missing")
        # 设置的目录在前、默认位置仍在后
        self.assertEqual(self.scan()["ranges"]["all"]["sessions"], 3)
