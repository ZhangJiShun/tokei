import json
from datetime import date
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from test_codex_limits import USAGE


class LedgerProtectionTests(unittest.TestCase):
    def test_invalid_history_never_falls_back_or_overwrites(self):
        for raw in ('{', '{"v":2,"tools":{}}', '{"v":1,"tools":[]}', '{"v":1,"tools":{},"tools":{}}',
                    '{"v":1,"tools":{},"qodercli_schema":"broken"}',
                    '{"v":1,"tools":{"codex":{"2026-10-03":{"hours":["broken"]}}}}',
                    '{"v":1,"tools":{"claude":[]}}',
                    '{"v":1,"tools":{"claude":{"bad-date":{}}}}',
                    '{"v":1,"tools":{"claude":{"2026-10-03":{"in":-1}}}}',
                    '{"v":1,"tools":{"claude":{"2026-10-03":{"cost":NaN}}}}'):
            with self.subTest(raw=raw), tempfile.TemporaryDirectory() as tmp:
                path = Path(tmp, 'ledger.json'); path.write_text(raw)
                with mock.patch.object(USAGE, '_LEDGER_FILE', str(path)), \
                     mock.patch.object(USAGE, '_load_tokei_config') as config:
                    with self.assertRaises(USAGE.LedgerReadError):
                        USAGE._load_ledger_from_disk()
                    config.assert_not_called()
                self.assertEqual(path.read_text(), raw)

    def test_per_project_buckets_load_and_bad_buckets_are_rejected(self):
        # OpenCode、Hermes、Devin、Grok 按项目分桶：projects 是 {项目: {...}}，不是列表
        bucket = {"/p": {"tokens": 3, "cost": 0.5, "models": {"m": 3}, "sessions": ["s1", "s2"]}}
        good = {"v": 1, "tools": {"opencode": {"2026-10-03": {"projects": bucket}}}}
        bad_sessions = {"v": 1, "tools": {"opencode": {"2026-10-03": {"projects": {"/p": {"sessions": [1]}}}}}}
        bad_models = {"v": 1, "tools": {"opencode": {"2026-10-03": {"projects": {"/p": {"models": {"m": -1}}}}}}}
        for label, data, should_load in (("good", good, True), ("bad-sessions", bad_sessions, False),
                                         ("bad-models", bad_models, False)):
            with self.subTest(label), tempfile.TemporaryDirectory() as tmp:
                path = Path(tmp, 'ledger.json'); path.write_text(json.dumps(data))
                with mock.patch.object(USAGE, '_LEDGER_FILE', str(path)):
                    if should_load:
                        USAGE._load_ledger_from_disk()
                    else:
                        with self.assertRaises(USAGE.LedgerReadError):
                            USAGE._load_ledger_from_disk()
                        self.assertEqual(path.read_text(), json.dumps(data))

    def test_compute_degrades_instead_of_failing_when_history_invalid(self):
        # 账本读不出来：采集器不再整体退出，而是只读日志输出，带 _errors.ledger，且不写账本。
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            path = root / 'ledger.json'; path.write_bytes(b'{"v":1,"tools":{"claude":{"2026-')
            before = path.read_bytes()
            with mock.patch.object(USAGE, '_LEDGER_FILE', str(path)), \
                 mock.patch.object(USAGE, '_SCAN_CACHE_FILE', str(root / 'cache.json')), \
                 mock.patch.object(USAGE, '_DEFAULT_SCAN_CACHE_FILE', str(root / 'cache.json')), \
                 mock.patch.object(USAGE, '_LEGACY_SCAN_CACHE_FILE', str(root / 'absent.json')), \
                 mock.patch.object(USAGE, '_save_ledger') as save, \
                 mock.patch.dict(USAGE._LEDGER_CACHE, data=None, dirty=False, readonly=False):
                result = USAGE.compute(local_only=True)
                self.assertIn('ledger', result['_errors'])
                self.assertIn('claude', result)
                self.assertTrue(USAGE._LEDGER_CACHE['readonly'])
                USAGE._ledger_mark_dirty()
                USAGE.ledger_flush()
                save.assert_not_called()
            self.assertEqual(path.read_bytes(), before)
            self.assertEqual(sorted(p.name for p in root.iterdir() if p.name.startswith('ledger.json.bak')), [])

    def test_concurrent_invalid_file_keeps_dirty_memory_and_bytes(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp, 'ledger.json'); path.write_text('{')
            # 刚写的文件会被 10 分钟落盘节流挡住；这里测的是锁内校验，关掉节流
            with mock.patch.object(USAGE, '_LEDGER_FILE', str(path)), \
                 mock.patch.object(USAGE, '_LEDGER_TODAY_FLUSH_INTERVAL', 0), \
                 mock.patch.dict(USAGE._LEDGER_CACHE, data={'v': 1, 'tools': {}}, dirty=True):
                with self.assertRaises(USAGE.LedgerReadError): USAGE.ledger_flush()
                self.assertTrue(USAGE._LEDGER_CACHE['dirty'])
                self.assertEqual(path.read_text(), '{')

    def test_restore_generation_does_not_resurrect_old_scan(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp, 'ledger.json')
            restored = {'v': 1, 'tools': {}, '_restore_generation': 'new'}
            path.write_text(json.dumps(restored))
            with mock.patch.object(USAGE, '_LEDGER_FILE', str(path)), \
                 mock.patch.object(USAGE, '_LEDGER_TODAY_FLUSH_INTERVAL', 0), \
                 mock.patch.dict(USAGE._LEDGER_CACHE, data={'v': 1, 'tools': {'claude': {'2026-10-03': {'in': 99}}}}, dirty=True):
                USAGE.ledger_flush()
                self.assertEqual(json.loads(path.read_text()), restored)
                self.assertFalse(USAGE._LEDGER_CACHE['dirty'])

    def test_unfinished_restore_blocks_collection(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp, 'ledger.json'); path.write_text('{"v":1,"tools":{}}')
            Path(tmp, 'restore-pending.json').write_text('{}')
            with mock.patch.object(USAGE, '_LEDGER_FILE', str(path)):
                with self.assertRaises(USAGE.LedgerReadError): USAGE._load_ledger_from_disk()

    def test_durable_write_rejects_nonfinite_input(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp, 'ledger.json')
            with mock.patch.object(USAGE, '_LEDGER_FILE', str(path)), \
                 mock.patch.object(USAGE.os, 'fsync', wraps=USAGE.os.fsync) as sync:
                self.assertTrue(USAGE._save_ledger({'v': 1, 'tools': {}}))
                sync.assert_called_once()
                with self.assertRaises(USAGE.LedgerReadError):
                    USAGE._save_ledger({'v': 1, 'tools': {'claude': {'2026-10-03': {'in': float('inf')}}}})
                self.assertEqual(json.loads(path.read_text()), {'v': 1, 'tools': {}})

    def test_restore_rebuilds_persistent_scan_cache_without_old_value(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp); log_dir = root / 'logs'; log_dir.mkdir()
            path = root / 'ledger.json'; scan_path = root / 'cache.json'
            source = log_dir / 'session.jsonl'
            source.write_text(json.dumps({'timestamp': date.today().isoformat() + 'T12:00:00+08:00',
                'sessionId': 'fixture', 'providerData': {'messageId': 'response-1', 'requestModelId': 'unknown-fixture',
                'rawUsage': {'prompt_tokens': 100, 'completion_tokens': 0, 'total_tokens': 100}}}) + '\n')
            with mock.patch.object(USAGE, 'WORKBUDDY_DIR', str(log_dir)), \
                 mock.patch.object(USAGE, '_LEDGER_FILE', str(path)), \
                 mock.patch.object(USAGE, '_SCAN_CACHE_FILE', str(scan_path)), \
                 mock.patch.object(USAGE, '_DEFAULT_SCAN_CACHE_FILE', str(scan_path)), \
                 mock.patch.object(USAGE, '_LEGACY_SCAN_CACHE_FILE', str(root / 'absent.json')), \
                 mock.patch.dict(USAGE._LEDGER_CACHE, data=None, dirty=False):
                cache = USAGE._load_scan_cache()
                USAGE.scan_workbuddy(USAGE.range_bounds(), cache); USAGE.ledger_flush()
                restored = json.loads(path.read_text()); restored['_restore_generation'] = 'confirmed-restore'
                cache['workbuddy'][str(source)]['records'][0]['in'] = 1000
                cache['_dirty'] = True; USAGE._save_scan_cache(cache)
                manifest = Path(USAGE._scan_shard_dir(), 'manifest.json'); old = manifest.read_bytes()
                path.write_text(json.dumps(restored)); USAGE._LEDGER_CACHE.update(data=None, dirty=False)
                new_cache = USAGE._load_scan_cache()
                self.assertNotIn('workbuddy', new_cache)
                self.assertEqual(manifest.read_bytes(), old)
                result = USAGE.scan_workbuddy(USAGE.range_bounds(), new_cache); USAGE.ledger_flush()
                self.assertEqual(result['ranges']['all']['in'], 100)
                self.assertEqual(json.loads(path.read_text())['tools']['workbuddy'][date.today().isoformat()]['in'], 100)
