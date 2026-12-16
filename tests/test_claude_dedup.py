"""Claude Code 去重：同一次调用写成多行、旁路重放、跨文件挪动，以及长会话的续读。

照新采集器 collector/tools/claude.py：scan 读 ~/.claude/projects 下的日志。
"""
import hashlib
import json
import os
import unittest
from datetime import timedelta
from unittest import mock

import codex_support as cs
from codex_support import ClaudeTestCase, claude_assistant, claude_user
from collector.tools import claude

SONNET = "claude-sonnet-4.6"


def assistant(message_id, inp, out=0, request_id=None, event_id=None, sidechain=False, when=None):
    return claude_assistant(message_id, when or ClaudeDedupTests.WHEN, model=SONNET, inp=inp, out=out,
                            request_id=request_id, event_id=event_id, sidechain=sidechain)


class ClaudeDedupTests(ClaudeTestCase):
    WHEN = None

    def setUp(self):
        super().setUp()
        type(self).WHEN = self.now

    def test_content_blocks_count_once_and_largest_snapshot_wins(self):
        path = self.write("project/session.jsonl", [
            assistant("msg-1", 100, 10, event_id="event-thinking"),
            assistant("msg-1", 100, 10, event_id="event-text"),
            assistant("msg-1", 140, 20, event_id="event-tool")])
        usage = self.scan()
        self.assertEqual((usage["in"], usage["out"], usage["sessions"]), (140, 20, 1))
        events = self.cache_entry(path)["events"]
        self.assertEqual(len(events), 1)
        self.assertEqual(events[0]["eid"], hashlib.sha256(b"event-tool").hexdigest()[:24])

    def test_distinct_request_ids_remain_distinct(self):
        self.write("project/session.jsonl", [assistant("msg-shared", 100, request_id="request-1"),
                                             assistant("msg-shared", 80, request_id="request-2")])
        self.assertEqual(self.scan()["in"], 180)

    def test_parent_entry_replaces_sidechain_replay_across_files(self):
        self.write("project/sidechain.jsonl", [assistant("msg-parent", 500, request_id="side", sidechain=True)])
        parent = self.write("project/parent.jsonl", [assistant("msg-parent", 120, request_id="parent")])
        result = self.scan_all()
        self.assertEqual(result["ranges"]["all"]["in"], 120)
        usage_days = result["project_usage_days"]["2026-12-15"]
        self.assertEqual([p for row in usage_days.values() for p in row["sessions"]], [parent])
        self.assertTrue(self.cache_entry(parent)["proj"].endswith("claude-project"))

    def test_uuid_dedupes_records_without_message_id(self):
        self.write("project/session.jsonl", [assistant(None, 60, event_id="same-event"),
                                             assistant(None, 60, event_id="same-event")])
        self.assertEqual(self.scan()["in"], 60)


class ClaudeLedgerAttributionTests(ClaudeTestCase):
    """跨轮扫描时，去重把同一调用改归到另一个文件，账本不能两边都留。"""

    def scan_and_flush(self, reload_from_disk=False):
        if reload_from_disk:
            cs.ledger_module.deactivate()
            self.use_ledger(reload=True)
        usage = self.scan()
        self.ledger.flush()
        return usage

    def setUp(self):
        super().setUp()
        self.use_ledger()

    def test_call_moving_from_sidechain_copy_to_parent_is_counted_once(self):
        self.write("project/session/subagents/agent.jsonl",
                   [claude_assistant("msg-1", self.now, model=SONNET, inp=100, request_id="req", sidechain=True)])
        first = self.scan_and_flush()
        self.assertEqual(first["in"], 100)
        self.write("project/session.jsonl", [claude_assistant("msg-1", self.now, model=SONNET, inp=100,
                                                              request_id="req")])
        second = self.scan_and_flush()
        self.assertEqual(second["in"], 100)
        self.assertAlmostEqual(second["cost"], first["cost"])
        self.assertEqual(self.scan_and_flush(reload_from_disk=True)["in"], 100)

    def test_deleted_log_history_is_still_kept(self):
        kept = self.write("project/old.jsonl", [assistant("msg-old", 70)])
        self.write("project/new.jsonl", [assistant("msg-new", 30)])
        self.assertEqual(self.scan_and_flush()["in"], 100)
        os.unlink(kept)
        self.assertEqual(self.scan_and_flush()["in"], 100)
        self.assertEqual(self.scan_and_flush(reload_from_disk=True)["in"], 100)


class ClaudeIncrementalParseTests(ClaudeTestCase):
    """活跃的长会话只从上次的切点（最后一条用户消息）往后重新解析。"""

    def turn(self, index):
        return [claude_user(f"00000000-0000-4000-8000-{index:012d}", self.now, f"q{index}"),
                claude_assistant(f"msg-{index}", self.now, model=SONNET, inp=100 + index, out=20,
                                 request_id=f"req-{index}", event_id=f"a-{index}")]

    def test_appended_turns_match_a_full_parse_without_rereading_the_old_ones(self):
        path = self.write("project/session.jsonl", [r for i in range(5) for r in self.turn(i)])
        self.scan()
        self.write("project/session.jsonl", [r for i in range(5, 7) for r in self.turn(i)], append=True)
        parsed, real = [], claude._assistant_usage
        with mock.patch.object(claude, "_assistant_usage",
                               side_effect=lambda line: parsed.append(line) or real(line)):
            incremental = self.scan()
        os.unlink(os.path.join(self.cache, "claude.json"))
        full = self.scan()
        self.assertEqual(len(parsed), 3, "只重读切点（第 5 轮的提问）之后的回复")
        self.assertEqual(incremental["in"], full["in"])
        self.assertEqual(incremental["in"], sum(100 + i for i in range(7)))
        self.assertTrue(os.path.exists(path))

    def test_a_rewritten_file_is_parsed_from_the_start(self):
        self.write("project/session.jsonl", [r for i in range(3) for r in self.turn(i)])
        self.scan()
        # 同样的行数，但内容整个换了：切点指纹对不上，必须从头解析
        rewritten = [r for i in range(3) for r in self.turn(i + 10)] + [claude_user("tail-user", self.now, "tail")]
        self.write("project/session.jsonl", rewritten)
        self.assertEqual(self.scan()["in"], sum(110 + i for i in range(3)))


if __name__ == "__main__":
    unittest.main()
