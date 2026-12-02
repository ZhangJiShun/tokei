import math
import ast
import os
import tempfile
import time
import json
import unittest
from pathlib import Path
from unittest import mock
from datetime import datetime

from test_codex_limits import USAGE


class MemoRoundtripSafetyTests(unittest.TestCase):
    def test_scanners_do_not_mark_cache_dirty_without_section(self):
        tree = ast.parse(Path(USAGE.__file__).read_text())
        offenders = []
        for function in (n for n in tree.body if isinstance(n, ast.FunctionDef)):
            if not (function.name.startswith('scan_') or function.name.startswith('_scan_')
                    or function.name in ('_load_grok_usage_records', '_hermes_log_perf', '_workbuddy_log_timing')):
                continue
            if function.name in ('_scan_cache_note', '_scan_memo_run', '_scan_memo_entries'):
                continue
            for node in ast.walk(function):
                if isinstance(node, ast.Assign):
                    for target in node.targets:
                        if (isinstance(target, ast.Subscript) and isinstance(target.value, ast.Name)
                                and target.value.id in ('cache', 'c') and isinstance(target.slice, ast.Constant)
                                and target.slice.value == '_dirty' and isinstance(node.value, ast.Constant)
                                and node.value.value is True):
                            offenders.append((function.name, node.lineno))
        self.assertEqual(offenders, [], '用 _scan_cache_note 标记对应分片')

    def test_supported_values_roundtrip(self):
        value = {"days": [{"hour": 3, "cost": -0.0}], "ranges": {"all", "today"}}
        self.assertTrue(USAGE._scan_memo_roundtrip_safe(value))
        self.assertEqual(USAGE._scan_memo_decode(USAGE._scan_memo_encode(value)), value)

    def test_ledger_digest_reuses_and_invalidates(self):
        ledger = {'v': 1, 'tools': {'gemini': {'2026-01-01': {'in': 1}}}}
        with mock.patch.object(USAGE, '_load_ledger', return_value=ledger), \
                mock.patch.dict(USAGE._LEDGER_CACHE, dirty=False, urgent=False), \
                mock.patch.object(USAGE, '_scan_memo_digest', wraps=USAGE._scan_memo_digest) as digest:
            USAGE._LEDGER_TOOL_DIGESTS.clear()
            first = USAGE._ledger_tool_digest('gemini')
            self.assertEqual(USAGE._ledger_tool_digest('gemini'), first)
            self.assertEqual(digest.call_count, 1)
            ledger['tools']['gemini']['2026-01-01']['in'] = 2
            USAGE._ledger_mark_dirty()
            self.assertNotEqual(USAGE._ledger_tool_digest('gemini'), first)

    def test_ambiguous_or_unsupported_values_are_rejected(self):
        for value in ({"__set__": []}, {1: "x"}, (1, 2), {1, "x"},
                      float("nan"), float("inf"), {"x": [math.inf]}):
            with self.subTest(value=value):
                self.assertFalse(USAGE._scan_memo_roundtrip_safe(value))

    def test_script_identity_tracks_content_across_process_cache_resets(self):
        with tempfile.TemporaryDirectory() as directory:
            script = Path(directory) / "collector.py"
            script.write_bytes(b"first")
            with mock.patch.object(USAGE, "__file__", str(script)), \
                    mock.patch.object(USAGE, "_SCAN_CACHE_FILE", str(Path(directory) / "cache.json")), \
                    mock.patch.object(USAGE, "_SCRIPT_IDENTITY", {}), \
                    mock.patch.object(USAGE, "_SCAN_MEMO", {"active": True, "entries": None, "pending": {}}):
                first = USAGE._script_content_identity()
                USAGE._scan_memo_flush()
                old = script.stat().st_mtime_ns
                os.utime(script, ns=(old + 1000000000, old + 1000000000))
                USAGE._SCRIPT_IDENTITY.clear()
                USAGE._SCAN_MEMO["entries"] = None
                self.assertEqual(USAGE._script_content_identity(), first)
                USAGE._scan_memo_flush()
                script.write_bytes(b"second")
                USAGE._SCRIPT_IDENTITY.clear()
                USAGE._SCAN_MEMO["entries"] = None
                self.assertNotEqual(USAGE._script_content_identity(), first)

    def test_local_time_matches_original_across_dst(self):
        samples = ['2026-03-08T06:59:59.999999Z', '2026-03-08T07:00:00Z',
                   '2026-11-01T05:59:59Z', '2026-11-01T06:00:00Z',
                   '2026-06-01T23:59:59.000001+08:00', '2026-01-01T00:00:00-05:00',
                   '2026-01-01T01:23Z', 'invalid', '2026-01-01T01:23:99Z']
        original = os.environ.get('TZ')
        try:
            for zone in ('UTC', 'America/New_York'):
                os.environ['TZ'] = zone
                time.tzset()
                cache = {}
                for value in samples:
                    parsed = USAGE.parse_ts(value)
                    expected = None if parsed is None else (parsed.astimezone().date().isoformat(), parsed.astimezone().hour)
                    self.assertEqual(USAGE._fast_local_day_hour(value, cache), expected, (zone, value))
        finally:
            if original is None:
                os.environ.pop('TZ', None)
            else:
                os.environ['TZ'] = original
            time.tzset()

    def test_antigravity_unchanged_data_does_not_replace_file(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'quota.json'
            record = {'sid': 'one', 'rank': 3, 'v': USAGE._GEMINI_PARSE_VERSION,
                      'sig': 'v1', 'updated': '2026-01-01', 'mtime': 1, 'events': []}
            with mock.patch.object(USAGE, '_ANTIGRAVITY_QUOTA_USAGE_FILE', str(path)):
                USAGE._remember_antigravity_quota_usage({'one.db': record}, 1800000000)
                before = path.stat()
                USAGE._remember_antigravity_quota_usage({'one.db': record}, 1800000000)
                after = path.stat()
            self.assertEqual((before.st_ino, before.st_mtime_ns), (after.st_ino, after.st_mtime_ns))

    def test_gemini_change_keeps_loaded_claude_buckets(self):
        with tempfile.TemporaryDirectory() as directory, \
                mock.patch.object(USAGE, '_SCAN_CACHE_FILE', str(Path(directory) / 'scan_cache.json')), \
                mock.patch.object(USAGE, '_SCAN_SHARD_BUCKET_BYTES', 100):
            ledger = {'v': USAGE._LEDGER_VERSION, 'tools': {}}
            with mock.patch.object(USAGE, '_load_ledger', return_value=ledger):
                seed = {'v': USAGE._SCAN_CACHE_VERSION, '_dirty': True,
                        '_restore_generation': None, '_pricing_fingerprint': USAGE._PRICING_FINGERPRINT,
                        '_pricing_effective': USAGE._PRICING_EFFECTIVE, '_pricing_aliases': USAGE._OV_ALIASES,
                        'claude': {str(i): {'data': 'x' * 50} for i in range(150)},
                        'codex': {'c': {}}, 'gemini': {'a': {'sig': 'old'}}}
                USAGE._save_scan_cache(seed)
                cache = USAGE._load_scan_cache()
                _ = cache['claude']
                manifest = json.loads((Path(USAGE._scan_shard_dir()) / 'manifest.json').read_text())
                paths = [Path(USAGE._scan_shard_dir()) / name for name in manifest['shards']['claude']]
                before = [(p.name, p.read_bytes(), p.stat().st_mtime_ns, p.stat().st_ino) for p in paths]
                cache['gemini']['a']['sig'] = 'new'
                USAGE._scan_cache_note(cache, 'gemini', ['a'])
                USAGE._save_scan_cache(cache)
                self.assertEqual(before, [(p.name, p.read_bytes(), p.stat().st_mtime_ns, p.stat().st_ino) for p in paths])

    def test_compute_memo_and_input_invalidation(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            db = root / 'session.db'
            db.write_bytes(b'db')
            wal = root / 'session.db-wal'
            summary = root / 'grok' / 'project' / 'session' / 'summary.json'
            summary.parent.mkdir(parents=True)
            summary.write_text(json.dumps({'info': {'id': 'session'}, 'created_at': '2026-01-01T00:00:00Z'}))
            signals = summary.parent / 'signals.json'
            signals.write_text('{}')
            log = root / 'grok.log'
            log.write_text('')
            ledger = {'v': USAGE._LEDGER_VERSION, 'tools': {'gemini': {}, 'grok': {}}}
            original_safe_scan = USAGE._safe_scan
            def selective_scan(name, fn, empty, errors):
                return original_safe_scan(name, fn, empty, errors) if name in ('gemini', 'grok') else empty()
            with mock.patch.object(USAGE, '_SCAN_CACHE_FILE', str(root / 'cache.json')), \
                    mock.patch.object(USAGE, '_DEFAULT_SCAN_CACHE_FILE', str(root / 'cache.json')), \
                    mock.patch.object(USAGE, '_LEGACY_SCAN_CACHE_FILE', str(root / 'missing.json')), \
                    mock.patch.object(USAGE, '_LEDGER_FILE', str(root / 'ledger.json')), \
                    mock.patch.object(USAGE, '_ANTIGRAVITY_QUOTA_USAGE_FILE', str(root / 'quota.json')), \
                    mock.patch.object(USAGE, 'GROK_DIR', str(root / 'grok')), \
                    mock.patch.object(USAGE, 'GROK_LOG', str(log)), \
                    mock.patch.object(USAGE, '_gemini_session_files', return_value=[str(db)]), \
                    mock.patch.object(USAGE, '_load_gemini_usage_file', return_value={'sid': 'g', 'rank': 2, 'events': []}), \
                    mock.patch.object(USAGE, '_safe_scan', side_effect=selective_scan), \
                    mock.patch.dict(USAGE._LEDGER_CACHE, data=ledger, dirty=False, readonly=False, urgent=False), \
                    mock.patch.dict(os.environ, {'TOKEI_NO_SCAN_MEMO': '0'}), \
                    mock.patch.object(USAGE, '_scan_gemini_uncached', wraps=USAGE._scan_gemini_uncached) as gemini, \
                    mock.patch.object(USAGE, '_scan_grok_uncached', wraps=USAGE._scan_grok_uncached) as grok:
                first = USAGE.compute(local_only=True)
                with mock.patch.object(USAGE, '_read_shard_value', wraps=USAGE._read_shard_value) as read:
                    second = USAGE.compute(local_only=True)
                self.assertEqual(first, second)
                for call in read.call_args_list:
                    names = call.args[1] if isinstance(call.args[1], list) else [call.args[1]]
                    self.assertFalse(any(name.startswith(('gemini.', 'grok.')) for name in names))
                self.assertEqual(gemini.call_count, 1)
                self.assertEqual(grok.call_count, 1)
                wal.write_bytes(b'wal')
                USAGE.compute(local_only=True)
                self.assertEqual(gemini.call_count, 2)
                signals.write_text('{"turnCount": 4}')
                USAGE.compute(local_only=True)
                self.assertEqual(grok.call_count, 2)
                log.write_text('{}\n')
                USAGE.compute(local_only=True)
                self.assertEqual(grok.call_count, 3)
