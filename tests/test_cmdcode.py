"""Command Code 采集（新采集器 collector.tools.cmdcode）：用临时目录现造会话日志，覆盖去重、副本、旧格式、成本和账本留存。"""

import json, os, sys, unittest
import unittest.mock as mock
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
def reply_record(mid, model, usage, timestamp):
    return {"type": "message", "id": mid, "parentId": None, "timestamp": timestamp,
            "message": {"role": "assistant", "content": [{"type": "text", "text": "hi"}]},
            "usage": usage, "model": model}
def usage_block(inp, out, cr, cw, cost):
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
        session_id = "sess-cmd-1"
        rows = [
            {"type": "session", "id": session_id, "timestamp": NOW, "cwd": "/tmp/cmdcode-project"},
            reply_record("msg-1", MODEL, usage_block(20000, 500, 15000, 100, 0.01), NOW),
            # 同一条 message.id 是重放，必须去重
            reply_record("msg-1", MODEL, usage_block(11111, 111, 0, 0, 9.99), NOW),
            reply_record("msg-2", MODEL, usage_block(10000, 200, 1000, 50, 0.005), NOW),
            # user 消息没有用量，不能计入
            {"type": "message", "id": "msg-user", "timestamp": NOW, "message": {"role": "user", "content": "hi"}}]
        return self.write(f"{session_id}.jsonl", rows, slug="users-tmp-cmdcode-project", tail="{broken\n"), session_id
    def scan(self):
        return cmdcode.scan(self.book, self.ranges, cache_dir=self.cache)
    def test_assistant_usage_splits_cache_and_dedupes_replays(self):
        _, sid = self.create_session()
        result = self.scan()
        with mock.patch.object(cmdcode, "read_session", side_effect=AssertionError("unchanged session was rescanned")):
            self.assertEqual(self.scan(), result)
        usage = result["ranges"]["all"]  # 全部时间范围的汇总
        self.assertEqual([usage[key] for key in ("in", "out", "cr", "cw")], [30000, 700, 16000, 150])
        self.assertEqual(usage["in"] + usage["out"] + usage["cr"] + usage["cw"], 46850)
        self.assertEqual(usage["sessions"], 1)
        self.assertAlmostEqual(0.015, usage["cost"], places=9)
        self.assertEqual([row["model_id"] for row in usage["models"]], [MODEL])
        self.assertEqual(usage["models"][0]["in"], 30000)
        self.assertAlmostEqual(usage["models"][0]["cost"], 0.015, places=9)
        day = result["days"]["2026-12-15"]
        self.assertEqual(day["sessions"], [sid])
        self.assertEqual(day["projects"], ["/tmp/cmdcode-project"])
        self.assertEqual(day["hours"][9], 46850)
    def test_removing_the_data_folder_empties_the_cached_result(self):
        self.create_session()
        self.scan()
        import shutil
        shutil.rmtree(self.root)
        result = self.scan()
        self.assertEqual(0, result["ranges"]["all"]["in"])
        reloaded = ToolCache(cmdcode.TOOL, cmdcode.RULES_VERSION, self.cache, valid_entry=cmdcode.valid_entry).load()
        self.assertEqual(reloaded.files, {})
    def test_zulu_timestamps_land_in_the_local_hour(self):
        stamp = "2026-12-15T02:00:00Z"
        self.write("sess-zulu.jsonl", [
            {"type": "session", "id": "sess-zulu", "timestamp": stamp, "cwd": "/tmp/zulu-project"},
            reply_record("msg-z", MODEL, usage_block(2000, 100, 500, 10, 0.001), stamp)])
        result = self.scan()
        usage = result["ranges"]["all"]  # 全部时间范围的汇总
        self.assertEqual([usage[key] for key in ("in", "cr", "sessions")], [2000, 500, 1])
        self.assertEqual(result["days"]["2026-12-15"]["projects"], ["/tmp/zulu-project"])
        self.assertEqual(result["days"]["2026-12-15"]["hours"][10], 2610)   # 02:00 UTC = 10:00 本地
    def test_checkpoint_prompt_and_hook_sidecars_are_skipped(self):
        project = os.path.join(self.root, "projects", "slug")
        os.makedirs(project)
        for name in ("session-1.jsonl", "session-1.checkpoints.jsonl", "session-1.prompts.jsonl",
                     "hooks-audit-session-1.jsonl"):
            with open(os.path.join(project, name), "w") as handle:
                handle.write("{}\n")
        self.assertEqual(cmdcode.session_files(), [os.path.join(project, "session-1.jsonl")])
    def test_a_cloned_transcript_does_not_double_the_usage(self):
        path, sid = self.create_session()
        with open(path, encoding="utf-8") as handle:
            text = handle.read().replace(sid, "sess-clone", 1)
        with open(os.path.join(os.path.dirname(path), "sess-clone.jsonl"), "w", encoding="utf-8") as handle:
            handle.write(text)
        result = self.scan()
        usage = result["ranges"]["all"]  # 全部时间范围的汇总
        self.assertEqual(sum(usage[key] for key in ("in", "out", "cr", "cw")), 46850)
        self.assertEqual(usage["sessions"], 1)
        reloaded = ToolCache(cmdcode.TOOL, cmdcode.RULES_VERSION, self.cache, valid_entry=cmdcode.valid_entry).load()
        self.assertEqual(len(reloaded.files), 2)
    def test_older_flat_message_layout_with_model_change_still_reads(self):
        self.write("legacy.jsonl", [
            {"type": "session", "sessionId": "legacy-session", "cwd": "/tmp/legacy"},
            {"type": "model_change", "model": "acme/legacy-model", "timestamp": NOW},
            {"role": "assistant", "id": "legacy-message", "sessionId": "legacy-session",
             "timestamp": NOW, "usage": usage_block(10, 2, 3, 4, 0.1)}])
        result = self.scan()
        usage = result["ranges"]["all"]  # 全部时间范围的汇总
        self.assertEqual(usage["in"] + usage["out"] + usage["cr"] + usage["cw"], 19)
        self.assertEqual(result["days"]["2026-12-15"]["sessions"], ["legacy-session"])
        self.assertEqual([row["model_id"] for row in usage["models"]], ["acme/legacy-model"])
        self.assertEqual(result["days"]["2026-12-15"]["projects"], ["/tmp/legacy"])
    def test_a_cost_without_tokens_is_kept_but_nan_and_infinity_are_dropped(self):
        self.write("costs.jsonl", [
            {"type": "session", "id": "costs", "cwd": "/tmp/costs"},
            reply_record("cost-only", "model-a", usage_block(0, 0, 0, 0, 0.25), NOW),
            reply_record("nan", "model-a", usage_block(1, 0, 0, 0, "NaN"), NOW),
            reply_record("infinite", "model-a", usage_block(1, 0, 0, 0, "Infinity"), NOW)])
        usage = self.scan()["ranges"]["all"]
        self.assertEqual(2, usage["in"])
        self.assertAlmostEqual(0.25, usage["cost"], places=9)
    def test_ledger_still_reports_the_cost_once_the_log_is_gone(self):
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
