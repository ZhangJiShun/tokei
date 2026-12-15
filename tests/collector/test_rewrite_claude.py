"""Claude Code 采集：脱敏真实会话片段（主会话 + 子代理 + cost-state）。

期望值来自日志本身：cost-state 行记录了 Claude Code 自己算的整个会话用量和费用，
新采集器去重后的消息用量加上“边角调用”（cost-state 比消息多出的部分）应当与之一致。
"""

import json
import os
import shutil
import unittest
from unittest import mock

from collector.tools import claude
from rewrite_support import CollectorTestCase, read_lines, write_lines

SONNET = {"in": 6, "out": 1123, "cr": 21901, "cw": 12308}
HAIKU = {"in": 6, "out": 1485, "cr": 78068, "cw": 40166}
SESSION_COST = 0.06920863   # cost-state 里的 totalCostUSD


def second_turn(prompt, reply):
    """照第一轮的提问行和回复行再造一轮（新 ID、晚 10 分钟），让续读切点落在文件中间。"""
    ask, answer = json.loads(prompt), json.loads(reply)
    ask.update(uuid="00000000-0000-4000-8000-00000000a001", timestamp="2026-10-21T05:10:00.000Z")
    answer.update(uuid="00000000-0000-4000-8000-00000000a002", parentUuid=ask["uuid"],
                  timestamp="2026-10-21T05:10:03.500Z", requestId="req_second_turn")
    answer["message"]["id"] = "msg_second_turn"
    return [(json.dumps(record, separators=(",", ":")) + "\n").encode() for record in (ask, answer)]


