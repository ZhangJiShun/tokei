"""Command Code 采集（新采集器 collector.tools.cmdcode）：用临时目录现造会话日志，覆盖去重、副本、旧格式、成本和账本留存。"""

import json
import os
import sys
import unittest
from unittest import mock

_HERE = os.path.dirname(os.path.abspath(__file__))
for _path in (os.path.join(_HERE, "collector"), os.path.dirname(_HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)

from datetime import date  # noqa: E402

from collector.core import ledger  # noqa: E402
from collector.core.cache import ToolCache  # noqa: E402
from collector.tools import cmdcode  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402

NOW = "2026-12-15T09:00:00+08:00"
MODEL = "meta/muse-spark-1.3-contributor"


def assistant_record(mid, model, usage, timestamp):
    return {"type": "message", "id": mid, "parentId": None, "timestamp": timestamp,
            "message": {"role": "assistant", "content": [{"type": "text", "text": "hi"}]},
            "usage": usage, "model": model}


def usage_record(inp, out, cr, cw, cost):
    return {"inputTokens": inp, "outputTokens": out, "cacheReadTokens": cr, "cacheWriteTokens": cw, "costUsd": cost}


class CommandCodeScanTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.root = self.path("cmdcode-root")
        os.environ["TOKEI_CMDCODE_DIR"] = self.root

    def write(self, name, records, slug="slug", tail=""):
        path = os.path.join(self.root, "projects", slug, name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as handle:
            handle.write("\n".join(json.dumps(record) for record in records) + "\n" + tail)
        return path

    def create_session(self):
        sid = "sess-cmd-1"
        records = [
            {"type": "session", "id": sid, "timestamp": NOW, "cwd": "/tmp/cmdcode-project"},
            assistant_record("msg-1", MODEL, usage_record(20000, 500, 15000, 100, 0.01), NOW),
            # 同一条 message.id 是重放，必须去重
            assistant_record("msg-1", MODEL, usage_record(11111, 111, 0, 0, 9.99), NOW),
            assistant_record("msg-2", MODEL, usage_record(10000, 200, 1000, 50, 0.005), NOW),
            # user 消息没有用量，不能计入
            {"type": "message", "id": "msg-user", "timestamp": NOW, "message": {"role": "user", "content": "hi"}},
        ]
        return self.write(f"{sid}.jsonl", records, slug="users-tmp-cmdcode-project", tail="{broken\n"), sid

    def scan(self):
        return cmdcode.scan(self.book, self.ranges, cache_dir=self.cache)

    def test_assistant_usage_splits_cache_and_dedupes_replays(self):
        _, sid = self.create_session()
        result = self.scan()
        with mock.patch.object(cmdcode, "read_session", side_effect=AssertionError("unchanged session was rescanned")):
            self.assertEqual(self.scan(), result)

        usage = result["ranges"]["all"]
        self.assertEqual((usage["in"], usage["out"], usage["cr"], usage["cw"]), (30000, 700, 16000, 150))
        self.assertEqual(usage["in"] + usage["out"] + usage["cr"] + usage["cw"], 46850)
        self.assertEqual(usage["sessions"], 1)
        self.assertAlmostEqual(usage["cost"], 0.015, places=9)
        self.assertEqual([row["model_id"] for row in usage["models"]], [MODEL])
        self.assertEqual(usage["models"][0]["in"], 30000)
        self.assertAlmostEqual(usage["models"][0]["cost"], 0.015, places=9)
        day = result["days"]["2026-12-15"]
        self.assertEqual(day["sessions"], [sid])
        self.assertEqual(day["projects"], ["/tmp/cmdcode-project"])
        self.assertEqual(day["hours"][9], 46850)

    def test_missing_source_clears_stale_cache(self):
        self.create_session()
        self.scan()
        import shutil
        shutil.rmtree(self.root)
        result = self.scan()
        self.assertEqual(result["ranges"]["all"]["in"], 0)
        reloaded = ToolCache(cmdcode.TOOL, cmdcode.RULES_VERSION, self.cache, valid_entry=cmdcode.valid_entry).load()
        self.assertEqual(reloaded.files, {})

    def test_utc_zulu_timestamp_parses(self):
        stamp = "2026-12-15T02:00:00Z"
        self.write("sess-zulu.jsonl", [
            {"type": "session", "id": "sess-zulu", "timestamp": stamp, "cwd": "/tmp/zulu-project"},
            assistant_record("msg-z", MODEL, usage_record(2000, 100, 500, 10, 0.001), stamp)])
        result = self.scan()
        usage = result["ranges"]["all"]
        self.assertEqual((usage["in"], usage["cr"], usage["sessions"]), (2000, 500, 1))
        self.assertEqual(result["days"]["2026-12-15"]["projects"], ["/tmp/zulu-project"])
        self.assertEqual(result["days"]["2026-12-15"]["hours"][10], 2610)   # 02:00 UTC = 10:00 本地

    def test_sidecars_are_not_read_as_transcripts(self):
        project = os.path.join(self.root, "projects", "slug")
        os.makedirs(project)
        for name in ("session-1.jsonl", "session-1.checkpoints.jsonl", "session-1.prompts.jsonl",
                     "hooks-audit-session-1.jsonl"):
            with open(os.path.join(project, name), "w") as handle:
                handle.write("{}\n")
        self.assertEqual(cmdcode.session_files(), [os.path.join(project, "session-1.jsonl")])

    def test_cloned_transcript_events_are_counted_once(self):
        path, sid = self.create_session()
        with open(path, encoding="utf-8") as handle:
            text = handle.read().replace(sid, "sess-clone", 1)
        with open(os.path.join(os.path.dirname(path), "sess-clone.jsonl"), "w", encoding="utf-8") as handle:
            handle.write(text)
        result = self.scan()
        usage = result["ranges"]["all"]
        self.assertEqual(usage["in"] + usage["out"] + usage["cr"] + usage["cw"], 46850)
        self.assertEqual(usage["sessions"], 1)
        reloaded = ToolCache(cmdcode.TOOL, cmdcode.RULES_VERSION, self.cache, valid_entry=cmdcode.valid_entry).load()
        self.assertEqual(len(reloaded.files), 2)

    def test_flat_messages_and_model_changes_are_supported(self):
        self.write("legacy.jsonl", [
            {"type": "session", "sessionId": "legacy-session", "cwd": "/tmp/legacy"},
            {"type": "model_change", "model": "acme/legacy-model", "timestamp": NOW},
            {"role": "assistant", "id": "legacy-message", "sessionId": "legacy-session",
             "timestamp": NOW, "usage": usage_record(10, 2, 3, 4, 0.1)}])
        result = self.scan()
        usage = result["ranges"]["all"]
        self.assertEqual(usage["in"] + usage["out"] + usage["cr"] + usage["cw"], 19)
        self.assertEqual(result["days"]["2026-12-15"]["sessions"], ["legacy-session"])
        self.assertEqual([row["model_id"] for row in usage["models"]], ["acme/legacy-model"])
        self.assertEqual(result["days"]["2026-12-15"]["projects"], ["/tmp/legacy"])

    def test_cost_only_is_kept_and_non_finite_cost_is_rejected(self):
        self.write("costs.jsonl", [
            {"type": "session", "id": "costs", "cwd": "/tmp/costs"},
            assistant_record("cost-only", "model-a", usage_record(0, 0, 0, 0, 0.25), NOW),
            assistant_record("nan", "model-a", usage_record(1, 0, 0, 0, "NaN"), NOW),
            assistant_record("infinite", "model-a", usage_record(1, 0, 0, 0, "Infinity"), NOW)])
        usage = self.scan()["ranges"]["all"]
        self.assertEqual(usage["in"], 2)
        self.assertAlmostEqual(usage["cost"], 0.25, places=9)

    def test_ledger_retains_cmdcode_cost_after_source_deletion(self):
        path, _ = self.create_session()
        self.addCleanup(ledger.deactivate)
        for _ in range(2):   # 第一轮记账，删掉日志后第二轮仍按账本给出
            book = ledger.Ledger(os.path.join(self.work, "ledger.json"), today=date(2026, 12, 15)).open()
            ledger.activate(book)
            result = self.scan()
            ledger.deactivate()
            self.assertIsNone(book.flush())
            os.unlink(path) if os.path.exists(path) else None
        self.assertAlmostEqual(result["ranges"]["all"]["cost"], 0.015, places=9)


if __name__ == "__main__":
    unittest.main()
