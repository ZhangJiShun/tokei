"""额度明细的数据来源：复用主刷新刚写的结果、事件来自增量缓存（去重、Codex 的 token 口径）、缓存只读一次。"""
import json
import os
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

from codex_support import (ClaudeTestCase, CodexTestCase, claude_assistant, claude_user, session_meta, token_count,
                           turn_context)
from collector.commands import cli, quota_detail
from collector.commands.quota_events import EventSource
from collector.core.cache import ToolCache

NOW = 1_800_000_000


class SnapshotTests(unittest.TestCase):
    """~/.tokei/last_usage.json：主刷新刚写的结果，一分钟内、三个有周额度的工具都在才直接用。"""

    def setUp(self):
        self.home = tempfile.TemporaryDirectory()
        self.addCleanup(self.home.cleanup)
        patcher = mock.patch.dict(os.environ, {"TOKEI_HOME": self.home.name})
        patcher.start()
        self.addCleanup(patcher.stop)
        self.path = Path(self.home.name, "last_usage.json")
        self.payload = {tool: {} for tool, _ in quota_detail.QUOTA_TOOLS}

    def stamp(self, age):
        os.utime(self.path, (NOW - age, NOW - age))

    def test_fresh_snapshot_skips_collection_and_keeps_quota_fields(self):
        self.payload["codex"] = {"pw": 42, "rw": 2000000000, "q_updated": 1900000000}
        self.path.write_text(json.dumps(self.payload))
        self.stamp(5)
        self.assertEqual(cli.recent_payload(now=NOW), self.payload)
        with mock.patch.object(cli, "fresh_payload") as collect, \
                mock.patch.object(quota_detail, "build_quota_detail", return_value={}) as build, \
                mock.patch.object(cli.time, "time", return_value=NOW), \
                mock.patch.object(cli.sys, "stdout", mock.MagicMock()):
            cli.run("quota_detail")
        self.assertFalse(collect.called)
        self.assertEqual(build.call_args.args[0], self.payload)

    def test_unusable_snapshots_trigger_a_fresh_collection(self):
        valid = json.dumps(self.payload)
        cases = [(None, 0), (valid, 61), (valid, -120), ("{", 0), ("[]", 0), ("{}", 0)]
        for content, age in cases:
            with self.subTest(content=content, age=age):
                if self.path.exists():
                    self.path.unlink()
                if content is None:
                    pass
                else:
                    self.path.write_text(content)
                    self.stamp(age)
                self.assertIsNone(cli.recent_payload(now=NOW))
                with mock.patch.object(cli, "fresh_payload", return_value={"fresh": True}) as collect, \
                        mock.patch.object(quota_detail, "build_quota_detail", return_value={}) as build, \
                        mock.patch.object(cli.time, "time", return_value=NOW), \
                        mock.patch.object(cli.sys, "stdout", mock.MagicMock()):
                    cli.run("quota_detail")
                self.assertEqual(collect.call_count, 1)
                self.assertEqual(build.call_args.args[0], {"fresh": True})

    def test_only_slight_clock_skew_is_tolerated(self):
        self.path.write_text(json.dumps(self.payload))
        for age, accepted in ((0, True), (-0.5, True), (-1, True), (-1.01, False), (60, True), (60.01, False)):
            with self.subTest(age=age):
                self.stamp(age)
                expected = self.payload if accepted else None
                self.assertEqual(cli.recent_payload(now=NOW), expected)


class SharedCacheTests(ClaudeTestCase):
    def test_events_read_the_cache_a_later_scan_wrote(self):
        """快照过期要重新采集：事件来源每次读最新的缓存，不拿采集前的旧缓存。"""
        events = EventSource(self.book, self.cache)
        self.assertEqual(events.claude(), [])
        self.write("p/s.jsonl", [claude_assistant("m1", self.now, "claude-opus-5-5", inp=100, out=10, cr=20)])
        self.scan()
        self.assertEqual([e[2] for e in EventSource(self.book, self.cache).claude()], [130])

    def test_shared_cache_keeps_duplicates_collapsed(self):
        duplicate = claude_assistant("m", self.now, "claude-opus-5-5", inp=100, out=10, cr=20)
        self.write("p/s.jsonl", [claude_user("u1", self.now), duplicate, duplicate])
        self.scan()
        first = EventSource(self.book, self.cache).claude()
        self.assertEqual([e[2] for e in first], [130])
        self.assertEqual(EventSource(self.book, self.cache).claude(), first)


class CodexUnitsTests(CodexTestCase):
    def test_codex_cached_input_is_counted_once(self):
        # 输入 100 里含缓存 80；缓存不能再加一次：100 + 5 = 105
        use = (100, 80, 5, 0)
        body = [session_meta("canon"), turn_context("2026-12-15T01:00:00Z", "gpt-5.5"),
                token_count("2026-12-15T01:30:00Z", use, use)]
        self.put("rollout-canon.jsonl", *body)
        self.put("rollout-copy.jsonl", session_meta("canon"), *body[1:])   # 同一会话的复制品，不能重复算
        self.scan()
        rows = EventSource(self.book, self.cache).codex([(1, 2_000_000_000)])
        self.assertEqual([row[2] for row in rows], [105])
        self.assertEqual(EventSource(self.book, self.cache).codex([(1, 2_000_000_000)]), rows)


class DetailBuildTests(ClaudeTestCase):
    def test_detail_build_reads_each_tool_cache_once(self):
        now = round(time.time())
        self.write("p/s.jsonl", [claude_assistant("m1", self.now, "claude-opus-5-5", inp=100, out=10)])
        self.scan()
        anchors = {tool: [{"reset": now + 3600, "max_used": 20}] for tool in ("claude", "codex")}
        loads = []
        real_load = ToolCache.load

        def counting(cache):
            loads.append(cache.tool)
            return real_load(cache)
        with mock.patch.object(ToolCache, "load", counting), \
                mock.patch.object(quota_detail, "device_ledgers", return_value=([], [])), \
                mock.patch.object(quota_detail, "cycle_specs", return_value=(["claude", "codex"], ["grok"], anchors)):
            result = quota_detail.build_quota_detail({}, {}, EventSource(self.book, self.cache), self.book, {}, now)
        self.assertEqual({c["tool"] for c in result["cycles"]}, {"claude", "codex"})
        self.assertEqual(loads.count("claude"), 1)
        self.assertLessEqual(loads.count("codex"), 1)

    def test_detail_view_waits_for_the_main_refresh(self):
        root = Path(__file__).resolve().parents[1] / "Tokei" / "Sources" / "Tokei"
        text = lambda name: (root / name).read_text()
        panel = "\n".join(path.read_text(encoding="utf-8") for path in sorted(root.glob("PanelView*.swift")))
        main, history, repository = text("AppStore.swift"), text("QuotaHistoryView.swift"), text("QuotaDetail.swift")
        for needle in ("func loadQuotaDetail()", "QuotaDetailRepository.shared.load(force: true)"):
            self.assertIn(needle, main)
        self.assertIn("onLoad: store.loadQuotaDetail", panel)
        # 2026-12-04 统计页常驻、可能在后面预搭：改成真正显示出来才拉（见 Motion.swift `onPageShown`）
        self.assertRegex(history, r'\.onPageShown \{[\s\S]{0,160}onLoad\(\)')
        self.assertNotIn(".onAppear { detail.load() }", history)
        for needle in ("private var forcedReloadPending = false",
                       "forcedReloadPending = forcedReloadPending || force",
                       "if self.forcedReloadPending"):
            self.assertIn(needle, repository)


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