class ClaudeScanTests(CollectorTestCase):
    def scan(self, cache=None):
        return claude.scan(self.book, self.ranges, cache_dir=cache or self.cache, root=self.claude_root())

    def test_fixture_matches_session_cost_state(self):
        self.install_claude_fixture()
        result = self.scan()
        day = result["days"]["2026-10-21"]
        self.assertEqual(set(result["days"]), {"2026-10-21"})
        for name, expected in (("claude-sonnet-5-5", SONNET), ("claude-haiku-5-5", HAIKU)):
            usage = day["models"][name]
            self.assertEqual({k: usage[k] for k in expected}, expected, name)
        self.assertAlmostEqual(day["cost"], SESSION_COST, places=9)
        self.assertAlmostEqual(day["models"]["claude-sonnet-5-5"]["cost"], 0.0626641, places=9)
        total = result["ranges"]["all"]
        self.assertEqual(total["sessions"], 1)
        self.assertEqual(total["in"] + total["out"] + total["cr"] + total["cw"],
                         sum(SONNET.values()) + sum(HAIKU.values()))
        self.assertEqual(result["ranges"]["today"]["sessions"], 0)
        self.assertEqual(result["session_name"], "session-")
        self.assertEqual(result["session_total"], sum(SONNET.values()) + sum(HAIKU.values()))

    def test_side_call_is_cost_state_minus_logged_messages(self):
        self.install_claude_fixture()
        main = os.path.join(self.claude_root(), "proj-a", "session-a.jsonl")
        # 去掉 cost-state 行后只剩消息本身：Haiku 输出少了边角调用的 336
        write_lines(main, [line for line in read_lines(main) if b'"cost-state"' not in line])
        haiku = self.scan()["days"]["2026-10-21"]["models"]["claude-haiku-5-5"]
        self.assertEqual(haiku["out"], HAIKU["out"] - 336)
        self.assertEqual(haiku["cr"], HAIKU["cr"])

    def test_streamed_duplicates_and_sidechain_keep_one_copy(self):
        self.install_claude_fixture()
        perf = self.scan()["ranges"]["all"]["perf"]
        # 主会话三次回复、子代理两次有输出时长的回复；重复写的流式行不重复计
        self.assertEqual(perf["models"]["Sonnet 5.5"]["n"], 3)
        self.assertEqual(perf["models"]["Sonnet 5.5"]["o"], SONNET["out"])

    def test_warm_cache_equals_cold(self):
        self.install_claude_fixture()
        cold = self.scan()
        warm = self.scan()
        self.assertEqual(json.dumps(cold, sort_keys=True), json.dumps(warm, sort_keys=True))

    def test_growing_file_resumes_to_same_result_at_every_point(self):
        """文件一行行（含写到一半的行）长出来，每次增量扫描都要和冷启动完全一样，计时也不例外。"""
        target = self.install_claude_fixture()
        main = os.path.join(target, "session-a.jsonl")
        lines = read_lines(main)
        lines = lines[:-1] + second_turn(lines[0], lines[21]) + lines[-1:]
        resumed_from = []
        parse = claude._parse

        def spy(handle, offset, *rest):
            resumed_from.append(offset)
            return parse(handle, offset, *rest)

        with mock.patch.object(claude, "_parse", spy):
            for count in range(1, len(lines) + 1):
                for tail in (lines[count - 1][:len(lines[count - 1]) // 2], lines[count - 1]):
                    write_lines(main, lines[:count - 1] + [tail])
                    resumed = self.scan()
                    cold = self.scan(cache=os.path.join(self.work, "cold-%d-%d" % (count, len(tail))))
                    self.assertEqual(json.dumps(resumed, sort_keys=True), json.dumps(cold, sort_keys=True),
                                     "第 %d 行写了 %d 字节" % (count, len(tail)))
        # 确实走了续读：有从文件中间开始的解析
        self.assertTrue(any(offset > 0 for offset in resumed_from))

    def test_tool_result_inside_one_request_is_not_a_resume_point(self):
        """同一请求的几行中间夹着工具结果（并行调工具时常见）：从那里截断再续读，计时也要和冷启动一样。"""
        target = self.install_claude_fixture()
        main = os.path.join(target, "session-a.jsonl")
        lines = read_lines(main)
        # 第 14 行（工具结果）挪到第 12、13 行（同一请求）之间
        lines = lines[:12] + [lines[13], lines[12]] + lines[14:]
        write_lines(main, lines[:13])
        self.scan()
        write_lines(main, lines)
        resumed = self.scan()
        cold = self.scan(cache=os.path.join(self.work, "cold-cache"))
        self.assertEqual(json.dumps(resumed, sort_keys=True), json.dumps(cold, sort_keys=True))

    def test_half_written_last_line_waits_for_newline(self):
        target = self.install_claude_fixture()
        main = os.path.join(target, "session-a.jsonl")
        lines = read_lines(main)
        write_lines(main, lines[:-1] + [lines[-1][:40]])
        partial = self.scan()
        self.assertLess(partial["days"]["2026-10-21"]["cost"], SESSION_COST - 1e-6)
        write_lines(main, lines)
        self.assertAlmostEqual(self.scan()["days"]["2026-10-21"]["cost"], SESSION_COST, places=9)

    def test_resumed_session_copy_is_not_counted_twice(self):
        target = self.install_claude_fixture()
        shutil.copyfile(os.path.join(target, "session-a.jsonl"), os.path.join(target, "session-b.jsonl"))
        day = self.scan()["days"]["2026-10-21"]
        self.assertEqual({k: day["models"]["claude-sonnet-5-5"][k] for k in SONNET}, SONNET)
        self.assertEqual({k: day["models"]["claude-haiku-5-5"][k] for k in HAIKU}, HAIKU)
        self.assertAlmostEqual(day["cost"], SESSION_COST, places=9)

    def test_cache_keeps_id_fingerprints_not_raw_ids(self):
        self.install_claude_fixture()
        self.scan()
        with open(os.path.join(self.cache, "claude.json"), encoding="utf-8") as handle:
            text = handle.read()
        self.assertNotIn('"msg_', text)
        self.assertNotIn('"req_', text)
        self.assertNotIn("dd41ad", text)   # 第一条提问行 uuid 的开头

    def test_malformed_cache_entry_is_reparsed(self):
        self.install_claude_fixture()
        expected = self.scan()
        path = os.path.join(self.cache, "claude.json")
        with open(path, encoding="utf-8") as handle:
            payload = json.load(handle)
        for entry in payload["files"].values():
            del entry["events"]
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(payload, handle)
        self.assertEqual(json.dumps(self.scan(), sort_keys=True), json.dumps(expected, sort_keys=True))
        with open(path, encoding="utf-8") as handle:
            self.assertTrue(all("events" in e for e in json.load(handle)["files"].values()))

    def test_missing_root_is_empty(self):
        result = self.scan()
        self.assertEqual(result["days"], {})
        self.assertEqual(result["ranges"]["all"]["cost"], 0.0)
        self.assertEqual(result["session_name"], "-")


if __name__ == "__main__":
    unittest.main()
