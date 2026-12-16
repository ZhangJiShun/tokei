"""Codex 采集：脱敏真实会话片段（两次回复，新式 token_usage_record 与旧式 token_count 双写）。

其余场景（只有旧式通知、归档副本、分叉、Reserve 额度、同秒回放、续读、压缩）都由这份样本改写而来。
"""

import json
import os
import shutil
import subprocess
import unittest
from unittest import mock

from collector.core import compressed
from collector.tools import codex
from rewrite_support import CODEX_FIXTURE, CollectorTestCase, read_lines, write_lines

SESSION = "90d335e0-e7c0-4836-87fc-fbf93ab33e5f"
DAY = "2026-12-10"
FIRST_COST = 0.0235694     # 35704 输入（13568 走缓存）+ 151 输出
TOTAL_COST = 0.026505
NAME = os.path.basename(CODEX_FIXTURE)


def legacy_only(lines):
    """去掉新式记录，只剩旧版 Codex 会写的 token_count 通知。"""
    return [line for line in lines if b'"token_usage_record"' not in line]


def with_session(lines, session_id, parent=None):
    """改写第一行 session_meta 的会话 ID（和分叉来源）。"""
    meta = json.loads(lines[0])
    meta["payload"]["id"] = meta["payload"]["session_id"] = session_id
    if parent:
        meta["payload"]["forked_from_id"] = parent
    return [(json.dumps(meta) + "\n").encode()] + lines[1:]


def token_count(timestamp, total, last, limit_id="codex"):
    def usage(values):
        names = ("input_tokens", "cached_input_tokens", "output_tokens", "reasoning_output_tokens")
        return dict(zip(names, values))
    record = {"timestamp": timestamp, "type": "event_msg",
              "payload": {"type": "token_count",
                          "info": {"total_token_usage": usage(total), "last_token_usage": usage(last)},
                          "rate_limits": {"limit_id": limit_id}}}
    return (json.dumps(record) + "\n").encode()


class CodexScanTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.lines = read_lines(CODEX_FIXTURE)
        self.day_dir = os.path.join(self.codex_sessions(), "2026", "12", "10")

    def install(self, lines, name=NAME, folder=None):
        path = os.path.join(folder or self.day_dir, name)
        write_lines(path, lines)
        return path

    def scan(self, cache=None):
        return codex.scan(self.book, self.ranges, cache_dir=cache or self.cache)

    def assert_fixture_totals(self, result):
        total = result["ranges"]["all"]
        self.assertEqual((total["in"], total["cached"], total["out"], total["reason"]),
                         (71706 - 49280, 49280, 323, 0))
        self.assertAlmostEqual(total["cost"], TOTAL_COST, places=9)
        self.assertEqual(total["sessions"], 1)
        self.assertEqual(set(result["days"]), {DAY})

    def test_dual_written_fixture_counts_each_reply_once(self):
        self.install(self.lines)
        result = self.scan()
        self.assert_fixture_totals(result)
        rows = result["ranges"]["all"]["models"]
        self.assertEqual([row["name"] for row in rows], ["GPT-6.1 Terra"])
        self.assertEqual(result["reserve_days"], {})
        self.assertEqual(result["ranges"]["today"]["cost"], 0.0)

    def test_legacy_notifications_alone_give_same_totals(self):
        self.install(legacy_only(self.lines))
        self.assert_fixture_totals(self.scan())

    def test_archived_copy_of_same_session_is_not_double_counted(self):
        self.install(self.lines)
        self.install(self.lines, folder=os.path.join(self.home, ".codex", "archived_sessions"))
        self.assert_fixture_totals(self.scan())

    def test_fork_drops_events_copied_from_parent(self):
        parent = legacy_only(self.lines)
        self.install(parent)
        child = with_session(parent, "child-session", parent=SESSION) + [
            token_count("2026-12-10T03:00:00.000Z", (81706, 49280, 423, 0), (10000, 0, 100, 0))]
        self.install(child, name="rollout-2026-12-10T11-00-00-child.jsonl")
        total = self.scan()["ranges"]["all"]
        self.assertEqual((total["in"] + total["cached"], total["out"]), (71706 + 10000, 323 + 100))
        self.assertEqual(total["sessions"], 2)

    def test_reserve_quota_is_reported_separately(self):
        lines = list(self.lines)
        lines[-1] = lines[-1].replace(b'"limit_id":"codex"', b'"limit_id":"base_model_inference"')
        self.install(lines)
        result = self.scan()
        main, reserve = result["ranges"]["all"], result["reserve_ranges"]["all"]
        self.assertEqual((main["in"] + main["cached"], main["out"]), (35704, 151))
        self.assertAlmostEqual(main["cost"], FIRST_COST, places=9)
        self.assertEqual((reserve["in"] + reserve["cached"], reserve["out"]), (36002, 172))
        self.assertEqual(set(result["reserve_days"]), {DAY})
        # Reserve 按 gpt-5.6-luna 的价格算
        self.assertAlmostEqual(reserve["cost"], self.book.codex_cost("openai/gpt-5.6-luna", 36002, 35712, 172))

    def test_same_second_replay_burst_is_dropped(self):
        burst = [token_count("2026-12-10T02:00:00.%03dZ" % i, (100 * (i + 1), 0, i + 1, 0), (100, 0, 1, 0))
                 for i in range(5)]
        lines = legacy_only(self.lines)
        self.install(lines[:1] + burst + lines[1:])
        total = self.scan()["ranges"]["all"]
        # 回放的 5 条丢掉，只剩真实的两次回复
        self.assertEqual((total["in"] + total["cached"], total["out"]), (71706, 323))

    def test_appended_lines_resume_to_same_result(self):
        path = self.install(self.lines[:6])
        first = self.scan()
        self.assertEqual(first["ranges"]["all"]["out"], 151)
        with open(path, "ab") as handle:
            handle.writelines(self.lines[6:])
        # 续读不会再读文件头：会话头信息沿用缓存
        with mock.patch.object(codex, "session_meta", side_effect=AssertionError("没有续读")):
            resumed = self.scan()
        cold = self.scan(cache=os.path.join(self.work, "cold-cache"))
        self.assertEqual(json.dumps(resumed, sort_keys=True), json.dumps(cold, sort_keys=True))
        self.assert_fixture_totals(resumed)

    def test_rewritten_file_is_parsed_from_start(self):
        path = self.install(self.lines)
        self.scan()
        lines = list(self.lines)
        lines[4] = lines[4].replace(b'"output_tokens":151', b'"output_tokens":152', 1)
        write_lines(path, lines + [b""])
        os.utime(path, ns=(1, 1))
        cold = self.scan(cache=os.path.join(self.work, "cold-cache"))
        self.assertEqual(json.dumps(self.scan(), sort_keys=True), json.dumps(cold, sort_keys=True))

    def test_malformed_cache_entry_is_reparsed(self):
        self.install(self.lines)
        expected = self.scan()
        path = os.path.join(self.cache, "codex.json")
        with open(path, encoding="utf-8") as handle:
            payload = json.load(handle)
        for entry in payload["files"].values():
            entry["events"] = [["broken"]]
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(payload, handle)
        self.assertEqual(json.dumps(self.scan(), sort_keys=True), json.dumps(expected, sort_keys=True))

    def test_env_override_replaces_default_sessions_dir(self):
        other = os.path.join(self.work, "elsewhere")
        self.install(self.lines, folder=other)
        os.environ["TOKEI_CODEX_DIR"] = other
        self.addCleanup(os.environ.pop, "TOKEI_CODEX_DIR", None)
        self.assert_fixture_totals(self.scan())

    def test_compressed_rollout_matches_plain(self):
        if not self._can_compress():
            self.skipTest("本机没有 zstd 压缩工具")
        plain = self.install(self.lines)
        expected = self.scan()
        packed = plain + ".zst"
        subprocess.run([self.zstd, "-q", "-f", plain, "-o", packed], check=True)
        os.remove(plain)
        try:
            with compressed.open_log(packed) as handle:
                handle.read()
        except OSError:
            self.skipTest("本机没有可用的 zstd 解压方式")
        result = self.scan(cache=os.path.join(self.work, "zst-cache"))
        # 按项目用量里的会话标识是文件路径（压缩前后扩展名不同），其余逐字相同
        for side in (result, expected):
            for projects in side.pop("project_usage_days").values():
                for item in projects.values():
                    item.pop("sessions")
        self.assertEqual(json.dumps(result, sort_keys=True), json.dumps(expected, sort_keys=True))

    def _can_compress(self):
        self.zstd = shutil.which("zstd") or next(
            (p for p in ("/opt/homebrew/bin/zstd", "/usr/local/bin/zstd") if os.path.exists(p)), None)
        return self.zstd is not None


if __name__ == "__main__":
    unittest.main()
