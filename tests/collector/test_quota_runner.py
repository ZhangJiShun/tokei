"""额度查询的运行器和输出组装：并发、限时、出错隔离、结果放到与旧脚本相同的位置。"""

import os
import sys
import threading
import types
import unittest
from unittest import mock

from collector import quotas
from collector.core import output
from collector.quotas.context import Context
from rewrite_support import CollectorTestCase


def _fake_module(fetch, place=None):
    module = types.SimpleNamespace(fetch=fetch)
    if place is not None:
        module.place = place
    return module


class RunnerTest(unittest.TestCase):
    def test_errors_and_timeouts_are_isolated(self):
        release = threading.Event()
        modules = {
            "zed": _fake_module(lambda ctx: {"available": True}),
            "zai": _fake_module(lambda ctx: (_ for _ in ()).throw(RuntimeError("HTTP 500"))),
            "sub2api": _fake_module(lambda ctx: release.wait(5) and {}),
            "devin": _fake_module(lambda ctx: ["not", "a", "dict"]),
        }
        with mock.patch.object(quotas, "module", side_effect=lambda name: modules[name]):
            values, errors = quotas.run(list(modules), Context(), timeout=0.3)
        release.set()
        self.assertEqual(values, {"zed": {"available": True}, "zai": {}, "sub2api": {}, "devin": {}})
        self.assertEqual(errors, {"zai_quota": "RuntimeError: HTTP 500",
                                  "sub2api_quota": "TimeoutError: no answer within 0s"})

    def test_places_match_old_layout(self):
        result = {"devin": {"ranges": {"today": {}}}}
        for name in ("zed", "devin", "opencode_go", "grok_bot", "antigravity"):
            with mock.patch.object(quotas, "module", return_value=types.SimpleNamespace()):
                quotas.place(result, name, {"name": name})
        self.assertEqual(result["zed"], {"name": "zed"})
        self.assertEqual(result["antigravity"], {"name": "antigravity"})
        self.assertEqual(result["devin"], {"ranges": {"today": {}}, "quota": {"name": "devin"}})
        self.assertEqual(result["opencode"], {"quota": {"name": "opencode_go"}})
        self.assertEqual(result["grok_bot"], {"quota": {"name": "grok_bot"}})

    def test_claude_fields_and_identity(self):
        result = {"claude": {"ranges": {}}, "quota_identity": {}}
        quotas.place(result, "claude", {"q5": 5.0, "q5_reset": 1, "q5_stale": False, "_identity": "f" * 64})
        self.assertEqual(result["claude"]["q5"], 5.0)
        self.assertIsNone(result["claude"]["q7"])
        self.assertIn("qf_stale", result["claude"])
        self.assertNotIn("_identity", result["claude"])
        self.assertEqual(result["quota_identity"], {"claude": "f" * 64})
        result = {"quota_identity": {}}
        quotas.place(result, "claude", {"_identity": "short"})
        self.assertEqual(result["quota_identity"], {})


class CollectTest(CollectorTestCase):
    def test_quotas_added_and_private_tool_keys_dropped(self):
        def scanner(book, ranges, cache_dir=None):
            return {"ranges": {}, "_quota_inputs": {"limits": 1}}

        seen = {}

        def fetch(ctx):
            seen["tools"] = ctx.tools
            return {"available": True}

        with mock.patch.object(quotas, "module", return_value=_fake_module(fetch)):
            result = output.collect({"codex": scanner}, ["codex"], cache_dir=self.cache, quotas=["zed"])
        self.assertEqual(seen["tools"]["codex"]["_quota_inputs"], {"limits": 1})
        self.assertEqual(result["codex"], {"ranges": {}})
        self.assertEqual(result["zed"], {"available": True})
        self.assertEqual(result["quota_identity"], {})

    def test_no_quotas_by_default(self):
        result = output.collect({"codex": lambda book, ranges, cache_dir=None: {"ranges": {}}}, ["codex"],
                                cache_dir=self.cache)
        self.assertNotIn("quota_identity", result)
        self.assertNotIn("zed", result)


if __name__ == "__main__":
    unittest.main()
