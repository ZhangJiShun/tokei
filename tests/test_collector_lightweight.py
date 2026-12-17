"""采集器轻量化守卫（新采集器 collector/）：整工具结果复用（core/memo.py）的安全边界、增量缓存不白写、
本地时间换算、Antigravity 逐次用量文件不白换、各工具缓存互不牵连。

对应关系见 docs/collector-spec/coverage.md：旧脚本的 scan memo 编码/分片缓存/脏标记，在新采集器里分别是
core/memo.py（只存能原样 JSON 往返的结果）、每工具一份 ToolCache（core/cache.py）、ToolCache.dirty 只由 put/keep_only 设置。"""
import ast
import json
import os
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

_HERE = os.path.dirname(os.path.abspath(__file__))
for _path in (os.path.join(_HERE, "collector"), os.path.dirname(_HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)

from collector.commands import quota_detail  # noqa: E402
from collector.core import ledger as ledger_module  # noqa: E402
from collector.core import memo  # noqa: E402
from collector.core.cache import ToolCache  # noqa: E402
from collector.core.timeutil import local_day  # noqa: E402
from collector.tools import claude, gemini, grok  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402

REPO = Path(_HERE).parent


class MemoRoundtripSafetyTests(CollectorTestCase):
    def test_tools_do_not_mark_their_cache_dirty_by_hand(self):
        """只有 ToolCache.put / keep_only 能标脏：手改 dirty 会绕过“有变化才写盘”的判断。"""
        offenders = []
        for path in sorted((REPO / "collector" / "tools").glob("*.py")):
            for node in ast.walk(ast.parse(path.read_text(encoding="utf-8"))):
                if isinstance(node, ast.Assign):
                    for target in node.targets:
                        if (isinstance(target, ast.Attribute) and target.attr == "dirty"
                                and isinstance(node.value, ast.Constant) and node.value.value is True):
                            offenders.append((path.name, node.lineno))
        self.assertEqual(offenders, [], "用 ToolCache.put / keep_only 标记变化")

    def test_supported_values_roundtrip(self):
        value = {"days": [{"hour": 3, "cost": -0.0}], "ranges": {"all": {"in": 1}, "today": {}}}
        self.assertTrue(memo._roundtrips(value))
        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, "memo", "demo.json")
            memo._save(path, {"result": value})
            self.assertEqual(memo._load(path)["result"], value)

    def test_ledger_digest_follows_content(self):
        """摘要按账本里那一段的内容现算，没有“缓存了就不认改动”的缓存：内容不变摘要不变，改了就变。"""
        book = ledger_module.Ledger(os.path.join(self.work, "ledger.json"))
        book.data = {"v": 1, "tools": {"gemini": {"2026-01-01": {"in": 1}}}}
        self.addCleanup(ledger_module.deactivate)
        ledger_module.activate(book)
        first = memo._ledger_digest(("gemini",))
        self.assertEqual(memo._ledger_digest(("gemini",)), first)
        self.assertNotEqual(memo._ledger_digest(("claude", "gemini")), first)
        book.data["tools"]["gemini"]["2026-01-01"]["in"] = 2
        self.assertNotEqual(memo._ledger_digest(("gemini",)), first)

    def test_ambiguous_or_unsupported_values_are_rejected(self):
        for value in ({1: "x"}, (1, 2), {1, "x"}, {"x": {1, 2}},
                      float("nan"), {"x": [float("nan")]}, {"x": object()}):
            with self.subTest(value=value):
                self.assertFalse(memo._roundtrips(value))

    def test_script_identity_tracks_content_across_process_cache_resets(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "core").mkdir()
            (root / "core" / "memo.py").write_text("# memo\n")
            script = root / "tools.py"
            script.write_bytes(b"first")

            def fingerprint():
                with mock.patch.object(memo, "__file__", str(root / "core" / "memo.py")), \
                        mock.patch.dict(memo._CODE, clear=True):
                    return memo.code_fingerprint()

            first = fingerprint()
            old = script.stat().st_mtime_ns
            os.utime(script, ns=(old + 1000000000, old + 1000000000))
            self.assertEqual(fingerprint(), first)
            script.write_bytes(b"second")
            self.assertNotEqual(fingerprint(), first)

    def test_local_time_matches_original_across_dst(self):
        # 期望值是手算的本地日期（旧脚本的快速换算与 datetime 自己的换算一致，新采集器直接用 datetime）
        cases = {
            "UTC": [('2026-03-08T06:59:59.999999Z', '2026-03-08'), ('2026-11-01T06:00:00Z', '2026-11-01'),
                    ('2026-06-01T23:59:59.000001+08:00', '2026-06-01'), ('2026-01-01T00:00:00-05:00', '2026-01-01'),
                    ('2026-01-01T01:23Z', '2026-01-01'), ('invalid', None), ('2026-01-01T01:23:99Z', None)],
            "America/New_York": [('2026-03-08T06:59:59.999999Z', '2026-03-08'), ('2026-03-08T07:00:00Z', '2026-03-08'),
                                 ('2026-11-01T05:59:59Z', '2026-11-01'), ('2026-11-01T06:00:00Z', '2026-11-01'),
                                 ('2026-06-01T23:59:59.000001+08:00', '2026-06-01'),
                                 ('2026-01-01T00:00:00-05:00', '2026-01-01'),
                                 ('2026-01-01T01:23Z', '2025-12-31'), ('invalid', None),
                                 ('2026-01-01T01:23:99Z', None)],
        }
        original = os.environ.get('TZ')
        try:
            for zone, samples in cases.items():
                os.environ['TZ'] = zone
                time.tzset()
                for value, expected in samples:
                    self.assertEqual(local_day(value), expected, (zone, value))
        finally:
            if original is None:
                os.environ.pop('TZ', None)
            else:
                os.environ['TZ'] = original
            time.tzset()

    def test_antigravity_unchanged_data_does_not_replace_file(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'quota.json'
            record = {'sid': 'one', 'rank': 3, 'sig': 'v1', 'updated': '2026-01-01', 'mtime': 1, 'events': []}
            with mock.patch.object(quota_detail, 'usage_store_file', return_value=str(path)):
                quota_detail.remember_antigravity_usage({'one.db': record}, 1800000000)
                before = path.stat()
                quota_detail.remember_antigravity_usage({'one.db': record}, 1800000000)
                after = path.stat()
            self.assertEqual((before.st_ino, before.st_mtime_ns), (after.st_ino, after.st_mtime_ns))

    def test_gemini_change_keeps_claude_cache_file_untouched(self):
        """每个工具一份缓存文件：改 Gemini 的缓存不会动 Claude 的；没有变化时连保存都不写。"""
        with tempfile.TemporaryDirectory() as directory:
            claude_cache = ToolCache('claude', 1, directory)
            for index in range(150):
                claude_cache.put(str(index), {'data': 'x' * 50})
            claude_cache.save()
            gemini_cache = ToolCache('gemini', 1, directory)
            gemini_cache.put('a', {'sig': 'old'})
            gemini_cache.save()
            claude_file = Path(directory) / 'claude.json'
            before = (claude_file.read_bytes(), claude_file.stat().st_mtime_ns, claude_file.stat().st_ino)
            gemini_file = Path(directory) / 'gemini.json'
            gemini_before = gemini_file.stat().st_ino, gemini_file.stat().st_mtime_ns
            # 重新载入、什么都不改、保存：两份文件都不动
            ToolCache('claude', 1, directory).load().save()
            reloaded = ToolCache('gemini', 1, directory).load()
            reloaded.save()
            self.assertEqual((gemini_file.stat().st_ino, gemini_file.stat().st_mtime_ns), gemini_before)
            reloaded.put('a', {'sig': 'new'})
            reloaded.save()
            self.assertEqual(json.loads(gemini_file.read_text())['files']['a'], {'sig': 'new'})
            self.assertEqual(before, (claude_file.read_bytes(), claude_file.stat().st_mtime_ns, claude_file.stat().st_ino))

    def test_unchanged_logs_do_not_rewrite_cache_files(self):
        self.install_claude_fixture()
        self.install_home("grok")
        for scan in (lambda: claude.scan(self.book, self.ranges, cache_dir=self.cache),
                     lambda: grok.scan(self.book, self.ranges, cache_dir=self.cache)):
            scan()
        stamps = {name: (os.stat(os.path.join(self.cache, name)).st_ino, os.stat(os.path.join(self.cache, name)).st_mtime_ns)
                  for name in os.listdir(self.cache) if name.endswith(".json")}
        self.assertTrue({"claude.json", "grok.json"} <= set(stamps))
        claude.scan(self.book, self.ranges, cache_dir=self.cache)
        grok.scan(self.book, self.ranges, cache_dir=self.cache)
        for name, stamp in stamps.items():
            path = os.path.join(self.cache, name)
            self.assertEqual((os.stat(path).st_ino, os.stat(path).st_mtime_ns), stamp, name)


class MemoAndInputInvalidationTests(CollectorTestCase):
    """旧脚本的 compute 整体复用：输入没变不重扫，库的 -wal、Grok 的 signals.json / 统一日志变了就重扫。
    新采集器里 Gemini（Antigravity）走整工具复用，Grok 按会话文件签名增量解析，两处分别断言。"""

    def setUp(self):
        super().setUp()
        os.environ.pop("TOKEI_NO_SCAN_MEMO", None)   # 基类为工具测试关掉了，这里要开
        from test_rewrite_gemini import epoch, field, generation, make_database
        folder = self.path(".gemini", "antigravity", "conversations")
        self.db = os.path.join(folder, "session.db")
        make_database(self.db, [field(1, generation("gemini-3.1-pro", 8000, 900, 2000, 300,
                                                    epoch=epoch("2026-12-14T10:00:00+08:00")))])
        self.install_home("grok")
        self.sessions = self.path(".grok", "sessions", "%2Fwork%2Fdemo", "sess-a")

    def test_gemini_memo_and_wal_invalidation(self):
        first = gemini.scan(self.book, self.ranges, cache_dir=self.cache)
        with mock.patch.object(gemini, "_scan", side_effect=AssertionError("不该重扫")):
            self.assertEqual(gemini.scan(self.book, self.ranges, cache_dir=self.cache), first)
        with open(self.db + "-wal", "wb") as handle:
            handle.write(b"wal")
        with mock.patch.object(gemini, "_scan", wraps=gemini._scan) as rescan:
            gemini.scan(self.book, self.ranges, cache_dir=self.cache)
        rescan.assert_called_once()

    def test_grok_reparses_only_what_changed(self):
        scan = lambda: grok.scan(self.book, self.ranges, cache_dir=self.cache)  # noqa: E731
        first = scan()
        with mock.patch.object(grok, "load_session", wraps=grok.load_session) as parse, \
                mock.patch.object(grok, "load_saved_usage", wraps=grok.load_saved_usage) as saved:
            self.assertEqual(scan(), first)
            parse.assert_not_called()
            saved.assert_not_called()
            signals = os.path.join(self.sessions, "signals.json")
            with open(signals, "w", encoding="utf-8") as handle:
                json.dump({"turnCount": 4}, handle)
            scan()
            self.assertEqual([call.args[0] for call in parse.call_args_list],
                             [os.path.join(self.sessions, "summary.json")])
        calls = scan()["ranges"]["all"]["usage_calls"]
        log = self.path(".grok", "logs", "unified.jsonl")
        with open(log, "a", encoding="utf-8") as handle:
            handle.write("\n")             # 补上末行的换行：那一行这才算写完
        self.assertEqual(scan()["ranges"]["all"]["usage_calls"], calls + 1)


if __name__ == "__main__":
    unittest.main()
