"""账号额度逐日表：Cursor、z.ai、Grok Bot 三家，首次从旧缓存接历史，之后按各自规则更新。"""

import json
import os
import shutil
import tempfile
import unittest
from unittest import mock

from collector.core import provider_days
from collector.quotas.context import Context


class ProviderDaysTests(unittest.TestCase):
    def setUp(self):
        self.home = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.home, True)
        patcher = mock.patch.dict(os.environ, {"TOKEI_HOME": self.home})
        patcher.start()
        self.addCleanup(patcher.stop)

    def file(self):
        with open(os.path.join(self.home, "provider-days.json"), encoding="utf-8") as handle:
            return json.load(handle)

    def legacy(self, **shards):
        folder = os.path.join(self.home, "cache", "scan_cache.d")
        os.makedirs(folder)
        manifest = {"format": 1, "shards": {}, "meta": {}}
        for index, (key, value) in enumerate(shards.items()):
            name = f"{key}.{index}.json"
            with open(os.path.join(folder, name), "w", encoding="utf-8") as handle:
                json.dump(value, handle)
            manifest["shards"][key] = name
        with open(os.path.join(folder, "manifest.json"), "w", encoding="utf-8") as handle:
            json.dump(manifest, handle)

    def test_history_is_taken_over_from_the_old_cache_once(self):
        self.legacy(_grok_bot_provider_days={"2026-12-01": {"tokens": 500, "requests": 3}})
        result = {"errors": {}, "grok_bot": {"quota": {"available": True, "usage": {"days": {
            "2026-12-01": {"tokens": 100, "requests": 1}, "2026-12-04": {"tokens": 40}}}}}}
        self.assertIsNone(provider_days.update(result, Context(), ["grok_bot"]))
        self.assertEqual(self.file()["grok_bot"], {"2026-12-01": {"tokens": 500, "requests": 3},
                                                   "2026-12-04": {"tokens": 40}})
        # 输出里的用量按合并后的历史重算
        self.assertEqual(result["grok_bot"]["quota"]["usage"]["ranges"]["all"]["tokens"], 540)
        self.assertEqual(result["grok_bot"]["quota"]["usage_fetch"]["latest_day"], "2026-12-04")

    def test_complete_fetch_may_lower_recent_days(self):
        with open(os.path.join(self.home, "provider-days.json"), "w") as handle:
            json.dump({"grok_bot": {"2026-12-01": {"tokens": 500}, "2026-12-05": {"tokens": 90}}}, handle)
        result = {"errors": {}, "grok_bot": {"quota": {"available": True,
                  "usage_fetch": {"complete_from_day": "2026-12-05"},
                  "usage": {"days": {"2026-12-01": {"tokens": 10}, "2026-12-05": {"tokens": 60}}}}}}
        provider_days.update(result, Context(), ["grok_bot"])
        self.assertEqual(self.file()["grok_bot"], {"2026-12-01": {"tokens": 500}, "2026-12-05": {"tokens": 60}})

    def test_zai_mirrors_the_latest_result(self):
        with open(os.path.join(self.home, "provider-days.json"), "w") as handle:
            json.dump({"zai": {"2026-12-01": {"tokens": 1}}}, handle)
        result = {"errors": {}, "zai": {"usage": {"days": {"2026-12-03": {"tokens": 7}}}}}
        provider_days.update(result, Context(), ["zai"])
        self.assertEqual(self.file()["zai"], {"2026-12-03": {"tokens": 7}})

    def test_cursor_rules(self):
        days = {"2026-12-03": {"tokens": 7}}
        good = {"request_info": {"acct_key": "a", "usage_ok": True}, "current_info": {"acct_key": "a"},
                "consistent": True}
        data = {}
        provider_days._cursor_days(data, {"usage": {"days": days}}, {}, good, True)
        self.assertEqual((data["cursor"], data["_cursor_account"]), (days, "a"))
        # 这次没取到、账号没变：保留
        provider_days._cursor_days(data, {"stale": True}, {"cursor_quota": "x"}, good, True)
        self.assertEqual(data["cursor"], days)
        # 账号变了：清空
        other = dict(good, request_info={"acct_key": "b"}, current_info={"acct_key": "b"})
        provider_days._cursor_days(data, {"stale": True}, {"cursor_quota": "x"}, other, True)
        self.assertEqual((data["cursor"], data["_cursor_account"]), ({}, "b"))
        # 查询期间换了号：清空
        provider_days._cursor_days(data, {"usage": {"days": days}}, {}, dict(good, consistent=False), True)
        self.assertEqual(data["cursor"], {})
        # 没开启：清空并忘掉账号
        provider_days._cursor_days(data, {"usage": {"days": days}}, {}, good, False)
        self.assertEqual(data["cursor"], {})
        self.assertNotIn("_cursor_account", data)

    def test_nothing_is_written_for_sources_that_were_not_queried(self):
        provider_days.update({"errors": {}}, Context(), ["claude", "codex"])
        self.assertFalse(os.path.exists(os.path.join(self.home, "provider-days.json")))



class UnreadableFileTests(unittest.TestCase):
    setUp = ProviderDaysTests.setUp
    legacy = ProviderDaysTests.legacy
    def test_unreadable_file_is_left_alone(self):
        path = os.path.join(self.home, "provider-days.json")
        with open(path, "w") as handle:
            handle.write("{broken")
        self.legacy(_zai_provider_days={"2026-12-01": {"tokens": 1}})
        message = provider_days.update({"errors": {}, "zai": {"usage": {"days": {}}}}, Context(), ["zai"])
        self.assertTrue(message)
        with open(path) as handle:
            self.assertEqual(handle.read(), "{broken")


if __name__ == "__main__":
    unittest.main()
